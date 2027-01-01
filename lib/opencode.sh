#!/usr/bin/env bash
# OpenCode harness adapter: binary discovery, load.conf feature mapping,
# OPENCODE_CONFIG_CONTENT JSON generation, and exec.
# Sourced by opencode-ollama.sh and scripts/probe-opencode.sh.

# Maps each feature.<name>=off to its OPENCODE_* env var (empty when handled via JSON only).
declare -A OPENCODE_FEATURE_OFF_ENV=(
  [auto-compact]="OPENCODE_DISABLE_AUTOCOMPACT=1"
  [auto-update]="OPENCODE_DISABLE_AUTOUPDATE=1"
  [claude-code-prompt]="OPENCODE_DISABLE_CLAUDE_CODE_PROMPT=1"
  [claude-code-skills]="OPENCODE_DISABLE_CLAUDE_CODE_SKILLS=1"
  [default-plugins]="OPENCODE_DISABLE_DEFAULT_PLUGINS=1"
  [external-plugins]="OPENCODE_PURE=1"
  [external-skills]="OPENCODE_DISABLE_EXTERNAL_SKILLS=1"
  [formatter]=""
  [lsp]=""
  [lsp-download]="OPENCODE_DISABLE_LSP_DOWNLOAD=1"
  [models-fetch]="OPENCODE_DISABLE_MODELS_FETCH=1"
  [project-config]="OPENCODE_DISABLE_PROJECT_CONFIG=1"
  [share]="OPENCODE_DISABLE_SHARE=1"
)

opencode_find_bin() {
  if command -v opencode >/dev/null 2>&1; then
    command -v opencode
    return 0
  fi
  if [ -x "$HOME/.opencode/bin/opencode" ]; then
    printf '%s\n' "$HOME/.opencode/bin/opencode"
    return 0
  fi
  return 1
}

# Build a JSON object mapping each key to one JSON value.
opencode_json_map() {
  local value="$1"
  shift
  printf '%s\n' "$@" | jq -Rn --argjson v "$value" '[inputs | select(length > 0) | {(.): $v}] | add // {}'
}

# Parse load.conf into:
#   SKILLS_OFF, AGENTS_OFF, TOOLS_OFF, FEATURE_ENV, FEATURE_STATE (assoc array)
opencode_read_load_conf() {
  local load_conf="$1"
  [ -f "$load_conf" ] || die "opencode-ollama: no load.conf at $load_conf." \
    "Create it with 'make config' in the opencode-ollama repo, or copy load.conf there."

  SKILLS_OFF=()
  AGENTS_OFF=()
  TOOLS_OFF=()
  FEATURE_ENV=()
  declare -gA FEATURE_STATE=()

  local n=0 line group name value assignment
  while IFS= read -r line || [ -n "$line" ]; do
    n=$((n + 1))
    [[ "$line" =~ ^[[:space:]]*(#.*)?$ ]] && continue
    [[ "$line" =~ ^(skill|agent|tool|feature)\.([^=[:space:]]+)=(on|off)$ ]] \
      || die "$load_conf:$n: expected skill.<name>, agent.<name>, tool.<name> or feature.<name>, set to on or off"
    group="${BASH_REMATCH[1]}" name="${BASH_REMATCH[2]}" value="${BASH_REMATCH[3]}"
    case "$group" in
      skill) [ "$value" = on ] || SKILLS_OFF+=("$name") ;;
      agent) [ "$value" = on ] || AGENTS_OFF+=("$name") ;;
      tool) [ "$value" = on ] || TOOLS_OFF+=("$name") ;;
      feature)
        [ -n "${OPENCODE_FEATURE_OFF_ENV[$name]+known}" ] \
          || die "$load_conf:$n: unknown feature '$name' (known: ${!OPENCODE_FEATURE_OFF_ENV[*]})"
        FEATURE_STATE[$name]="$value"
        if [ "$value" = off ] && [ -n "${OPENCODE_FEATURE_OFF_ENV[$name]}" ]; then
          for assignment in ${OPENCODE_FEATURE_OFF_ENV[$name]}; do
            FEATURE_ENV+=("$assignment")
          done
        fi
        ;;
    esac
  done <"$load_conf"
}

opencode_build_config() {
  local url="$1" copy_model="$2" num_ctx="$3" output_tokens="$4"
  local has_thinking="$5" has_vision="$6"

  local agent_json tool_perms skill_perms perm_json model_json
  local autoupdate_json=null share_json=null lsp_json=null formatter_json=null compaction_json=null

  [ "${FEATURE_STATE[auto-update]:-on}" = off ] && autoupdate_json=false
  [ "${FEATURE_STATE[share]:-on}" = off ] && share_json='"disabled"'
  [ "${FEATURE_STATE[lsp]:-on}" = off ] && lsp_json=false
  [ "${FEATURE_STATE[formatter]:-on}" = off ] && formatter_json=false
  [ "${FEATURE_STATE[auto-compact]:-on}" = off ] && compaction_json='{"auto":false}'

  agent_json=$(opencode_json_map '{"disable":true}' "${AGENTS_OFF[@]}")
  tool_perms=$(opencode_json_map '"deny"' "${TOOLS_OFF[@]}")

  # If the whole skill tool is denied, keep "skill": "deny"; otherwise deny only
  # listed skills while keeping "*" allowed so project skills still work.
  local skill_tool_denied=false t
  for t in "${TOOLS_OFF[@]}"; do
    [ "$t" = skill ] && skill_tool_denied=true
  done

  if [ "$skill_tool_denied" = false ] && [ ${#SKILLS_OFF[@]} -gt 0 ]; then
    skill_perms=$(opencode_json_map '"deny"' "${SKILLS_OFF[@]}" | jq -c '{"*":"allow"} + .')
    perm_json=$(jq -nc --argjson tp "$tool_perms" --argjson sp "$skill_perms" '$tp + {skill: $sp}')
  else
    perm_json="$tool_perms"
  fi

  model_json=$(jq -nc \
    --arg name "$copy_model" \
    --argjson ctx "$num_ctx" \
    --argjson out "$output_tokens" \
    --argjson thinking "$has_thinking" \
    --argjson vision "$has_vision" \
    '{
      name: $name,
      tool_call: true,
      limit: { context: $ctx, output: $out }
    }
    + (if $thinking then { reasoning: true } else {} end)
    + (if $vision then {
        attachment: true,
        modalities: { input: ["text", "image"], output: ["text"] }
      } else {} end)')

  jq -nc \
    --arg base_url "$url/v1" \
    --arg model_id "$copy_model" \
    --argjson model_obj "$model_json" \
    --argjson agents "$agent_json" \
    --argjson perms "$perm_json" \
    --argjson autoupdate "$autoupdate_json" \
    --argjson share "$share_json" \
    --argjson lsp "$lsp_json" \
    --argjson formatter "$formatter_json" \
    --argjson compaction "$compaction_json" \
    '({
      "$schema": "https://opencode.ai/config.json",
      model: ("ollama/" + $model_id),
      small_model: ("ollama/" + $model_id),
      enabled_providers: ["ollama"],
      autoupdate: $autoupdate,
      share: $share,
      lsp: $lsp,
      formatter: $formatter,
      compaction: $compaction,
      agent: (if ($agents | length) > 0 then $agents else null end),
      permission: (if ($perms | length) > 0 then $perms else null end),
      provider: {
        ollama: {
          npm: "@ai-sdk/openai-compatible",
          name: "Ollama (local)",
          options: { baseURL: $base_url },
          models: { ($model_id): $model_obj }
        }
      }
    }) | with_entries(select(.value != null))'
}

opencode_launch() {
  local config_json assignment
  config_json=$(opencode_build_config \
    "$URL" "$COPY_MODEL" "$NUM_CTX" "$OUTPUT_TOKENS" \
    "$MODEL_HAS_THINKING" "$MODEL_HAS_VISION")

  if [ "${PRINT_CONFIG:-false}" = true ]; then
    for assignment in "${FEATURE_ENV[@]}"; do
      printf 'export %s\n' "$assignment"
    done
    jq . <<<"$config_json"
    return 0
  fi

  echo "opencode -> $URL ($COPY_MODEL, $NUM_CTX tokens)" >&2
  for assignment in "${FEATURE_ENV[@]}"; do
    export "${assignment?}"
  done
  export OPENCODE_CONFIG_CONTENT="$config_json"
  exec "$OPENCODE_BIN" "${OPENCODE_ARGS[@]}"
}
