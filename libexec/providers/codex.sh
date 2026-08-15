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
# Retries:      The default retry loop is slow and eats the fail-open budget: an
#               unauthenticated call took 19s across 9 reconnect attempts. These
#               are PER-PROVIDER keys (top-level ones are silently ignored):
#                 -c model_providers.<p>.request_max_retries=N
#                 -c model_providers.<p>.stream_max_retries=N
#               Measured time-to-failure: default 19s (9 reconnects), N=1 -> 1s
#               (0 reconnects), N=0 -> 0s. Default here is 1: fast, but still
#               tolerant of a single blip.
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

provider_backend() { echo "unimplemented"; }

# Measured: default retries cost 19s per failure, N=1 costs 1s. Keys are
# per-provider; CLAUDE_AGENTS_CODEX_PROVIDER selects which provider block.
provider_init_perf_args() {
  local p="${CLAUDE_AGENTS_CODEX_PROVIDER:-openai}" n="${CLAUDE_AGENTS_CODEX_RETRIES:-1}"
  CLAUDE_AGENTS_PERF_ARGS=(
    --sandbox read-only --ephemeral --skip-git-repo-check
    -c "model_providers.$p.request_max_retries=$n"
    -c "model_providers.$p.stream_max_retries=$n"
  )
}

# Must emit an envelope provider_error/provider_result can read, or empty.
provider_raw() { _codex_unimplemented; printf ''; }

# Must emit plain assistant text, or empty.
provider_text() { _codex_unimplemented; printf ''; }

# Must return a non-empty reason whenever the call failed. Returning empty for
# a failed call is the dangerous direction: it reports a broken reviewer as a
# clean pass.
provider_error() { echo "codex provider not implemented"; }

provider_result() { printf ''; }

provider_probe() { return 1; }

provider_models_in_use() { return 1; }

provider_candidates() { printf ''; }

provider_default_model() { printf ''; }

provider_fast_class() { echo "mini"; }

# Must grant read-only repo inspection (the codex equivalent of
# --allowedTools "Read,Grep,Glob") and stream the answer to stdout.
provider_ask() { _codex_unimplemented; return 1; }
