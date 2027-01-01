#!/usr/bin/env bash
# Ollama HTTP API adapter: server reachability, capability discovery, and
# context-length model copies (<model>-64k) via /api/create.
# Sourced by opencode-ollama.sh; expects die() to be defined.

ollama_up() { curl -sf "$URL/api/version" >/dev/null; }
ollama_show() { curl -s "$URL/api/show" -d "$(jq -nc --arg m "$1" '{model: $m}')"; }
ollama_models() { curl -s "$URL/api/tags" | jq -r '.models[].name'; }
ollama_create() {
  curl -s "$URL/api/create" -d "$(jq -nc --arg m "$1" --arg f "$2" --argjson n "$3" \
    '{model: $m, from: $f, parameters: {num_ctx: $n}, stream: false}')"
}

ollama_reply_error() { jq -r '.error // empty'; }
ollama_reply_capabilities() { jq -r '.capabilities // [] | join(",")'; }
ollama_reply_has_cap() { jq -e --arg cap "$1" '.capabilities // [] | index($cap)' >/dev/null 2>&1; }
ollama_reply_num_ctx() { jq -r '.parameters // ""' | awk '$1 == "num_ctx" { print $2 }'; }
ollama_reply_ok() { jq -e '.status == "success"' >/dev/null; }

ollama_check_model() {
  ollama_up || die "no Ollama server at $URL"
  local base_info error model listing=()
  base_info=$(ollama_show "$MODEL")
  error=$(ollama_reply_error <<<"$base_info")
  [ -z "$error" ] || die "$MODEL is not on $URL ($error). Pull it: ollama pull $MODEL"

  if ! ollama_reply_has_cap tools <<<"$base_info"; then
    for model in $(ollama_models); do
      ollama_show "$model" | ollama_reply_has_cap tools && listing+=("  $model")
    done
    die "$MODEL does not support tools (capabilities: $(ollama_reply_capabilities <<<"$base_info")); OpenCode needs tools" \
      "tools-capable models on $URL:" "${listing[@]}"
  fi

  MODEL_HAS_THINKING=false
  ollama_reply_has_cap thinking <<<"$base_info" && MODEL_HAS_THINKING=true

  MODEL_HAS_VISION=false
  ollama_reply_has_cap vision <<<"$base_info" && MODEL_HAS_VISION=true

  MODEL_BASE_NUM_CTX=$(ollama_reply_num_ctx <<<"$base_info")
}

ollama_ensure_copy() {
  # If the requested model already carries the target num_ctx (e.g. user passed
  # an existing -64k copy), reuse it directly instead of suffixing again.
  if [ "${MODEL_BASE_NUM_CTX:-}" = "$NUM_CTX" ]; then
    COPY_MODEL="$MODEL"
    return 0
  fi

  if [ $((NUM_CTX % 1024)) -eq 0 ]; then
    COPY_MODEL="$MODEL-$((NUM_CTX / 1024))k"
  else
    COPY_MODEL="$MODEL-ctx$NUM_CTX"
  fi

  local copy_num_ctx create_response
  copy_num_ctx=$(ollama_show "$COPY_MODEL" | ollama_reply_num_ctx)
  [ "$copy_num_ctx" = "$NUM_CTX" ] && return 0

  echo "creating $COPY_MODEL from $MODEL with num_ctx $NUM_CTX" >&2
  create_response=$(ollama_create "$COPY_MODEL" "$MODEL" "$NUM_CTX")
  ollama_reply_ok <<<"$create_response" || die "could not create $COPY_MODEL: $create_response"
}
