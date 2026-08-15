#!/usr/bin/env bash
# Provider adapter: Anthropic Claude Code (`claude`).
#
# Every provider file implements the same contract, and nothing outside these
# files may know which CLI is in use:
#
#   provider_cli            name of the binary, for messages and `command -v`
#   provider_raw            stdin prompt -> raw envelope on stdout (empty on
#                           timeout/hard failure); applies model + perf flags
#   provider_text           stdin prompt -> plain assistant text (no envelope)
#   provider_error   <raw>  human-readable failure reason, or empty if fine
#   provider_result  <raw>  assistant text extracted from an envelope
#   provider_probe   <id>   true if this backend accepts model id (empty = the
#                           CLI's own default)
#   provider_models_in_use  ids the CLI actually used, best-class first
#   provider_candidates     ids worth trying, cheapest/fastest first
#   provider_backend        free-form backend label for diagnostics
#   provider_setting_env <K> value of K from the CLI's own config files
#   provider_init_perf_args populates CLAUDE_AGENTS_PERF_ARGS
#
# Contract note: provider_error must return empty on success. Claude reports
# API failures with exit status 0 and a well-formed envelope (is_error:true,
# api_error_status:404, subtype:"success"), so exit status is not a usable
# signal here and the envelope must be inspected.

provider_cli() { echo "claude"; }

# Read env.<KEY> from Claude Code's settings files, later file winning. Bedrock
# and Vertex are usually configured *there* rather than exported in the shell,
# so a shell-env-only check silently concludes "first-party" and then probes ids
# that cannot work on this account. Args: <KEY>.
provider_setting_env() {
  local key="$1" f v val=""
  for f in "$HOME/.claude/settings.json" "$HOME/.claude/settings.local.json" \
           ".claude/settings.json" ".claude/settings.local.json"; do
    [ -r "$f" ] || continue
    v="$(jq -r --arg k "$key" '.env[$k] // empty' "$f" 2>/dev/null)" || continue
    [ -n "$v" ] && val="$v"
  done
  printf '%s' "$val"
}

# bedrock | vertex | first_party
provider_backend() {
  if   [ -n "$(claude_env_or_setting CLAUDE_CODE_USE_BEDROCK)" ]; then echo bedrock
  elif [ -n "$(claude_env_or_setting CLAUDE_CODE_USE_VERTEX)"  ]; then echo vertex
  else echo first_party; fi
}

# The hooks inherit interactive settings, including effortLevel. On a
# verdict-only JSON task that extra thinking buys nothing and costs a lot of
# wall clock: measured on a 13.6k-char diff against Haiku, inherited `high`
# took 71s versus 38s at `low`. MCP servers are likewise started for every
# call even though the hooks pass --allowedTools "" and cannot use them.
#
# Both flags are recent, so probe --help once rather than hard-failing on an
# older CLI.
provider_init_perf_args() {
  CLAUDE_AGENTS_PERF_ARGS=()
  command -v claude >/dev/null 2>&1 || return 0
  local help; help="$(claude --help 2>/dev/null || true)"
  case "$help" in
    *--strict-mcp-config*) CLAUDE_AGENTS_PERF_ARGS+=(--strict-mcp-config) ;;
  esac
  if [ -n "${CLAUDE_AGENTS_EFFORT:-}" ]; then
    case "$help" in
      *--effort*) CLAUDE_AGENTS_PERF_ARGS+=(--effort "$CLAUDE_AGENTS_EFFORT") ;;
    esac
  fi
}

# ${a[@]+"${a[@]}"} — expanding an empty array is an unbound-variable error
# under `set -u` on bash 3.2 (what stock macOS ships), so guard the expansion.
provider_raw() {
  run_timeout "$CLAUDE_AGENTS_TIMEOUT" \
    claude -p - ${CLAUDE_AGENTS_MODEL_ARGS[@]+"${CLAUDE_AGENTS_MODEL_ARGS[@]}"} \
    ${CLAUDE_AGENTS_PERF_ARGS[@]+"${CLAUDE_AGENTS_PERF_ARGS[@]}"} \
    --allowedTools "" --output-format json 2>/dev/null || true
}

# Plain-text call for the advisory agents (commit messages, test guardian,
# miner). Same model/timeout/effort discipline as provider_raw — these used to
# invoke the CLI directly and so ran on the user's interactive default model.
provider_text() {
  run_timeout "$CLAUDE_AGENTS_TIMEOUT" \
    claude -p - ${CLAUDE_AGENTS_MODEL_ARGS[@]+"${CLAUDE_AGENTS_MODEL_ARGS[@]}"} \
    ${CLAUDE_AGENTS_PERF_ARGS[@]+"${CLAUDE_AGENTS_PERF_ARGS[@]}"} \
    --allowedTools "" 2>/dev/null || true
}

provider_error() {
  printf '%s' "$1" | jq -r '
    if (.is_error // false) then
      ((.api_error_status // .terminal_reason // "error") | tostring)
        + ": " + ((.result // "unknown") | tostring | .[0:160])
    else empty end' 2>/dev/null || true
}

provider_result() {
  printf '%s' "$1" \
    | jq -r 'if (.is_error // false) then empty else (.result // empty) end' 2>/dev/null \
    | sed 's/```json//g; s/```//g' || true
}

provider_probe() {
  local id="${1:-}" raw args=()
  [ -n "$id" ] && args=(--model "$id")
  raw="$(printf 'Reply with the single word: ok' \
    | run_timeout "${CLAUDE_AGENTS_PROBE_TIMEOUT:-30}" \
      claude -p - ${args[@]+"${args[@]}"} --allowedTools "" --output-format json 2>/dev/null || true)"
  [ -n "$raw" ] && [ -z "$(provider_error "$raw")" ]
}

# Ask the CLI itself which ids it uses on this backend: one call with no model
# flag, then read modelUsage off the response. Backend-agnostic and the ids are
# known-valid because they were just used.
provider_models_in_use() {
  local raw
  raw="$(printf 'Reply with the single word: ok' \
    | run_timeout "${CLAUDE_AGENTS_PROBE_TIMEOUT:-30}" \
      claude -p - --allowedTools "" --output-format json 2>/dev/null || true)"
  [ -n "$raw" ] && [ -z "$(provider_error "$raw")" ] || return 1
  printf '%s' "$raw" | jq -r '(.modelUsage // {} | keys) as $k
    | ($k | map(select(test("haiku"; "i"))))[]?, ($k | map(select(test("haiku"; "i") | not)))[]?' \
    2>/dev/null || return 1
}

# On Bedrock the ids are account-specific, so ask AWS for the real ones rather
# than guessing; the static entries are a fallback for when the aws CLI is
# absent.
provider_candidates() {
  local backend; backend="$(provider_backend)"
  if [ "$backend" = "bedrock" ]; then
    if command -v aws >/dev/null 2>&1; then
      aws bedrock list-inference-profiles --query \
        'inferenceProfileSummaries[].inferenceProfileId' --output text 2>/dev/null \
        | tr '\t' '\n' | grep -i 'anthropic.*haiku' | sort -r
      aws bedrock list-foundation-models --by-provider anthropic --query \
        'modelSummaries[].modelId' --output text 2>/dev/null \
        | tr '\t' '\n' | grep -i haiku | sort -r
    fi
    echo "global.anthropic.claude-haiku-4-5-20251001-v1:0"
    echo "us.anthropic.claude-haiku-4-5-20251001-v1:0"
  elif [ "$backend" = "vertex" ]; then
    echo "claude-haiku-4-5@20251001"
    echo "claude-haiku-4-5"
  else
    echo "claude-haiku-4-5"
    echo "haiku"
  fi
}

# Default model id when nothing else resolves, or empty to let the CLI choose.
# Only the first-party backend has an id we can safely assume.
provider_default_model() {
  [ "$(provider_backend)" = "first_party" ] && echo "claude-haiku-4-5" || echo ""
}

# Substring marking a fast/cheap model, used to keep auto-detection from
# selecting an expensive one.
provider_fast_class() { echo "haiku"; }

# Interactive Q&A over the repo. Unlike provider_text this deliberately grants
# read-only tools so the model can actually inspect files, and it is not
# wrapped in run_timeout: it is user-invoked and may legitimately take a while.
# Args: <question>.
provider_ask() {
  claude -p "$1" --allowedTools "Read,Grep,Glob"
}
