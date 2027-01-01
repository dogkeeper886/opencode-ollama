#!/usr/bin/env bash
# Probe the installed OpenCode binary in an isolated sandbox (no LLM call):
#   1. Validate generated OPENCODE_CONFIG_CONTENT via `opencode debug config`.
#   2. Diff live built-in skills and tools against load.conf.
#   3. Verify every `tool.*=off` in load.conf actually resolves to false in `build`.
set -euo pipefail

REPO_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd)"
LOAD_CONF="$REPO_DIR/load.conf"

die() {
  printf '%s\n' "$@" >&2
  exit 1
}

# shellcheck source=../lib/opencode.sh
source "$REPO_DIR/lib/opencode.sh"

OPENCODE_BIN=$(opencode_find_bin) \
  || die "opencode not found (checked PATH and ~/.opencode/bin/opencode)"
command -v jq >/dev/null || die "jq not found"

SANDBOX=$(mktemp -d)
trap 'rm -rf "$SANDBOX"' EXIT
mkdir -p "$SANDBOX/cfg" "$SANDBOX/data" "$SANDBOX/state" "$SANDBOX/cache" "$SANDBOX/work"

run_oc() {
  (
    cd "$SANDBOX/work"
    XDG_CONFIG_HOME="$SANDBOX/cfg" \
    XDG_DATA_HOME="$SANDBOX/data" \
    XDG_STATE_HOME="$SANDBOX/state" \
    XDG_CACHE_HOME="$SANDBOX/cache" \
    OPENCODE_DISABLE_MODELS_FETCH=1 \
    OPENCODE_DISABLE_AUTOUPDATE=1 \
    OPENCODE_DISABLE_SHARE=1 \
    OPENCODE_DISABLE_DEFAULT_PLUGINS=1 \
    OPENCODE_DISABLE_LSP_DOWNLOAD=1 \
    OPENCODE_DISABLE_CLAUDE_CODE=1 \
    OPENCODE_DISABLE_EXTERNAL_SKILLS=1 \
    OPENCODE_PURE=1 \
    "$@"
  )
}

version=$(run_oc "$OPENCODE_BIN" --version)
echo "opencode version: $version"

# 1. Parse load.conf and validate generated OPENCODE_CONFIG_CONTENT against OpenCode's schema.
opencode_read_load_conf "$LOAD_CONF"
cfg_json=$(opencode_build_config "http://127.0.0.1:11434" "probe-model-64k" 65536 16384 true true)

env_args=()
for assignment in "${FEATURE_ENV[@]}"; do
  env_args+=("$assignment")
done

if ! run_oc env "${env_args[@]}" OPENCODE_CONFIG_CONTENT="$cfg_json" \
  "$OPENCODE_BIN" debug config >/dev/null; then
  die "FAIL: opencode debug config rejected generated OPENCODE_CONFIG_CONTENT"
fi
echo "schema check: ok"

drift=0

# 2. Diff built-in skills against skill.* in load.conf.
live_skills=$(run_oc "$OPENCODE_BIN" debug skill \
  | jq -r '[.[] | select(.location == "<built-in>") | .name] | sort[]')
conf_skills=$(awk -F'[.=]' '/^skill\./ { print $2 }' "$LOAD_CONF" | sort)

added_skills=$(comm -23 <(printf '%s\n' "$live_skills" | sed '/^$/d') <(printf '%s\n' "$conf_skills" | sed '/^$/d'))
removed_skills=$(comm -13 <(printf '%s\n' "$live_skills" | sed '/^$/d') <(printf '%s\n' "$conf_skills" | sed '/^$/d'))
if [ -n "$added_skills" ] || [ -n "$removed_skills" ]; then
  drift=1
  [ -z "$added_skills" ] || echo "DRIFT: new built-in skills in opencode: $(tr '\n' ' ' <<<"$added_skills")"
  [ -z "$removed_skills" ] || echo "DRIFT: skills in load.conf no longer built-in: $(tr '\n' ' ' <<<"$removed_skills")"
else
  echo "built-in skills: ok"
fi

# 3. Diff built-in tools in `build` agent against tool.* in load.conf.
# `invalid` is OpenCode's internal fallback tool.
live_tools=$(run_oc "$OPENCODE_BIN" debug agent build \
  | jq -r '.tools | keys[] | select(. != "invalid")' | sort)
conf_tools=$(awk -F'[.=]' '/^tool\./ { print $2 }' "$LOAD_CONF" | sort)

added_tools=$(comm -23 <(printf '%s\n' "$live_tools" | sed '/^$/d') <(printf '%s\n' "$conf_tools" | sed '/^$/d'))
removed_tools=$(comm -13 <(printf '%s\n' "$live_tools" | sed '/^$/d') <(printf '%s\n' "$conf_tools" | sed '/^$/d'))
if [ -n "$added_tools" ] || [ -n "$removed_tools" ]; then
  drift=1
  [ -z "$added_tools" ] || echo "DRIFT: new built-in tools in opencode: $(tr '\n' ' ' <<<"$added_tools")"
  [ -z "$removed_tools" ] || echo "DRIFT: tools in load.conf no longer in build agent: $(tr '\n' ' ' <<<"$removed_tools")"
else
  echo "built-in tools: ok"
fi

# 4. Verify every disabled tool in load.conf is false (or hidden) in `build`.
agent_json=$(run_oc env "${env_args[@]}" OPENCODE_CONFIG_CONTENT="$cfg_json" \
  "$OPENCODE_BIN" debug agent build)
for t in "${TOOLS_OFF[@]}"; do
  state=$(jq -r --arg t "$t" 'if (.tools | has($t)) then (.tools[$t] | tostring) else "hidden" end' <<<"$agent_json")
  if [ "$state" != "false" ] && [ "$state" != "hidden" ]; then
    drift=1
    echo "FAIL: tool.$t=off resolved to '$state' in build agent (expected false or hidden)"
  fi
done
[ "$drift" -eq 0 ] && echo "tool permissions: ok"

exit "$drift"
