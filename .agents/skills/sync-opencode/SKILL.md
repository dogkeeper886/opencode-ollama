---
name: sync-opencode
description: >-
  OpenCode releases add, rename, or remove built-in tools, skills, agents, and
  config schema fields. When OpenCode upgrades, load.conf and lib/opencode.sh
  can drift from the installed binary without an obvious warning until a session
  fails to start or leaks unwanted tools into local context. This skill asks the
  agent to probe the installed OpenCode binary, reconcile load.conf and
  lib/opencode.sh, and verify the result by the steps below.
---

Sync `opencode-ollama` after an OpenCode upgrade:
1. Run `make probe` from the repository root to validate `OPENCODE_CONFIG_CONTENT` and diff OpenCode's live built-in skills and tools against `load.conf`.
2. If `opencode debug config` rejects a schema field, inspect `https://opencode.ai/config.json` (or `opencode debug config` error output) and update only `lib/opencode.sh`.
3. For each new built-in tool or skill reported by `make probe`, ask the user once whether it should default to `on` or `off`, then add it to `load.conf` in its group (`skill.*`, `agent.*`, `tool.*`, `feature.*`).
4. Remove any built-in skill or tool that `make probe` reports as no longer present in OpenCode.
5. Preserve every existing key's value in `load.conf` and keep strict `key=on|off` formatting.
6. Run `make check && make probe` until both exit 0 with zero drift.
7. Update `README.md`'s "Last tested" OpenCode version line if it changed, and remind the user to run `make config` to merge the updated `load.conf` into `~/.config/opencode-ollama/`.
