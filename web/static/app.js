/* Zero-dependency state machine & API client for opencode-ollama Web GUI. */
(() => {
  const PRESET_BYTES = { "64k": 65536, "128k": 131072, "192k": 196608, "256k": 262144 };
  const GROUP_TITLES = {
    agent: "Agents (KV-cache & subagents)",
    tool: "Built-in Tools",
    skill: "Built-in Skills",
    feature: "Runtime Features (local-only)",
  };

  const S = {
    hasConfig: false,
    config: { url: "http://localhost:11434", model: "", context_length: "64k", output_tokens: "" },
    workspace: "",
    theme: "system",
    loadConf: [],
    loadConfDefaults: [],
    ollama: null,        // { url, version, tools_models, non_tools_count, non_tools_models }
    ollamaError: "",
    querying: false,
    runtime: { running: false, phase: "idle", error: "", opencode_url: "", logs: [] },
    pollTimer: null,
    autoOpenedUrl: "",
    drawerMode: null,    // null | "profile" | "url" | "model" | "advanced"
    customCtx: false,
  };

  const $ = (id) => document.getElementById(id);

  async function api(path, body) {
    const opts = body === undefined
      ? { method: "GET" }
      : { method: "POST", headers: { "Content-Type": "application/json" }, body: JSON.stringify(body) };
    const res = await fetch(path, opts);
    const data = await res.json().catch(() => ({}));
    if (!res.ok) throw new Error(data.error || `HTTP ${res.status}`);
    return data;
  }

  function parseTokens(raw) {
    const s = String(raw || "").trim();
    const km = /^([0-9]+)[kK]$/.exec(s);
    if (km) return parseInt(km[1], 10) * 1024;
    if (/^[0-9]+$/.test(s)) return parseInt(s, 10);
    return 0;
  }

  function fmtBytes(n) {
    if (!n) return "—";
    const gb = n / (1024 ** 3);
    return gb >= 1 ? `${gb.toFixed(1)} GiB` : `${(n / (1024 ** 2)).toFixed(0)} MiB`;
  }

  function fmtCtx(n) {
    if (!n) return "unknown";
    return n % 1024 === 0 ? `${n / 1024}k (${n.toLocaleString()})` : n.toLocaleString();
  }

  function loadConfMap() {
    const out = {};
    for (const item of S.loadConf) out[item.key] = item.value;
    return out;
  }

  function selectedModelObj() {
    if (!S.ollama || !S.ollama.tools_models) return null;
    return S.ollama.tools_models.find((m) => m.name === S.config.model) || null;
  }

  function applyTheme(mode) {
    S.theme = mode;
    if (mode === "dark" || mode === "light") {
      document.documentElement.setAttribute("data-theme", mode);
    } else {
      document.documentElement.removeAttribute("data-theme");
    }
    $("theme-btn").textContent = mode === "dark" ? "Dark" : mode === "light" ? "Light" : "Auto";
  }

  function renderProfilePill() {
    const toolsOn = S.loadConf.filter((i) => i.group === "tool" && i.value === "on").length;
    const toolsAll = S.loadConf.filter((i) => i.group === "tool").length;
    const agentsOff = S.loadConf.filter((i) => i.group === "agent" && i.value === "off").length;
    const cloudKeys = ["feature.models-fetch", "feature.default-plugins", "feature.auto-update", "feature.share", "tool.websearch"];
    const cloudOn = S.loadConf.filter((i) => cloudKeys.includes(i.key) && i.value === "on").length;
    const modeLabel = cloudOn === 0 ? "Lean local" : "Custom";
    $("profile-summary").textContent = `Profile: ${modeLabel} · ${toolsOn}/${toolsAll} tools · ${cloudOn} cloud`;
    $("profile-sub").textContent = `${agentsOff} background/sub-agents disabled — click to edit load.conf`;
  }

  function renderModelControls() {
    const models = (S.ollama && S.ollama.tools_models) || [];
    const sel = $("model-select");
    sel.innerHTML = "";
    for (const m of models) {
      const opt = document.createElement("option");
      opt.value = m.name;
      opt.textContent = m.name;
      sel.appendChild(opt);
    }
    if (!models.some((m) => m.name === S.config.model) && models.length > 0) {
      S.config.model = models[0].name;
    }
    sel.value = S.config.model;

    const firstTime = !S.hasConfig;
    $("model-label").textContent = firstTime ? `2. Model (${models.length} tools-capable)` : "Model";
    $("ctx-label").textContent = firstTime ? "3. Context Length" : "Context Length";
    $("non-tools-hint").textContent = S.ollama && S.ollama.non_tools_count > 0
      ? `+ ${S.ollama.non_tools_count} without tools`
      : "";

    const mObj = selectedModelObj();
    const capsEl = $("model-caps");
    capsEl.innerHTML = "";
    if (mObj) {
      if (mObj.has_thinking) capsEl.insertAdjacentHTML("beforeend", '<span class="chip">thinking</span>');
      if (mObj.has_vision) capsEl.insertAdjacentHTML("beforeend", '<span class="chip">vision</span>');
      if (mObj.parameter_size) capsEl.insertAdjacentHTML("beforeend", `<span class="hint">${mObj.parameter_size} ${mObj.quantization_level || ""}</span>`);
    }
    renderContextControls();
  }

  function renderContextControls() {
    const mObj = selectedModelObj();
    const maxCtx = mObj && mObj.max_context ? mObj.max_context : 0;
    const curVal = S.config.context_length || "64k";
    const curNum = parseTokens(curVal);
    const isPreset = Object.prototype.hasOwnProperty.call(PRESET_BYTES, curVal.toLowerCase());

    // Clamp preset selection if model's trained max is smaller than current choice.
    if (maxCtx && curNum > maxCtx && isPreset) {
      const fallback = Object.keys(PRESET_BYTES).reverse().find((k) => PRESET_BYTES[k] <= maxCtx);
      if (fallback) {
        S.config.context_length = fallback;
      } else {
        S.config.context_length = String(maxCtx);
        S.customCtx = true;
      }
    }

    const activeVal = S.config.context_length;
    const activeNum = parseTokens(activeVal);
    const activePreset = !S.customCtx && Object.prototype.hasOwnProperty.call(PRESET_BYTES, activeVal.toLowerCase())
      ? activeVal.toLowerCase()
      : "custom";

    for (const btn of $("preset-grid").querySelectorAll(".preset")) {
      const k = btn.dataset.ctx;
      const tokens = PRESET_BYTES[k];
      btn.disabled = Boolean(maxCtx && tokens && tokens > maxCtx);
      btn.classList.toggle("is-active", k === activePreset);
    }

    const customRow = $("custom-ctx-row");
    customRow.classList.toggle("hidden", activePreset !== "custom");
    if (activePreset === "custom" && $("custom-ctx-input").value !== activeVal) {
      $("custom-ctx-input").value = activeVal;
    }

    $("ctx-hint").textContent = maxCtx
      ? `Model trained max: ${fmtCtx(maxCtx)}`
      : "Presets 64k–256k or any custom token count";

    // Copy status badge (copy ready vs will create)
    const badge = $("copy-status");
    if (mObj && activeNum > 0) {
      const ready =
        mObj.num_ctx === activeNum ||
        (mObj.existing_copies || []).some((c) => c.num_ctx === activeNum);
      badge.className = ready ? "chip chip-ok" : "chip chip-warn";
      badge.textContent = ready ? "copy ready" : "will create copy";
    } else {
      badge.className = "chip hidden";
    }
  }

  function renderStatusAndBanners() {
    const firstTime = !S.hasConfig;
    const chip = $("url-chip");
    const urlInputBox = $("first-time-url");

    if (firstTime) {
      chip.classList.add("hidden");
      urlInputBox.classList.remove("hidden");
      $("url-input").value = S.config.url || "http://localhost:11434";
      $("first-time-status").textContent = S.ollama
        ? `Connected · ollama ${S.ollama.version}`
        : (S.querying ? "Querying…" : "");
    } else {
      urlInputBox.classList.add("hidden");
      chip.classList.remove("hidden");
      const shortUrl = (S.config.url || "").replace(/^https?:\/\//, "");
      $("url-chip-label").textContent = shortUrl || "set URL";
      chip.classList.toggle("is-ok", Boolean(S.ollama && !S.ollamaError));
      chip.classList.toggle("is-err", Boolean(S.ollamaError));
    }

    // Error banner (top of glance)
    const errText = S.ollamaError || (S.runtime.phase === "error" ? S.runtime.error : "");
    const errBanner = $("error-banner");
    if (errText) {
      errBanner.classList.remove("hidden");
      $("error-title").textContent = S.ollamaError ? "Ollama server unreachable" : "Launch failed";
      $("error-sub").textContent = errText;
      $("error-edit-url").classList.toggle("hidden", !S.hasConfig || !S.ollamaError);
    } else {
      errBanner.classList.add("hidden");
    }

    // Running banner
    const runBanner = $("running-banner");
    if (S.runtime.running && S.runtime.opencode_url) {
      runBanner.classList.remove("hidden");
      $("running-sub").textContent = `${S.runtime.copy_model} · ${S.runtime.opencode_url}`;
      $("open-ui-link").href = S.runtime.opencode_url;
    } else {
      runBanner.classList.add("hidden");
    }

    // Empty models state vs Launch controls
    const hasModels = Boolean(S.ollama && S.ollama.tools_models && S.ollama.tools_models.length > 0);
    $("empty-models").classList.toggle("hidden", !(S.ollama && !hasModels));

    const showControls = hasModels || (S.hasConfig && Boolean(S.config.model));
    $("launch-controls").classList.toggle("hidden", !showControls);

    // Launch CTA button state (active / loading / disabled)
    const launchBtn = $("launch-btn");
    const busy = S.runtime.phase === "creating_copy" || S.runtime.phase === "starting";
    launchBtn.disabled = busy || !hasModels || parseTokens(S.config.context_length) <= 0;
    if (S.runtime.phase === "creating_copy") {
      launchBtn.innerHTML = '<span class="spinner" aria-hidden="true"></span><span>Creating model copy…</span>';
    } else if (S.runtime.phase === "starting") {
      launchBtn.innerHTML = '<span class="spinner" aria-hidden="true"></span><span>Starting OpenCode…</span>';
    } else {
      launchBtn.textContent = firstTime ? "Save & Launch OpenCode" : "Launch OpenCode";
    }

    const qBtn = $("query-btn");
    qBtn.disabled = S.querying;
    qBtn.innerHTML = S.querying
      ? '<span class="spinner" aria-hidden="true"></span><span>Querying…</span>'
      : "Query";
  }

  function renderAll() {
    $("workspace-input").value = S.workspace;
    renderProfilePill();
    if (S.ollama) renderModelControls();
    renderStatusAndBanners();
  }

  async function queryOllama(url) {
    const target = (url || "").trim();
    if (!target) return;
    S.config.url = target;
    S.querying = true;
    S.ollamaError = "";
    renderStatusAndBanners();
    try {
      S.ollama = await api("/api/ollama/query", { url: target });
      S.ollamaError = "";
      renderModelControls();
    } catch (err) {
      S.ollama = null;
      S.ollamaError = err.message;
    } finally {
      S.querying = false;
      renderStatusAndBanners();
    }
  }

  /* ==================== DETAIL DRAWER (ONE DRAWER AT A TIME) ==================== */
  function openDrawer(mode) {
    S.drawerMode = mode;
    const body = $("drawer-body");
    const footer = $("drawer-footer");
    body.innerHTML = "";
    footer.innerHTML = "";

    if (mode === "profile") {
      $("drawer-title").textContent = "Session Profile (load.conf)";
      for (const grp of ["agent", "tool", "skill", "feature"]) {
        const items = S.loadConf.filter((i) => i.group === grp);
        if (!items.length) continue;
        const sec = document.createElement("div");
        sec.className = "group";
        sec.innerHTML = `<span class="label">${GROUP_TITLES[grp]}</span>`;
        const list = document.createElement("div");
        list.className = "toggle-group";
        for (const item of items) {
          const row = document.createElement("div");
          row.className = "toggle-row";
          const btn = document.createElement("button");
          btn.type = "button";
          btn.className = `switch-btn ${item.value === "on" ? "is-on" : ""}`;
          btn.textContent = item.value.toUpperCase();
          btn.addEventListener("click", () => {
            item.value = item.value === "on" ? "off" : "on";
            btn.classList.toggle("is-on", item.value === "on");
            btn.textContent = item.value.toUpperCase();
            renderProfilePill();
          });
          row.innerHTML = `<span class="toggle-name">${item.name}</span>`;
          row.appendChild(btn);
          list.appendChild(row);
        }
        sec.appendChild(list);
        body.appendChild(sec);
      }

      const resetBtn = document.createElement("button");
      resetBtn.type = "button";
      resetBtn.className = "btn btn-sm";
      resetBtn.textContent = "Reset defaults";
      resetBtn.addEventListener("click", () => {
        S.loadConf = S.loadConfDefaults.map((x) => ({ ...x }));
        openDrawer("profile");
        renderProfilePill();
      });

      const saveBtn = document.createElement("button");
      saveBtn.type = "button";
      saveBtn.className = "btn btn-sm btn-primary";
      saveBtn.textContent = "Save Profile";
      saveBtn.addEventListener("click", async () => {
        await api("/api/config/save", { load_conf: loadConfMap() });
        closeDrawer();
      });

      footer.append(resetBtn, saveBtn);
    } else if (mode === "url") {
      $("drawer-title").textContent = "Ollama Server URL";
      body.innerHTML = `
        <div class="group">
          <label for="drawer-url-input" class="label">Server URL</label>
          <input id="drawer-url-input" type="url" class="input mono" value="${S.config.url}" placeholder="http://localhost:11434" />
          <span class="hint">Local (http://localhost:11434) or remote host (e.g. K80 server).</span>
        </div>`;
      const applyBtn = document.createElement("button");
      applyBtn.type = "button";
      applyBtn.className = "btn btn-sm btn-primary";
      applyBtn.textContent = "Connect & Query";
      applyBtn.addEventListener("click", async () => {
        const nextUrl = $("drawer-url-input").value.trim();
        closeDrawer();
        await queryOllama(nextUrl);
      });
      footer.append(document.createElement("span"), applyBtn);
    } else if (mode === "model") {
      $("drawer-title").textContent = "Model Details (/api/show)";
      const m = selectedModelObj();
      if (!m) {
        body.innerHTML = '<div class="hint">No model selected.</div>';
      } else {
        const copies = (m.existing_copies || []).map((c) => `${c.name} (${fmtCtx(c.num_ctx)})`).join(", ") || "none";
        body.innerHTML = `
          <dl class="meta-list">
            <dt>Model</dt><dd>${m.name}</dd>
            <dt>Family</dt><dd>${m.family || "—"}</dd>
            <dt>Parameters</dt><dd>${m.parameter_size || "—"}</dd>
            <dt>Quant</dt><dd>${m.quantization_level || "—"}</dd>
            <dt>Disk size</dt><dd>${fmtBytes(m.size)}</dd>
            <dt>Capabilities</dt><dd>${(m.capabilities || []).join(", ") || "—"}</dd>
            <dt>Trained max</dt><dd>${fmtCtx(m.max_context)}</dd>
            <dt>Baked num_ctx</dt><dd>${m.num_ctx ? fmtCtx(m.num_ctx) : "server default"}</dd>
            <dt>Copies</dt><dd>${copies}</dd>
          </dl>`;
      }
      footer.append(document.createElement("span"));
    } else if (mode === "advanced") {
      $("drawer-title").textContent = "Advanced Settings";
      const curNum = parseTokens(S.config.context_length) || 65536;
      const derived = Math.min(16384, Math.floor(curNum / 4));
      body.innerHTML = `
        <div class="group">
          <label for="drawer-out-input" class="label">Max Output Tokens (optional)</label>
          <input id="drawer-out-input" type="text" class="input mono" value="${S.config.output_tokens || ""}" placeholder="auto (${derived})" />
          <span class="hint">Leave blank for min(16384, context_length / 4).</span>
        </div>`;
      const doneBtn = document.createElement("button");
      doneBtn.type = "button";
      doneBtn.className = "btn btn-sm btn-primary";
      doneBtn.textContent = "Apply";
      doneBtn.addEventListener("click", () => {
        S.config.output_tokens = $("drawer-out-input").value.trim();
        closeDrawer();
      });
      footer.append(document.createElement("span"), doneBtn);
    }

    $("scrim").classList.remove("hidden");
    $("drawer").classList.remove("hidden");
  }

  function closeDrawer() {
    S.drawerMode = null;
    $("scrim").classList.add("hidden");
    $("drawer").classList.add("hidden");
  }

  /* ==================== ALTERNATE VIEW: DIAGNOSTICS ==================== */
  async function openDiagnostics() {
    $("launch-view").classList.add("hidden");
    $("diag-view").classList.remove("hidden");
    $("diag-logs").textContent = (S.runtime.logs || []).join("\n") || "(no logs yet)";
    const m = selectedModelObj();
    try {
      const prev = await api("/api/preview", {
        url: S.config.url || "http://localhost:11434",
        model: S.config.model || "model",
        context_length: S.config.context_length || "64k",
        output_tokens: S.config.output_tokens || "",
        base_num_ctx: m ? m.num_ctx : null,
        has_thinking: Boolean(m && m.has_thinking),
        has_vision: Boolean(m && m.has_vision),
        load_conf: loadConfMap(),
      });
      const envLines = Object.entries(prev.env || {}).map(([k, v]) => `export ${k}=${v}`);
      $("diag-env").textContent = envLines.join("\n") || "(none)";
      $("diag-json").textContent = JSON.stringify(prev.config, null, 2);
    } catch (err) {
      $("diag-json").textContent = `Preview error: ${err.message}`;
    }
  }

  function closeDiagnostics() {
    $("diag-view").classList.add("hidden");
    $("launch-view").classList.remove("hidden");
  }

  /* ==================== RUNTIME POLLING & LAUNCH ==================== */
  function startPolling() {
    if (S.pollTimer) return;
    S.pollTimer = setInterval(async () => {
      try {
        S.runtime = await api("/api/runtime");
        renderStatusAndBanners();
        if (!$("diag-view").classList.contains("hidden")) {
          $("diag-logs").textContent = (S.runtime.logs || []).join("\n") || "(no logs yet)";
        }
        if (S.runtime.running && S.runtime.opencode_url && S.autoOpenedUrl !== S.runtime.opencode_url) {
          S.autoOpenedUrl = S.runtime.opencode_url;
          window.open(S.runtime.opencode_url, "_blank", "noopener");
        }
        if (S.runtime.phase === "idle" || S.runtime.phase === "error") {
          stopPolling();
        }
      } catch (_) {}
    }, 600);
  }

  function stopPolling() {
    if (S.pollTimer) {
      clearInterval(S.pollTimer);
      S.pollTimer = null;
    }
  }

  async function doLaunch() {
    S.workspace = $("workspace-input").value.trim();
    S.autoOpenedUrl = "";
    try {
      S.runtime = await api("/api/launch", {
        url: S.config.url,
        model: S.config.model,
        context_length: S.config.context_length,
        output_tokens: S.config.output_tokens,
        workspace: S.workspace,
        load_conf: loadConfMap(),
        save: true,
      });
      S.hasConfig = true;
      renderAll();
      startPolling();
    } catch (err) {
      S.runtime = { ...S.runtime, phase: "error", error: err.message };
      renderStatusAndBanners();
    }
  }

  /* ==================== WIRE EVENTS ==================== */
  function bindEvents() {
    $("query-btn").addEventListener("click", () => queryOllama($("url-input").value));
    $("url-input").addEventListener("keydown", (e) => {
      if (e.key === "Enter") queryOllama($("url-input").value);
    });
    $("url-chip").addEventListener("click", () => openDrawer("url"));
    $("error-edit-url").addEventListener("click", () => openDrawer("url"));
    $("error-retry").addEventListener("click", () => queryOllama(S.config.url));
    $("empty-refresh-btn").addEventListener("click", () => queryOllama(S.config.url));

    $("model-select").addEventListener("change", (e) => {
      S.config.model = e.target.value;
      renderModelControls();
    });
    $("model-info-btn").addEventListener("click", () => openDrawer("model"));

    $("preset-grid").addEventListener("click", (e) => {
      const btn = e.target.closest(".preset");
      if (!btn || btn.disabled) return;
      const k = btn.dataset.ctx;
      if (k === "custom") {
        S.customCtx = true;
      } else {
        S.customCtx = false;
        S.config.context_length = k;
      }
      renderContextControls();
      renderStatusAndBanners();
    });

    $("custom-ctx-input").addEventListener("input", (e) => {
      S.config.context_length = e.target.value.trim();
      renderContextControls();
      renderStatusAndBanners();
    });

    $("profile-pill").addEventListener("click", () => openDrawer("profile"));
    $("advanced-btn").addEventListener("click", () => openDrawer("advanced"));
    $("launch-btn").addEventListener("click", doLaunch);

    $("stop-btn").addEventListener("click", async () => {
      S.runtime = await api("/api/stop", {});
      renderStatusAndBanners();
    });
    $("restart-btn").addEventListener("click", async () => {
      S.autoOpenedUrl = "";
      S.runtime = await api("/api/restart", {});
      renderStatusAndBanners();
      startPolling();
    });

    $("scrim").addEventListener("click", closeDrawer);
    $("drawer-close").addEventListener("click", closeDrawer);
    document.addEventListener("keydown", (e) => {
      if (e.key === "Escape" && S.drawerMode) closeDrawer();
    });

    $("diag-btn").addEventListener("click", openDiagnostics);
    $("diag-back-btn").addEventListener("click", closeDiagnostics);
    $("probe-btn").addEventListener("click", async () => {
      const btn = $("probe-btn");
      btn.disabled = true;
      btn.innerHTML = '<span class="spinner" aria-hidden="true"></span><span>Probing…</span>';
      $("probe-output").textContent = "Running scripts/probe-opencode.sh…";
      try {
        const res = await api("/api/probe", {});
        $("probe-output").textContent = `${res.ok ? "PASS" : "FAIL"} (exit ${res.exit_code})\n\n${res.output}`;
      } catch (err) {
        $("probe-output").textContent = `ERROR: ${err.message}`;
      } finally {
        btn.disabled = false;
        btn.textContent = "Run Probe";
      }
    });
    $("logs-refresh-btn").addEventListener("click", async () => {
      S.runtime = await api("/api/runtime");
      $("diag-logs").textContent = (S.runtime.logs || []).join("\n") || "(no logs yet)";
    });

    $("theme-btn").addEventListener("click", async () => {
      const order = ["system", "dark", "light"];
      const next = order[(order.indexOf(S.theme) + 1) % order.length];
      applyTheme(next);
      api("/api/config/save", { theme: next }).catch(() => {});
    });
  }

  /* ==================== INIT ==================== */
  async function init() {
    bindEvents();
    try {
      const st = await api("/api/state");
      S.hasConfig = st.has_config;
      S.config = {
        url: st.config.url || "http://localhost:11434",
        model: st.config.model || "",
        context_length: st.config.context_length || "64k",
        output_tokens: st.config.output_tokens || "",
      };
      S.workspace = st.workspace || "";
      S.loadConf = st.load_conf || [];
      S.loadConfDefaults = st.load_conf_defaults || [];
      S.runtime = st.runtime || S.runtime;
      applyTheme(st.theme || "system");
      renderAll();

      if (S.hasConfig && S.config.url) {
        await queryOllama(S.config.url);
      }
      if (S.runtime.phase === "creating_copy" || S.runtime.phase === "starting" || S.runtime.running) {
        startPolling();
      }
    } catch (err) {
      S.ollamaError = `Could not reach launcher backend: ${err.message}`;
      renderStatusAndBanners();
    }
  }

  init();
})();
