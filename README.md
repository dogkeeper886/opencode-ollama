# opencode-ollama

OpenCode talks to Ollama through `@ai-sdk/openai-compatible` (`/v1/chat/completions`),
which carries no `num_ctx` field. Without a model copy that sets `num_ctx`, Ollama
serves requests at its server default (often 4096 tokens) and silently cuts the
conversation. Out of the box, OpenCode also loads cloud-auth plugins, fetches
`models.dev`, scans `~/.claude/skills/` and `~/.agents/skills/`, sends a background
title-generation request after turn 1 that evicts a single-slot KV cache, and
exposes tools like `websearch` (which calls remote Exa/Parallel MCP endpoints) and
`task` (which spawns parallel subagents).

**`opencode-ollama` launches OpenCode on a lightweight Ollama model copy with the
context length built in**, auto-detects model capabilities from `/api/show`, and
applies a lean local-only session profile via `OPENCODE_CONFIG_CONTENT` and
`OPENCODE_*` env vars without modifying `opencode.json` on disk.

## Quick start

Requires `opencode` (on `PATH` or at `~/.opencode/bin/opencode`), `curl`, `jq`, and
a reachable Ollama server.

```bash
make install config
```

Edit `~/.config/opencode-ollama/config` if needed, then run:

```bash
opencode-ollama                                  # model and context length from config
opencode-ollama gui                              # launch browser front door (works with no config yet)
opencode-ollama gemma4:26b                       # switch model for one session
opencode-ollama --context-length 32k gemma4:26b  # override context length
opencode-ollama run "explain this repo"          # pass OpenCode subcommands directly
opencode-ollama --print-config                   # inspect generated env + JSON
```

## Launcher Web GUI

Run `opencode-ollama gui` (or `make gui`) to open the local front door at
`http://127.0.0.1:4097`:

- **First-time launch (no config):** guides you through Ollama URL → tools-capable
  model query (`/api/tags` + `/api/show`) → `64k`–`256k` context length (capped to
  the model's trained max) → Save & Launch.
- **Returning launch (saved config):** opens directly to a 1-click launch card with
  quick model/context switchers, a slide-over Detail Drawer for editing `load.conf`
  skills/tools/agents/features and URL, and a Diagnostics view for generated JSON,
  `make probe` drift checks, and server logs.
- Flow and visual design docs: [docs/web-gui-flow.md](docs/web-gui-flow.md) and
  [docs/web-gui-style.md](docs/web-gui-style.md).

## Settings

Precedence: **command line > environment > `~/.config/opencode-ollama/config`**.
Required settings have no hidden defaults.

| Setting | Command line | Environment | Config file | Required |
|---|---|---|---|---|
| Server URL | — | `OPENCODE_OLLAMA_URL` | `url` | Yes |
| Model | first non-subcommand arg | `OPENCODE_OLLAMA_MODEL` | `model` | Yes |
| Context length | `--context-length` | `OPENCODE_OLLAMA_CONTEXT_LENGTH` | `context_length` | Yes |
| Max output tokens | `--output-tokens` | `OPENCODE_OLLAMA_OUTPUT_TOKENS` | `output_tokens` | No (`min(16384, num_ctx / 4)`) |

Run `make config` after `git pull` to merge new template keys while preserving your
values (previous files are saved as `.bak`).

## Context length & capability detection

- Creates `<model>-64k` (or `<model>-ctx<N>`) once via `/api/create` with
  `parameters.num_ctx`, sharing base weights, and reuses it on later launches.
  If the model you pass already has that exact `num_ctx`, it is reused directly.
- Inspects `/api/show` capabilities (`tools`, `thinking`, `vision`) to populate
  `tool_call`, `reasoning`, and `attachment`/`modalities` automatically.

## Session profile (`load.conf`)

`~/.config/opencode-ollama/load.conf` controls four groups (`on` | `off`), injected
into each session via `OPENCODE_CONFIG_CONTENT` and `OPENCODE_*` env vars:

- `skill.<name>` — built-in skills (default: `customize-opencode=off`).
- `agent.<name>` — built-in hidden/sub-agents (default: `title=off` to stop the
  turn-1 cache-evicting side request; `general=off`, `explore=off`).
- `tool.<name>` — built-in tools; `off` denies the tool in `permission`, stripping
  its schema from the LLM prompt (default: coding tools `on`; `websearch`,
  `webfetch`, `task`, `todowrite` `off`).
- `feature.<name>` — runtime flags (default: `auto-compact=on`, `project-config=on`;
  cloud, update, LSP/formatter, and external `~/.claude`/`~/.agents` scans `off`).

## Server settings (`ollama37` / Ollama)

| Setting | Effect |
|---|---|
| `OLLAMA_KEEP_ALIVE=2h` | Keeps the model loaded between turns and short breaks. |
| `OLLAMA_CACHE_RAM` (4096 MiB default in `ollama37`) | Saves KV cache to host RAM before another request overwrites the slot. |
| `OLLAMA_NUM_PARALLEL=2` + `OLLAMA_MULTIUSER_CACHE=1` | Keeps concurrent requests on separate slots when VRAM allows (note: recurrent models like Qwen3.5/DeltaNet run single-slot). |

## Maintaining across OpenCode upgrades

Run `make probe` after upgrading OpenCode. It runs offline in an isolated `/tmp`
XDG sandbox (no Ollama server or LLM call needed) to:
1. Validate generated `OPENCODE_CONFIG_CONTENT` via `opencode debug config`.
2. Diff OpenCode's live built-in skills and `build`-agent tools against `load.conf`.
3. Confirm every `tool.*=off` resolves to `false` in `opencode debug agent build`.

Last tested: OpenCode `1.19.6`.
