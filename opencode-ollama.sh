#!/usr/bin/env bash
# Launch OpenCode against an Ollama server, on a chosen model and context length.
#
#   opencode-ollama [--context-length N] [--output-tokens N] [model] [opencode args...]
#   opencode-ollama run "explain this repo"
#   opencode-ollama --context-length 32k gemma4:26b
#   opencode-ollama --print-config
#
# Settings, highest first: the command line; OPENCODE_OLLAMA_URL,
# OPENCODE_OLLAMA_MODEL, OPENCODE_OLLAMA_CONTEXT_LENGTH (and optional
# OPENCODE_OLLAMA_OUTPUT_TOKENS); the config file. Required settings have no
# built-in defaults: a missing setting stops the launch and names itself.
#
# The OpenAI-compatible /v1 API that OpenCode speaks has no num_ctx field, so
# context length rides on a model copy (<model>-64k) created once via /api/create
# and reused afterward. Session config is passed via OPENCODE_CONFIG_CONTENT and
# OPENCODE_* env vars without modifying opencode.json on disk.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
# shellcheck source=lib/ollama.sh
source "$SCRIPT_DIR/lib/ollama.sh"
# shellcheck source=lib/opencode.sh
source "$SCRIPT_DIR/lib/opencode.sh"

CONF_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/opencode-ollama"
CONFIG="$CONF_DIR/config"
LOAD_CONF="$CONF_DIR/load.conf"

REQUIRED_KEYS=(url model context_length)
ALL_KEYS=(url model context_length output_tokens)
declare -A SETTING_ENV=(
  [url]=OPENCODE_OLLAMA_URL
  [model]=OPENCODE_OLLAMA_MODEL
  [context_length]=OPENCODE_OLLAMA_CONTEXT_LENGTH
  [output_tokens]=OPENCODE_OLLAMA_OUTPUT_TOKENS
)
declare -A SETTING_ALSO=(
  [url]=""
  [model]=", or the first argument"
  [context_length]=", or --context-length"
  [output_tokens]=", or --output-tokens"
)
declare -A SETTING=()
PRINT_CONFIG=false
OPENCODE_ARGS=()

die() {
  printf '%s\n' "$@" >&2
  exit 1
}

usage() {
  cat <<'EOF'
Usage: opencode-ollama [options] [model] [opencode args...]
       opencode-ollama gui [--host 127.0.0.1] [--port 4097] [--no-open]

Options:
  --context-length N   Context window in tokens (e.g. 64k, 65536)
  --output-tokens N    Max output tokens (default: min(16384, context_length / 4))
  --print-config       Print resolved env vars and OPENCODE_CONFIG_CONTENT, then exit
  -h, --help           Show this help

Environment variables:
  OPENCODE_OLLAMA_URL, OPENCODE_OLLAMA_MODEL,
  OPENCODE_OLLAMA_CONTEXT_LENGTH, OPENCODE_OLLAMA_OUTPUT_TOKENS

Config files:
  ~/.config/opencode-ollama/config     (url, model, context_length)
  ~/.config/opencode-ollama/load.conf  (skill.*, agent.*, tool.*, feature.*)
EOF
}

# Read config strictly as key=value; never source it.
# Launch local Web GUI front door without requiring an existing config file
# (supports first-time setup from scratch).
if [ "${1:-}" = gui ]; then
  shift
  command -v python3 >/dev/null || die "python3 not found (needed for opencode-ollama gui)"
  exec python3 "$SCRIPT_DIR/web/server.py" "$@"
fi

read_config() {
  [ -f "$CONFIG" ] || return 0
  local n=0 line key value
  while IFS= read -r line || [ -n "$line" ]; do
    n=$((n + 1))
    [[ "$line" =~ ^[[:space:]]*$ || "$line" == \#* ]] && continue
    [[ "$line" =~ ^([a-z_]+)=(.+)$ ]] || die "$CONFIG:$n: expected key=value, with no space around '='"
    key="${BASH_REMATCH[1]}" value="${BASH_REMATCH[2]}"
    [ -n "${SETTING_ENV[$key]+known}" ] \
      || die "$CONFIG:$n: unknown key '$key' (allowed: $(printf '%s, ' "${ALL_KEYS[@]}" | sed 's/, $//'))"
    [[ "$value" =~ ^[[:space:]]|[[:space:]]$|[[:space:]]# ]] \
      && die "$CONFIG:$n: $key's value has spaces around it or a comment after it"
    SETTING[$key]="$value"
  done <"$CONFIG"
}

read_environment() {
  local key var
  for key in "${ALL_KEYS[@]}"; do
    var="${SETTING_ENV[$key]}"
    [ -z "${!var:-}" ] || SETTING[$key]="${!var}"
  done
}

# Known OpenCode subcommands so `opencode-ollama run "..."` doesn't mistake `run` for a model name.
is_opencode_subcommand() {
  case "$1" in
    run|serve|web|attach|acp|agent|auth|db|debug|export|import|mcp|models|plugin|session|stats|uninstall|upgrade)
      return 0
      ;;
    *) return 1 ;;
  esac
}

read_arguments() {
  while [ $# -gt 0 ]; do
    case "$1" in
      -h|--help)
        usage
        exit 0
        ;;
      --context-length)
        [ $# -ge 2 ] || die "--context-length needs a value"
        SETTING[context_length]="$2"
        shift 2
        ;;
      --context-length=*) SETTING[context_length]="${1#*=}"; shift ;;
      --output-tokens)
        [ $# -ge 2 ] || die "--output-tokens needs a value"
        SETTING[output_tokens]="$2"
        shift 2
        ;;
      --output-tokens=*) SETTING[output_tokens]="${1#*=}"; shift ;;
      --print-config)
        PRINT_CONFIG=true
        shift
        ;;
      --)
        shift
        break
        ;;
      *) break ;;
    esac
  done
  if [ $# -gt 0 ] && [[ "$1" != -* ]] && ! is_opencode_subcommand "$1"; then
    SETTING[model]="$1"
    shift
  fi
  OPENCODE_ARGS=("$@")
}

require_settings() {
  local key missing=()
  for key in "${REQUIRED_KEYS[@]}"; do
    [ -n "${SETTING[$key]:-}" ] \
      || missing+=("$(printf '  %-15s or %s%s' "$key" "${SETTING_ENV[$key]}" "${SETTING_ALSO[$key]}")")
  done
  [ ${#missing[@]} -eq 0 ] && return 0
  if [ -f "$CONFIG" ]; then
    die "opencode-ollama: $CONFIG lacks these settings:" "${missing[@]}" "Add them to that file."
  fi
  die "opencode-ollama: no config file at $CONFIG, so these settings are missing:" "${missing[@]}" \
    "Create the file with 'make config' in the opencode-ollama repo, or copy config.example.conf there."
}

parse_token_count() {
  local raw="$1" label="$2" count=""
  if [[ "$raw" =~ ^([0-9]+)[kK]$ ]]; then
    count=$((BASH_REMATCH[1] * 1024))
  elif [[ "$raw" =~ ^[0-9]+$ ]]; then
    count=$raw
  fi
  [ -n "$count" ] && [ "$count" -gt 0 ] || die "$label '$raw' is not a token count like 65536 or 64k"
  printf '%s\n' "$count"
}

resolve_token_limits() {
  NUM_CTX=$(parse_token_count "${SETTING[context_length]}" "context length")
  if [ -n "${SETTING[output_tokens]:-}" ]; then
    OUTPUT_TOKENS=$(parse_token_count "${SETTING[output_tokens]}" "output tokens")
  else
    OUTPUT_TOKENS=$((NUM_CTX / 4))
    [ "$OUTPUT_TOKENS" -gt 16384 ] && OUTPUT_TOKENS=16384
    [ "$OUTPUT_TOKENS" -lt 1 ] && OUTPUT_TOKENS=1
  fi
}

require_tools() {
  OPENCODE_BIN=$(opencode_find_bin) \
    || die "opencode not found (checked PATH and ~/.opencode/bin/opencode). Install: curl -fsSL https://opencode.ai/install | bash"
  local tool
  for tool in curl jq; do
    command -v "$tool" >/dev/null || die "$tool not found"
  done
}

# Launch local Web GUI front door without requiring an existing config file
# (supports first-time setup from scratch).
if [ "${1:-}" = gui ]; then
  shift
  command -v python3 >/dev/null || die "python3 not found (needed for opencode-ollama gui)"
  exec python3 "$SCRIPT_DIR/web/server.py" "$@"
fi

read_config
read_environment
read_arguments "$@"
require_settings
URL="${SETTING[url]%/}"
MODEL="${SETTING[model]}"
resolve_token_limits
require_tools
opencode_read_load_conf "$LOAD_CONF"
ollama_check_model
ollama_ensure_copy
opencode_launch
