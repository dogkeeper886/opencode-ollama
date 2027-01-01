#!/usr/bin/env python3
"""Local launcher web GUI backend for opencode-ollama.

Uses only the Python standard library. Serves the static frontend from
web/static/ and exposes a minimal JSON API for:
  - reading/saving ~/.config/opencode-ollama/{config,load.conf,gui.json}
  - querying Ollama (/api/version, /api/tags, /api/show)
  - generating OPENCODE_CONFIG_CONTENT & OPENCODE_* env via lib/opencode.sh
  - creating/reusing <model>-<N>k copies and managing `opencode serve`
  - running scripts/probe-opencode.sh for OpenCode upgrade drift checks
"""
import argparse
import base64
import collections
import concurrent.futures
import http.server
import json
import os
import pathlib
import re
import shutil
import signal
import socket
import socketserver
import subprocess
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.request
import webbrowser

REPO_DIR = pathlib.Path(__file__).resolve().parent.parent
STATIC_DIR = pathlib.Path(__file__).resolve().parent / "static"
REPO_LOAD_CONF = REPO_DIR / "load.conf"
REPO_CONFIG_EXAMPLE = REPO_DIR / "config.example.conf"
PROBE_SCRIPT = REPO_DIR / "scripts" / "probe-opencode.sh"
LIB_OPENCODE = REPO_DIR / "lib" / "opencode.sh"

ALLOWED_CONFIG_KEYS = ("url", "model", "context_length", "output_tokens")
LOAD_LINE_RE = re.compile(r"^(skill|agent|tool|feature)\.([^=\s]+)=(on|off)$")
COPY_SUFFIX_RE = re.compile(r"^(?P<base>.+)-(?:(?P<k>[0-9]+)k|ctx(?P<raw>[0-9]+))$")


def conf_dir() -> pathlib.Path:
    base = os.environ.get("XDG_CONFIG_HOME") or str(pathlib.Path.home() / ".config")
    return pathlib.Path(base) / "opencode-ollama"


def parse_token_count(raw: str) -> int:
    s = (raw or "").strip()
    m = re.match(r"^([0-9]+)[kK]$", s)
    if m:
        val = int(m.group(1)) * 1024
        if val > 0:
            return val
    if re.match(r"^[0-9]+$", s):
        val = int(s)
        if val > 0:
            return val
    raise ValueError(f"invalid token count: {raw!r}")


def derive_output_tokens(num_ctx: int, raw_override: str = "") -> int:
    if raw_override and raw_override.strip():
        return parse_token_count(raw_override)
    return max(1, min(16384, num_ctx // 4))


def encode_opencode_dir(path: str) -> str:
    """Match OpenCode's base64Encode(dir): URL-safe base64 without '=' padding."""
    real = os.path.realpath(os.path.expanduser(path))
    return base64.urlsafe_b64encode(real.encode("utf-8")).decode("ascii").rstrip("=")


def copy_model_name(model: str, num_ctx: int, base_num_ctx=None) -> str:
    if base_num_ctx == num_ctx:
        return model
    if num_ctx % 1024 == 0:
        return f"{model}-{num_ctx // 1024}k"
    return f"{model}-ctx{num_ctx}"


def read_kv_config(path: pathlib.Path) -> dict:
    if not path.is_file():
        return {}
    out = {}
    for line in path.read_text(encoding="utf-8", errors="replace").splitlines():
        s = line.strip()
        if not s or s.startswith("#"):
            continue
        if "=" in s:
            k, v = s.split("=", 1)
            k = k.strip()
            v = v.split("#", 1)[0].strip()
            if k in ALLOWED_CONFIG_KEYS and v:
                out[k] = v
    return out


def read_load_conf(path: pathlib.Path) -> list:
    """Return ordered list of {group, name, key, value} entries."""
    if not path.is_file():
        return []
    items = []
    for line in path.read_text(encoding="utf-8", errors="replace").splitlines():
        s = line.strip()
        if not s or s.startswith("#"):
            continue
        m = LOAD_LINE_RE.match(s)
        if m:
            grp, name, val = m.group(1), m.group(2), m.group(3)
            items.append({"group": grp, "name": name, "key": f"{grp}.{name}", "value": val})
    return items


def load_conf_map(items: list) -> dict:
    return {item["key"]: item["value"] for item in items}


def merge_load_conf(defaults: list, user_items: list) -> list:
    user_map = load_conf_map(user_items)
    merged = []
    for item in defaults:
        val = user_map.get(item["key"], item["value"])
        merged.append({**item, "value": val})
    return merged


def write_config_file(path: pathlib.Path, values: dict) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    lines = [
        "# url: an Ollama server, http://host:port or https://host:port.",
        f"url={values['url'].strip().rstrip('/')}",
        "",
        "# model: a model on the server with the tools capability.",
        f"model={values['model'].strip()}",
        "",
        "# context_length: a token count above 0, plain (65536) or in units of 1024 with k (64k).",
        f"context_length={values['context_length'].strip()}",
    ]
    out_tok = (values.get("output_tokens") or "").strip()
    if out_tok:
        lines += [
            "",
            "# output_tokens: optional max output tokens override.",
            f"output_tokens={out_tok}",
        ]
    path.write_text("\n".join(lines) + "\n", encoding="utf-8")


def write_load_conf_file(path: pathlib.Path, overrides: dict) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    out = []
    for line in REPO_LOAD_CONF.read_text(encoding="utf-8").splitlines():
        m = LOAD_LINE_RE.match(line.strip())
        if m:
            key = f"{m.group(1)}.{m.group(2)}"
            val = overrides.get(key, m.group(3))
            if val not in ("on", "off"):
                raise ValueError(f"invalid value for {key}: {val!r}")
            out.append(f"{key}={val}")
        else:
            out.append(line)
    path.write_text("\n".join(out) + "\n", encoding="utf-8")


def read_gui_prefs() -> dict:
    p = conf_dir() / "gui.json"
    if not p.is_file():
        return {}
    try:
        return json.loads(p.read_text(encoding="utf-8"))
    except Exception:
        return {}


def write_gui_prefs(prefs: dict) -> None:
    p = conf_dir() / "gui.json"
    p.parent.mkdir(parents=True, exist_ok=True)
    existing = read_gui_prefs()
    existing.update(prefs)
    p.write_text(json.dumps(existing, indent=2) + "\n", encoding="utf-8")


def ollama_request(base_url: str, endpoint: str, payload=None, timeout: float = 5.0) -> dict:
    url = base_url.rstrip("/") + endpoint
    data = None
    headers = {}
    if payload is not None:
        data = json.dumps(payload).encode("utf-8")
        headers["Content-Type"] = "application/json"
    req = urllib.request.Request(url, data=data, headers=headers)
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        return json.loads(resp.read().decode("utf-8"))


def parse_num_ctx_from_params(params: str):
    for line in (params or "").splitlines():
        parts = line.split()
        if len(parts) >= 2 and parts[0] == "num_ctx":
            try:
                return int(parts[1])
            except ValueError:
                return None
    return None


def parse_max_context(model_info: dict):
    if not isinstance(model_info, dict):
        return None
    for k, v in model_info.items():
        if k.endswith(".context_length") and isinstance(v, (int, float)) and v > 0:
            return int(v)
    return None


def inspect_ollama(base_url: str) -> dict:
    base_url = base_url.strip().rstrip("/")
    if not base_url.startswith(("http://", "https://")):
        raise ValueError("URL must start with http:// or https://")

    ver_data = ollama_request(base_url, "/api/version", timeout=4.0)
    tags_data = ollama_request(base_url, "/api/tags", timeout=6.0)
    raw_models = tags_data.get("models") or []

    def fetch_one(entry: dict) -> dict:
        name = entry.get("name", "")
        info = {}
        try:
            info = ollama_request(base_url, "/api/show", {"model": name}, timeout=5.0)
        except Exception:
            info = {}
        details = info.get("details") or entry.get("details") or {}
        caps = info.get("capabilities") or []
        return {
            "name": name,
            "size": entry.get("size", 0),
            "family": details.get("family", ""),
            "parameter_size": details.get("parameter_size", ""),
            "quantization_level": details.get("quantization_level", ""),
            "capabilities": caps,
            "has_tools": "tools" in caps,
            "has_thinking": "thinking" in caps,
            "has_vision": "vision" in caps,
            "num_ctx": parse_num_ctx_from_params(info.get("parameters", "")),
            "max_context": parse_max_context(info.get("model_info") or {}),
        }

    detailed = []
    if raw_models:
        with concurrent.futures.ThreadPoolExecutor(max_workers=6) as pool:
            detailed = list(pool.map(fetch_one, raw_models))

    # Group -<N>k / -ctx<N> copies onto their base model when the base exists.
    all_names = {m["name"] for m in detailed}
    copies_by_base = collections.defaultdict(list)
    copy_names = set()
    for m in detailed:
        match = COPY_SUFFIX_RE.match(m["name"])
        if match and match.group("base") in all_names:
            ctx = m["num_ctx"]
            if ctx is None:
                ctx = int(match.group("k")) * 1024 if match.group("k") else int(match.group("raw"))
            copies_by_base[match.group("base")].append({"name": m["name"], "num_ctx": ctx})
            copy_names.add(m["name"])

    tools_models = []
    non_tools_models = []
    for m in sorted(detailed, key=lambda x: x["name"].lower()):
        if m["name"] in copy_names:
            continue
        m["existing_copies"] = sorted(copies_by_base.get(m["name"], []), key=lambda c: c["num_ctx"])
        if m["has_tools"]:
            tools_models.append(m)
        else:
            non_tools_models.append(m)

    return {
        "url": base_url,
        "version": ver_data.get("version", "unknown"),
        "tools_models": tools_models,
        "non_tools_count": len(non_tools_models),
        "non_tools_models": [m["name"] for m in non_tools_models],
    }


def build_opencode_env_and_config(
    url: str,
    copy_model: str,
    num_ctx: int,
    output_tokens: int,
    has_thinking: bool,
    has_vision: bool,
    load_conf_overrides: dict,
) -> tuple:
    """Delegate directly to lib/opencode.sh so CLI and Web GUI share one source of truth."""
    with tempfile.NamedTemporaryFile("w", suffix=".conf", delete=False, encoding="utf-8") as tmp:
        tmp_path = pathlib.Path(tmp.name)
    try:
        write_load_conf_file(tmp_path, load_conf_overrides)
        script = (
            'set -euo pipefail\n'
            'die() { printf "%s\\n" "$@" >&2; exit 1; }\n'
            'source "$1"\n'
            'opencode_read_load_conf "$2"\n'
            'cfg=$(opencode_build_config "$3" "$4" "$5" "$6" "$7" "$8")\n'
            'jq -nc --argjson cfg "$cfg" --arg envs "$(printf "%s\\n" "${FEATURE_ENV[@]}")" '
            "'{config: $cfg, env: ($envs | split(\"\\n\") | map(select(length > 0)))}'"
        )
        res = subprocess.run(
            [
                "bash",
                "-c",
                script,
                "_",
                str(LIB_OPENCODE),
                str(tmp_path),
                url.rstrip("/"),
                copy_model,
                str(num_ctx),
                str(output_tokens),
                "true" if has_thinking else "false",
                "true" if has_vision else "false",
            ],
            capture_output=True,
            text=True,
            check=True,
        )
        parsed = json.loads(res.stdout)
        env_map = {}
        for item in parsed.get("env", []):
            if "=" in item:
                k, v = item.split("=", 1)
                env_map[k] = v
        return env_map, parsed["config"]
    finally:
        try:
            tmp_path.unlink()
        except OSError:
            pass


def find_opencode_bin() -> str:
    found = shutil.which("opencode")
    if found:
        return found
    fallback = pathlib.Path.home() / ".opencode" / "bin" / "opencode"
    if fallback.is_file() and os.access(fallback, os.X_OK):
        return str(fallback)
    raise FileNotFoundError("opencode not found (checked PATH and ~/.opencode/bin/opencode)")


def pick_free_port(preferred: int = 4096, host: str = "127.0.0.1") -> int:
    for port in [preferred] + list(range(preferred + 1, preferred + 30)):
        with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
            try:
                s.bind((host, port))
                return port
            except OSError:
                continue
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
        s.bind((host, 0))
        return s.getsockname()[1]


class RuntimeManager:
    def __init__(self, bind_host: str = "127.0.0.1"):
        self.lock = threading.Lock()
        self.bind_host = bind_host
        self.proc = None
        self.phase = "idle"  # idle | creating_copy | starting | running | error
        self.error = ""
        self.opencode_url = ""
        self.model = ""
        self.copy_model = ""
        self.num_ctx = 0
        self.workspace = ""
        self.last_params = None
        self.logs = collections.deque(maxlen=200)

    def _append_log(self, line: str) -> None:
        with self.lock:
            self.logs.append(line.rstrip("\n"))

    def _drain(self, proc: subprocess.Popen) -> None:
        try:
            assert proc.stdout is not None
            for line in proc.stdout:
                self._append_log(line)
        except Exception:
            pass
        code = proc.wait()
        with self.lock:
            if self.proc is proc:
                self.proc = None
                if self.phase == "running":
                    self.phase = "idle"
                    self.logs.append(f"[opencode exited with code {code}]")

    def status(self) -> dict:
        with self.lock:
            alive = self.proc is not None and self.proc.poll() is None
            if not alive and self.phase == "running":
                self.phase = "idle"
                self.proc = None
            return {
                "running": alive and self.phase == "running",
                "phase": self.phase,
                "error": self.error,
                "opencode_url": self.opencode_url if alive else "",
                "model": self.model,
                "copy_model": self.copy_model,
                "num_ctx": self.num_ctx,
                "workspace": self.workspace,
                "pid": self.proc.pid if alive else None,
                "logs": list(self.logs),
            }

    def stop(self) -> None:
        with self.lock:
            proc = self.proc
            self.proc = None
            self.phase = "idle"
            self.error = ""
            self.opencode_url = ""
        if proc and proc.poll() is None:
            try:
                proc.terminate()
                proc.wait(timeout=4)
            except Exception:
                try:
                    proc.kill()
                except Exception:
                    pass

    def launch(self, params: dict) -> dict:
        self.stop()
        with self.lock:
            self.last_params = params
            self.phase = "creating_copy"
            self.error = ""
            self.logs.clear()
            self.model = params["model"]
            self.workspace = params["workspace"]
        t = threading.Thread(target=self._launch_worker, args=(params,), daemon=True)
        t.start()
        return self.status()

    def _launch_worker(self, params: dict) -> None:
        try:
            url = params["url"].strip().rstrip("/")
            model = params["model"].strip()
            num_ctx = parse_token_count(params["context_length"])
            out_tokens = derive_output_tokens(num_ctx, params.get("output_tokens", ""))
            workspace = os.path.expanduser(params.get("workspace") or str(pathlib.Path.home()))
            if not os.path.isdir(workspace):
                raise ValueError(f"workspace folder does not exist: {workspace}")

            # 1. Inspect base model capabilities & num_ctx
            show = ollama_request(url, "/api/show", {"model": model}, timeout=6.0)
            caps = show.get("capabilities") or []
            if "tools" not in caps:
                raise ValueError(f"{model} does not report tools capability on {url}")
            base_num_ctx = parse_num_ctx_from_params(show.get("parameters", ""))
            copy = copy_model_name(model, num_ctx, base_num_ctx)

            with self.lock:
                self.copy_model = copy
                self.num_ctx = num_ctx

            # 2. Ensure context-length copy exists
            need_create = True
            if copy == model:
                need_create = False
            else:
                try:
                    copy_show = ollama_request(url, "/api/show", {"model": copy}, timeout=5.0)
                    if parse_num_ctx_from_params(copy_show.get("parameters", "")) == num_ctx:
                        need_create = False
                except Exception:
                    need_create = True

            if need_create:
                self._append_log(f"creating {copy} from {model} with num_ctx {num_ctx}...")
                resp = ollama_request(
                    url,
                    "/api/create",
                    {"model": copy, "from": model, "parameters": {"num_ctx": num_ctx}, "stream": False},
                    timeout=120.0,
                )
                if resp.get("status") != "success":
                    raise RuntimeError(f"could not create {copy}: {resp}")
                self._append_log(f"created {copy}")

            # 3. Build OPENCODE_CONFIG_CONTENT + OPENCODE_* env
            with self.lock:
                self.phase = "starting"

            env_map, cfg_obj = build_opencode_env_and_config(
                url,
                copy,
                num_ctx,
                out_tokens,
                "thinking" in caps,
                "vision" in caps,
                params.get("load_conf") or {},
            )
            oc_bin = find_opencode_bin()
            port = pick_free_port(4096, self.bind_host)

            env = os.environ.copy()
            env.update(env_map)
            env["OPENCODE_CONFIG_CONTENT"] = json.dumps(cfg_obj, separators=(",", ":"))

            cmd = [oc_bin, "serve", "--hostname", self.bind_host, "--port", str(port)]
            self._append_log(f"starting: {' '.join(cmd)} (cwd={workspace})")
            proc = subprocess.Popen(
                cmd,
                cwd=workspace,
                env=env,
                stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT,
                text=True,
                bufsize=1,
            )
            with self.lock:
                self.proc = proc

            threading.Thread(target=self._drain, args=(proc,), daemon=True).start()

            # 4. Wait for HTTP readiness
            target_host = "127.0.0.1" if self.bind_host in ("127.0.0.1", "0.0.0.0") else self.bind_host
            probe_url = f"http://{target_host}:{port}/"
            deadline = time.time() + 20.0
            ready = False
            while time.time() < deadline:
                if proc.poll() is not None:
                    raise RuntimeError(f"opencode exited early with code {proc.returncode}")
                try:
                    with urllib.request.urlopen(probe_url, timeout=1.0):
                        ready = True
                        break
                except urllib.error.HTTPError:
                    ready = True
                    break
                except Exception:
                    time.sleep(0.25)

            if not ready:
                raise RuntimeError("timed out waiting for opencode web server to listen")

            slug = encode_opencode_dir(workspace)
            with self.lock:
                self.opencode_url = f"http://{target_host}:{port}/{slug}/session"
                self.phase = "running"
                self.error = ""
        except Exception as exc:
            self._append_log(f"ERROR: {exc}")
            with self.lock:
                self.phase = "error"
                self.error = str(exc)


class LauncherHandler(http.server.SimpleHTTPRequestHandler):
    runtime: RuntimeManager = None  # type: ignore

    def __init__(self, *args, **kwargs):
        super().__init__(*args, directory=str(STATIC_DIR), **kwargs)

    def log_message(self, format, *args):
        # Keep terminal quiet unless debugging.
        if os.environ.get("OPENCODE_OLLAMA_GUI_DEBUG"):
            super().log_message(format, *args)

    def _send_json(self, data: dict, status: int = 200) -> None:
        raw = json.dumps(data).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(raw)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(raw)

    def _read_json(self) -> dict:
        length = int(self.headers.get("Content-Length") or "0")
        if length <= 0:
            return {}
        body = self.rfile.read(length)
        return json.loads(body.decode("utf-8"))

    def do_GET(self):
        if self.path == "/api/state":
            cdir = conf_dir()
            cfg = read_kv_config(cdir / "config")
            defaults = read_load_conf(REPO_LOAD_CONF)
            user_load = read_load_conf(cdir / "load.conf")
            merged_load = merge_load_conf(defaults, user_load)
            prefs = read_gui_prefs()
            default_ws = prefs.get("workspace") or os.getcwd()
            has_config = all(cfg.get(k) for k in ("url", "model", "context_length"))
            return self._send_json(
                {
                    "has_config": has_config,
                    "config_dir": str(cdir),
                    "config": {
                        "url": cfg.get("url", ""),
                        "model": cfg.get("model", ""),
                        "context_length": cfg.get("context_length", "64k"),
                        "output_tokens": cfg.get("output_tokens", ""),
                    },
                    "workspace": default_ws,
                    "theme": prefs.get("theme", "system"),
                    "load_conf": merged_load,
                    "load_conf_defaults": defaults,
                    "runtime": self.runtime.status(),
                }
            )
        if self.path == "/api/runtime":
            return self._send_json(self.runtime.status())
        return super().do_GET()

    def do_POST(self):
        try:
            body = self._read_json()
        except Exception as exc:
            return self._send_json({"error": f"invalid JSON: {exc}"}, status=400)

        if self.path == "/api/ollama/query":
            url = (body.get("url") or "").strip()
            try:
                return self._send_json(inspect_ollama(url))
            except urllib.error.URLError as exc:
                reason = getattr(exc, "reason", exc)
                return self._send_json({"error": f"Cannot reach Ollama at {url}: {reason}"}, status=502)
            except Exception as exc:
                return self._send_json({"error": str(exc)}, status=400)

        if self.path == "/api/config/save":
            try:
                cdir = conf_dir()
                if body.get("config"):
                    cfg = body["config"]
                    if not all(cfg.get(k) for k in ("url", "model", "context_length")):
                        raise ValueError("url, model, and context_length are required")
                    parse_token_count(cfg["context_length"])
                    if cfg.get("output_tokens"):
                        parse_token_count(cfg["output_tokens"])
                    write_config_file(cdir / "config", cfg)
                if body.get("load_conf"):
                    write_load_conf_file(cdir / "load.conf", body["load_conf"])
                prefs = {}
                if "workspace" in body:
                    prefs["workspace"] = body["workspace"]
                if "theme" in body:
                    prefs["theme"] = body["theme"]
                if prefs:
                    write_gui_prefs(prefs)
                return self._send_json({"ok": True})
            except Exception as exc:
                return self._send_json({"error": str(exc)}, status=400)

        if self.path == "/api/preview":
            try:
                url = (body.get("url") or "http://localhost:11434").strip()
                model = (body.get("model") or "model").strip()
                num_ctx = parse_token_count(body.get("context_length") or "64k")
                out_tokens = derive_output_tokens(num_ctx, body.get("output_tokens") or "")
                copy = copy_model_name(model, num_ctx, body.get("base_num_ctx"))
                env_map, cfg_obj = build_opencode_env_and_config(
                    url,
                    copy,
                    num_ctx,
                    out_tokens,
                    bool(body.get("has_thinking")),
                    bool(body.get("has_vision")),
                    body.get("load_conf") or {},
                )
                return self._send_json({"copy_model": copy, "num_ctx": num_ctx, "output_tokens": out_tokens, "env": env_map, "config": cfg_obj})
            except Exception as exc:
                return self._send_json({"error": str(exc)}, status=400)

        if self.path == "/api/launch":
            try:
                url = (body.get("url") or "").strip()
                model = (body.get("model") or "").strip()
                ctx = (body.get("context_length") or "").strip()
                if not (url and model and ctx):
                    raise ValueError("url, model, and context_length are required")
                parse_token_count(ctx)
                if body.get("output_tokens"):
                    parse_token_count(body["output_tokens"])
                if body.get("save", True):
                    cdir = conf_dir()
                    write_config_file(
                        cdir / "config",
                        {
                            "url": url,
                            "model": model,
                            "context_length": ctx,
                            "output_tokens": body.get("output_tokens") or "",
                        },
                    )
                    if body.get("load_conf"):
                        write_load_conf_file(cdir / "load.conf", body["load_conf"])
                    if body.get("workspace"):
                        write_gui_prefs({"workspace": body["workspace"]})
                state = self.runtime.launch(body)
                return self._send_json(state)
            except Exception as exc:
                return self._send_json({"error": str(exc)}, status=400)

        if self.path == "/api/stop":
            self.runtime.stop()
            return self._send_json(self.runtime.status())

        if self.path == "/api/restart":
            with self.runtime.lock:
                params = self.runtime.last_params
            if not params:
                return self._send_json({"error": "nothing launched yet"}, status=400)
            return self._send_json(self.runtime.launch(params))

        if self.path == "/api/probe":
            try:
                res = subprocess.run(
                    [str(PROBE_SCRIPT)],
                    cwd=str(REPO_DIR),
                    capture_output=True,
                    text=True,
                    timeout=30,
                )
                return self._send_json(
                    {
                        "ok": res.returncode == 0,
                        "exit_code": res.returncode,
                        "output": (res.stdout + ("\n" + res.stderr if res.stderr else "")).strip(),
                    }
                )
            except Exception as exc:
                return self._send_json({"ok": False, "exit_code": 1, "output": str(exc)}, status=500)

        return self._send_json({"error": "not found"}, status=404)


class ThreadedHTTPServer(socketserver.ThreadingMixIn, http.server.HTTPServer):
    daemon_threads = True
    allow_reuse_address = True


def main() -> int:
    parser = argparse.ArgumentParser(description="Local launcher Web GUI for opencode-ollama")
    parser.add_argument("--host", default="127.0.0.1", help="Bind address (default: 127.0.0.1)")
    parser.add_argument("--port", type=int, default=4097, help="Port (default: 4097)")
    parser.add_argument("--no-open", action="store_true", help="Do not auto-open browser")
    args = parser.parse_args()

    runtime = RuntimeManager(bind_host=args.host)
    LauncherHandler.runtime = runtime

    server = ThreadedHTTPServer((args.host, args.port), LauncherHandler)
    display_host = "127.0.0.1" if args.host == "0.0.0.0" else args.host
    url = f"http://{display_host}:{args.port}"
    print(f"opencode-ollama GUI listening on {url}", flush=True)

    def handle_sig(_signum, _frame):
        runtime.stop()
        threading.Thread(target=server.shutdown, daemon=True).start()

    signal.signal(signal.SIGINT, handle_sig)
    signal.signal(signal.SIGTERM, handle_sig)

    if not args.no_open:
        threading.Timer(0.4, lambda: webbrowser.open(url)).start()

    try:
        server.serve_forever()
    finally:
        runtime.stop()
        server.server_close()
    return 0


if __name__ == "__main__":
    sys.exit(main())
