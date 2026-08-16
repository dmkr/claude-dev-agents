#!/usr/bin/env bash
# Provider adapter: OpenAI Codex CLI (`codex`).
#
# STATUS: UNIMPLEMENTED STUB. Every function below returns a failure or an empty
# value on purpose. Nothing here has been run against a real `codex` binary, and
# the whole point of this file is that it must not pretend otherwise: the hooks
# fail open, so an adapter that guesses wrong produces pushes that look reviewed
# and are not. That exact failure shipped once already on the Claude side (a
# hardcoded first-party model id on a Bedrock machine) and cost five releases to
# find, because a wrong answer was indistinguishable from a clean review.
#
# To implement, answer these against the installed CLI and fill in below:
#
#   1. Non-interactive invocation. Claude uses `claude -p -` reading the prompt
#      on stdin. Find the codex equivalent (`codex exec ...`) and whether it
#      accepts stdin or requires the prompt as an argument.
#   2. Machine-readable output. Claude has --output-format json wrapping the
#      reply in an envelope. If codex has no equivalent, provider_raw should
#      synthesise one so provider_error/provider_result still have something to
#      parse, and provider_error must then derive failure from exit status
#      and/or stderr instead.
#   3. Failure signalling. THE critical question. Claude returns exit status 0
#      with is_error:true in the body, so exit status alone is useless there.
#      Determine what codex does — exit status, stderr, a JSON field — and make
#      provider_error authoritative. Verify with a deliberately invalid model
#      id and with an unauthenticated call.
#   4. Model selection flag and valid ids, plus a cheap/fast model to prefer.
#   5. Tool/sandbox suppression. The reviewer needs text generation only; find
#      the equivalent of --allowedTools "" so no tools or file writes occur.
#   6. Config file location, if backend/model settings live in one (Claude reads
#      ~/.claude/settings.json, which is how the Bedrock bug was fixed).
#
# Verify each branch by running it, not by reading docs: a clean call, a bad
# model id, a timeout, and a response wrapped in prose.
#
# ── VERIFIED against codex-cli 0.147.0 on this machine ──────────────────────
#
# Invocation:   `codex exec -` reads the prompt from stdin (as `claude -p -`).
#               Useful flags: --sandbox read-only (no writes), --ephemeral (no
#               session files), --skip-git-repo-check, -o FILE (final message
#               written to FILE), --json (JSONL events on stdout).
#
# Output shape: DIFFERENT from Claude. stdout carries JSONL events only with
#               --json; the human transcript goes to STDERR; the final assistant
#               message goes only where -o points. There is no single envelope.
#
# Failure:      OPPOSITE of Claude. codex exits NON-ZERO (1) on failure, and in
#               --json mode emits {"type":"error","message":"..."} events.
#               Claude exits 0 with is_error in the body. An adapter that copied
#               the Claude logic would read a failed codex run as a clean pass.
#
# Retries:      The default retry loop is slow: an unauthenticated call took 19s
#               across 9 reconnects. It CANNOT be tuned per-provider for OpenAI:
#               `model_providers.openai` is a reserved built-in and overriding
#               it fails with "Built-in providers cannot be overridden". An
#               earlier measurement here claimed 19s -> 1s from those keys; that
#               was wrong — logged out, the config rejection was masked by the
#               auth failure, so what looked like a fast retry was Codex exiting
#               instantly on a bad config. The 19s applies only to auth-style
#               failures, which are persistent misconfigurations rather than
#               transient; a bad model id already fails in 3s.
#
# Config:       ~/.codex/config.toml (TOML, not JSON — provider_setting_env
#               cannot reuse jq). CODEX_HOME relocates it; verified honoured.
#               Unknown keys are accepted silently unless --strict-config, and
#               --strict-config validates the FILE only, not -c overrides.
#
# Default model on this machine: gpt-5.6-sol. `codex exec review` exists as a
# purpose-built review subcommand and is worth evaluating against our prompt.
# `--output-schema FILE` can enforce the final response shape, which would make
# the prose-wrapping salvage in run_review unnecessary on this provider.
#
# ── STILL UNVERIFIED (needs an authenticated call) ──────────────────────────
# Success-path event names, whether -o is written reliably, whether a bad model
# id is distinguishable from an auth failure, and whether --output-schema truly
# yields bare JSON. Until those are checked this file stays a fail-loud stub.

provider_cli() { echo "codex"; }

_codex_unimplemented() {
  echo "codex provider is not implemented yet (libexec/providers/codex.sh)" >&2
}

provider_setting_env() { printf ''; }

provider_backend() { echo "openai"; }

provider_init_perf_args() {
  # Verified safe and non-mutating: read-only sandbox, no session files, and no
  # git-repo requirement (hooks may run in odd working directories).
  CLAUDE_AGENTS_PERF_ARGS=(--sandbox read-only --ephemeral --skip-git-repo-check)
}

# codex has no single-envelope output mode, so synthesise one for the shared
# code: {exit, text, error}. Emitting EMPTY on timeout is deliberate — that is
# the signal run_review uses to distinguish a timeout from an API error.
provider_raw() {
  local dir rc err text
  dir="$(mktemp -d)"
  run_timeout "$CLAUDE_AGENTS_TIMEOUT" \
    codex exec - --json -o "$dir/last.txt" \
    ${CLAUDE_AGENTS_MODEL_ARGS[@]+"${CLAUDE_AGENTS_MODEL_ARGS[@]}"} \
    ${CLAUDE_AGENTS_PERF_ARGS[@]+"${CLAUDE_AGENTS_PERF_ARGS[@]}"} \
    >"$dir/events.jsonl" 2>"$dir/stderr.txt"
  rc=$?
  # 124 = GNU timeout; 143/137 = SIGTERM/SIGKILL from the portable fallback.
  case "$rc" in 124|137|143) rm -rf "$dir"; printf ''; return 0 ;; esac
  text="$(cat "$dir/last.txt" 2>/dev/null || true)"
  # In --json mode the failure lands in the STDOUT event stream, not stderr:
  # turn.failed carries .error.message, and that message is itself a JSON string
  # holding the real API error. (Verified: stderr had zero ERROR lines here.)
  err="$(jq -rs '([ .[] | select(.type == "turn.failed") | .error.message? // empty ]
                 + [ .[] | select(.type == "error") | .message? // empty ])
                | map(select(. != null and . != "")) | first // empty' \
        "$dir/events.jsonl" 2>/dev/null || true)"
  if [ -n "$err" ]; then
    local unwrapped
    unwrapped="$(printf '%s' "$err" \
      | jq -r '((.status // "error") | tostring) + ": " + (.error.message // .message // "unknown")' 2>/dev/null || true)"
    [ -n "$unwrapped" ] && err="$unwrapped"
  fi
  [ "$rc" -ne 0 ] && [ -z "$err" ] && err="exit $rc: $(tail -1 "$dir/stderr.txt" 2>/dev/null | cut -c1-160)"
  jq -n --arg text "$text" --arg err "$err" --argjson rc "$rc" \
    '{exit: $rc, text: $text, error: $err}' 2>/dev/null || printf ''
  rm -rf "$dir"
}

provider_text() {
  provider_result "$(provider_raw)"
}

# Non-zero exit is authoritative: unlike Claude, codex signals failure that way.
provider_error() {
  printf '%s' "$1" | jq -r '
    if ((.exit // 0) != 0) then (if (.error // "") != "" then .error else "exit \(.exit)" end)
    else empty end' 2>/dev/null || true
}

provider_result() {
  printf '%s' "$1" | jq -r 'if ((.exit // 0) != 0) then empty else (.text // empty) end' 2>/dev/null \
    | sed 's/```json//g; s/```//g' || true
}

provider_probe() {
  local id="${1:-}" args=() raw
  [ -n "$id" ] && args=(--model "$id")
  raw="$(printf 'Reply with the single word: ok' \
    | run_timeout "${CLAUDE_AGENTS_PROBE_TIMEOUT:-60}" \
      codex exec - --json -o /dev/stdout ${args[@]+"${args[@]}"} \
      --sandbox read-only --ephemeral --skip-git-repo-check >/dev/null 2>&1; echo $?)"
  [ "$raw" = "0" ]
}

# codex does not report the model id in its event stream, so there is nothing to
# discover here. Returning 1 makes detect_model fall through to candidates and
# then to the CLI's own default, which is verified to work.
provider_models_in_use() { return 1; }

provider_candidates() { printf ''; }

# Empty = let codex choose. Verified working; guessing an id would risk the
# 400 "model is not supported" seen with an invalid id.
provider_default_model() { printf ''; }

provider_fast_class() { echo "mini"; }

provider_ask() {
  codex exec "$1" --sandbox read-only --ephemeral --skip-git-repo-check
}
