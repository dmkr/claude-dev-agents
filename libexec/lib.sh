#!/usr/bin/env bash
# Shared helpers for the local agent hooks. Sourced by the others.
set -euo pipefail

agent_root()   { git rev-parse --show-toplevel; }
agent_brain()  { echo "$(agent_root)/.claude/review"; }

# Concatenate whichever brain files exist, each under a labelled heading.
load_brain() {
  local d; d="$(agent_brain)"
  local out=""
  [ -f "$d/STYLE_GUIDE.md" ] && out+=$'\n## Team style guide\n'"$(cat "$d/STYLE_GUIDE.md")"
  [ -f "$d/LESSONS.md" ]     && out+=$'\n## Lessons from past PRs (do not repeat)\n'"$(cat "$d/LESSONS.md")"
  [ -f "$d/BOUNDARIES.md" ]  && out+=$'\n## Intended architecture / module boundaries\n'"$(cat "$d/BOUNDARIES.md")"
  printf '%s' "$out"
}

# Paths excluded from review: generated, vendored, lock, and minified files.
# One source of truth so agent_diff and its variants stay in sync.
AGENT_DIFF_EXCLUDES=(
  ':(exclude)*.lock' ':(exclude)*-lock.json' ':(exclude)*.lock.json'
  ':(exclude)go.sum' ':(exclude)*.min.js' ':(exclude)*.min.css'
  ':(exclude)*.map' ':(exclude)vendor/**' ':(exclude)node_modules/**'
  ':(exclude)dist/**' ':(exclude)build/**' ':(exclude)*.snap'
)

# Emit the review diff for a range: reviewable files only, capped in size so a
# huge push can't stall the gate. Truncation is noted on stderr (stdout stays
# the diff). Args: <range>.
agent_diff() {
  local range="$1" cap="${CLAUDE_AGENTS_DIFF_CAP:-120000}" diff
  diff="$(git diff "$range" -- . "${AGENT_DIFF_EXCLUDES[@]}")"
  if [ "${#diff}" -gt "$cap" ]; then
    printf '  \033[33m!\033[0m diff truncated to %s chars for review speed\n' "$cap" >&2
    diff="${diff:0:$cap}"$'\n\n[diff truncated at '"$cap"' chars]'
  fi
  printf '%s' "$diff"
}

# Reviewable diff ignoring all whitespace. Empty output => the change is
# whitespace-only and safe to skip. Args: <range>.
agent_diff_ws() {
  git diff -w "$1" -- . "${AGENT_DIFF_EXCLUDES[@]}"
}

# True when every changed reviewable file is documentation/text. Args: <range>.
agent_only_docs() {
  local files f
  files="$(git diff --name-only "$1" -- . "${AGENT_DIFF_EXCLUDES[@]}")"
  [ -n "$files" ] || return 1
  while IFS= read -r f; do
    case "$f" in
      *.md|*.markdown|*.rst|*.txt|*.adoc) ;;
      LICENSE|LICENSE.*|NOTICE|AUTHORS|CHANGELOG|CHANGELOG.*) ;;
      docs/*|*/docs/*) ;;
      *) return 1 ;;
    esac
  done <<< "$files"
  return 0
}

# Blocking hooks default to Haiku (the fastest model) for latency; override with
# CLAUDE_AGENTS_MODEL for a stronger review. CLAUDE_AGENTS_TIMEOUT caps the call
# so a slow/hung model (e.g. an always-thinking one on a big diff) can't stall
# a push — on timeout the hook fails open, same as any other model error.
#
# `claude-haiku-4-5` is a first-party id. On Bedrock/Vertex the id is provider-
# and account-specific (e.g. global.anthropic.claude-haiku-4-5-20251001-v1:0),
# so the first-party default would fail — and because these hooks fail open, it
# would look exactly like a clean review rather than an error. So: prefer an
# explicit override, then whatever small/fast model Claude Code is configured
# with, and on a provider backend with neither, pass no --model at all and let
# Claude Code pick a valid id itself. Guessing a provider id is not an option.
#
# `claude-agents setup` probes for a working id and writes it to the config file
# below, which is why the file is read before any of the fallbacks apply. The
# file also survives the environment git hooks *don't* inherit — a GUI client
# never sources ~/.zshrc, so an exported var alone silently reverts to default.
# ------------------------------------------------------- config, then provider
# Order matters. The config file has to be read BEFORE the adapter is sourced:
#选 the provider first and the file could set CLAUDE_AGENTS_PROVIDER=codex
# afterwards, leaving the variable saying "codex" while the claude adapter was
# already loaded — every label, doctor line and ledger entry would then name a
# CLI that never ran.
CLAUDE_AGENTS_CONFIG="${CLAUDE_AGENTS_CONFIG:-${XDG_CONFIG_HOME:-$HOME/.config}/claude-agents/config}"

# Environment beats the file, for both keys. Set-but-empty and unset are
# different answers for the model: an empty value is setup recording "this
# backend only works with the CLI's own default, so pass no --model", and
# treating it as unset would reintroduce the 404 setup probed its way around.
_ca_env_model_defined="${CLAUDE_AGENTS_MODEL+yes}"
_ca_env_model="${CLAUDE_AGENTS_MODEL:-}"
_ca_env_provider="${CLAUDE_AGENTS_PROVIDER:-}"
if [ -r "$CLAUDE_AGENTS_CONFIG" ]; then
  # shellcheck disable=SC1090
  . "$CLAUDE_AGENTS_CONFIG"
fi
[ -n "$_ca_env_model_defined" ] && CLAUDE_AGENTS_MODEL="$_ca_env_model"
[ -n "$_ca_env_provider" ] && CLAUDE_AGENTS_PROVIDER="$_ca_env_provider"

# Which CLI backs the agents: env > config file > whichever binary is installed.
# claude wins a tie so existing installs keep behaving exactly as before.
CLAUDE_AGENTS_PROVIDER="${CLAUDE_AGENTS_PROVIDER:-}"
if [ -z "$CLAUDE_AGENTS_PROVIDER" ]; then
  if command -v claude >/dev/null 2>&1; then CLAUDE_AGENTS_PROVIDER=claude
  elif command -v codex >/dev/null 2>&1; then CLAUDE_AGENTS_PROVIDER=codex
  else CLAUDE_AGENTS_PROVIDER=claude; fi
fi
_ca_lib_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [ -r "$_ca_lib_dir/providers/$CLAUDE_AGENTS_PROVIDER.sh" ]; then
  # shellcheck disable=SC1090
  . "$_ca_lib_dir/providers/$CLAUDE_AGENTS_PROVIDER.sh"
else
  echo "unknown provider: $CLAUDE_AGENTS_PROVIDER (no providers/$CLAUDE_AGENTS_PROVIDER.sh)" >&2
  return 1 2>/dev/null || exit 1
fi
unset _ca_lib_dir

# Shell env first, then the CLI's own settings files. "0"/"false" count as off.
claude_env_or_setting() {
  local key="$1" v
  eval "v=\"\${$key:-}\""
  [ -z "$v" ] && v="$(provider_setting_env "$key")"
  case "$v" in 0|false|False|FALSE) v="" ;; esac
  printf '%s' "$v"
}

if [ -z "${CLAUDE_AGENTS_MODEL+yes}" ]; then
  CLAUDE_AGENTS_MODEL="$(claude_env_or_setting ANTHROPIC_DEFAULT_HAIKU_MODEL)"
  [ -z "$CLAUDE_AGENTS_MODEL" ] \
    && CLAUDE_AGENTS_MODEL="$(claude_env_or_setting ANTHROPIC_SMALL_FAST_MODEL)"
  # The adapter decides whether this backend has an id we can safely assume.
  [ -z "$CLAUDE_AGENTS_MODEL" ] && CLAUDE_AGENTS_MODEL="$(provider_default_model)"
fi
unset _ca_env_model_defined _ca_env_model _ca_env_provider

# An empty model means "let the CLI decide" — omit the flag entirely rather than
# passing --model "". Built as an array so the empty case adds no argument.
CLAUDE_AGENTS_MODEL_ARGS=()
CLAUDE_AGENTS_MODEL_LABEL="$(provider_cli)'s default model"
if [ -n "$CLAUDE_AGENTS_MODEL" ]; then
  CLAUDE_AGENTS_MODEL_ARGS=(--model "$CLAUDE_AGENTS_MODEL")
  CLAUDE_AGENTS_MODEL_LABEL="$CLAUDE_AGENTS_MODEL"
fi

CLAUDE_AGENTS_TIMEOUT="${CLAUDE_AGENTS_TIMEOUT:-180}"

# The hooks inherit interactive settings, including effortLevel. On a
# verdict-only JSON task that extra thinking buys nothing and costs a lot of
# wall clock: measured on a 13.6k-char diff against Haiku, inherited `high`
# took 71s versus 38s at `low` — enough on its own to blow the 90s cap.
# MCP servers are likewise started for every `claude -p` call even though the
# hooks pass --allowedTools "" and cannot use them.
#
# Both flags are recent, so probe --help once rather than hard-failing on an
# older CLI. Set CLAUDE_AGENTS_EFFORT= (empty) to inherit your settings instead.
CLAUDE_AGENTS_EFFORT="${CLAUDE_AGENTS_EFFORT-low}"
CLAUDE_AGENTS_PERF_ARGS=()
provider_init_perf_args

# Run "$@" with a wall-clock limit (seconds), returning its stdout. Prefers
# coreutils timeout/gtimeout; falls back to a portable background-and-kill so it
# works on a stock macOS. The child writes to a temp file, never the caller's
# capture pipe — so if the kill orphans a grandchild, the caller is not blocked.
# The explicit `<&0` is load-bearing: a non-interactive shell assigns /dev/null
# to an async command's stdin unless stdin is redirected explicitly, which would
# silently feed the model an empty prompt (callers pipe the prompt in on stdin).
run_timeout() {
  local secs="$1"; shift
  if command -v timeout  >/dev/null 2>&1; then timeout  "$secs" "$@"; return $?; fi
  if command -v gtimeout >/dev/null 2>&1; then gtimeout "$secs" "$@"; return $?; fi
  local tmp; tmp="$(mktemp)"
  "$@" <&0 >"$tmp" 2>/dev/null &
  local pid=$!
  ( sleep "$secs"; kill -TERM "$pid" 2>/dev/null; sleep 2; kill -KILL "$pid" 2>/dev/null ) >/dev/null 2>&1 &
  local timer=$!
  local rc=0
  wait "$pid" 2>/dev/null || rc=$?
  kill -TERM "$timer" 2>/dev/null; wait "$timer" 2>/dev/null || true
  cat "$tmp"; rm -f "$tmp"
  return "$rc"
}

# Run claude headless, no tools, return the raw envelope JSON (empty on timeout
# or hard failure). Callers want claude_json; this exists so the doctor can read
# the error fields too. Prompt via stdin.
claude_raw() { provider_raw; }

# Human-readable reason the last call failed, or empty if it didn't. A model id
# this backend doesn't recognise surfaces here as a 404.
claude_error() { provider_error "$1"; }

# Extract the assistant text from a raw envelope, stripping code fences.
# Args: <raw envelope>. Returns empty if the call errored.
claude_result() { provider_result "$1"; }

# Run claude headless, no tools, return raw text result (fail-open: any error,
# non-JSON, or timeout yields empty output, never a non-zero exit). Prompt via stdin.
claude_json() {
  local out
  out="$(claude_raw)"
  # An API failure still exits 0 with well-formed JSON — is_error:true,
  # api_error_status:404, subtype:"success" — and puts the error prose in
  # .result. Extracting .result unconditionally would hand that sentence back as
  # if the model had said it, so gate on is_error and emit nothing instead.
  #
  # `|| true` is load-bearing: on a timeout or error, `out` is empty/partial and
  # jq exits non-zero; without this the hooks (under `set -e`) would abort and
  # fail CLOSED. Fail open — emit whatever parsed (often nothing) and return 0.
  printf '%s' "$out" \
    | jq -r 'if (.is_error // false) then empty else (.result // empty) end' 2>/dev/null \
    | sed 's/```json//g; s/```//g' || true
}

# True if $1 is valid JSON. The emptiness guard is load-bearing: `jq empty` on
# empty input succeeds (there are simply no values to reject), so without it an
# empty reviewer result parses as valid, yields no findings and no verdict, and
# is reported as a clean pass.
is_json() {
  case "$1" in *[![:space:]]*) ;; *) return 1 ;; esac
  echo "$1" | jq empty 2>/dev/null
}

# Print the JSON object embedded in $1, or return 1. Models are asked for bare
# JSON but often wrap it in a sentence ("Here's my review: {...} Hope that
# helps!"), which is a formatting quirk, not a failed review — salvage it rather
# than discarding a perfectly good verdict. Spans the first '{' to the last '}'
# (greedy), so nested objects survive.
extract_json() {
  local s="$1" cand
  is_json "$s" && { printf '%s' "$s"; return 0; }
  cand="$(printf '%s' "$s" | awk '{a = a $0 ORS}
    END { i = index(a, "{"); if (i == 0) exit 1
          b = substr(a, i); if (match(b, /.*\}/)) printf "%s", substr(b, 1, RLENGTH) }')" || return 1
  [ -n "$cand" ] && is_json "$cand" && { printf '%s' "$cand"; return 0; }
  return 1
}

# --------------------------------------------------------------- model probing
# True if this backend accepts model id "$1" (empty = whatever Claude Code would
# pick on its own). One tiny call; a rejected id 404s with duration_api_ms 0, so
# walking a candidate list is cheap. Short timeout — we're testing reachability,
# not waiting out a real generation.
probe_model() { provider_probe "${1:-}"; }

# Ask Claude Code itself which model ids it uses on this backend: one call with
# no --model, then read the modelUsage keys off the response. This is the only
# discovery path that works uniformly across first-party, Bedrock, and Vertex —
# no id formats to guess, no cloud CLI required, and the ids are known-valid
# because they were just used. Prints one id per line, fastest-class first.
models_in_use() { provider_models_in_use; }

# Model ids to try, best (cheapest/fastest) first. On Bedrock the ids are
# account-specific, so ask AWS for the real ones rather than guessing; the
# static entries are only a fallback for when the aws CLI isn't around.
model_candidates() { provider_candidates; }

# Print the first candidate this backend accepts and return 0. Prints nothing
# and still returns 0 when only Claude Code's own default works — that is a
# valid configuration (the hooks just omit --model). Returns 1 if nothing works,
# which means the CLI itself is broken or unauthenticated, not a model problem.
detect_model() {
  local c
  # 1. Ask Claude Code which ids it actually uses here. Backend-agnostic and
  #    already proven valid, so this is tried before any guessing.
  #
  #    Haiku-class only, deliberately. modelUsage reports what *that call*
  #    happened to use, so the list is non-deterministic: haiku shows up only
  #    when a background task ran, and otherwise it is just the main model.
  #    Accepting whatever came back would quietly pin every hook to Opus — the
  #    exact opposite of wanting a cheap, fast reviewer.
  while IFS= read -r c; do
    [ -n "$c" ] || continue
    case "$(printf %s "$c" | tr "[:upper:]" "[:lower:]")" in
      *"$(provider_fast_class)"*) ;; *) continue ;;
    esac
    if probe_model "$c"; then printf '%s\n' "$c"; return 0; fi
  done <<< "$(models_in_use 2>/dev/null || true)"
  # 2. Guess from the backend's known id shapes.
  while IFS= read -r c; do
    [ -n "$c" ] || continue
    if probe_model "$c"; then printf '%s\n' "$c"; return 0; fi
  done <<< "$(model_candidates)"
  # 3. Whatever Claude Code picks on its own — valid, just not necessarily fast.
  probe_model "" && return 0
  return 1
}

# Persist the chosen model so git hooks see it regardless of how the push was
# launched. Args: <model id> (empty is meaningful — see detect_model).
write_model_config() {
  local id="${1:-}" dir
  dir="$(dirname "$CLAUDE_AGENTS_CONFIG")"
  mkdir -p "$dir"
  {
    echo "# Written by \`claude-agents setup\`. Edit freely; the matching"
    echo "# environment variables still override whatever is set here."
    echo "# An empty model means: pass no --model and let the CLI choose."
    echo "CLAUDE_AGENTS_PROVIDER='${2:-$CLAUDE_AGENTS_PROVIDER}'"
    echo "CLAUDE_AGENTS_MODEL='$id'"
  } > "$CLAUDE_AGENTS_CONFIG"
}


# ------------------------------------------------------------------ skip ledger
# Failing open is intentional: a broken reviewer must never wedge a push. But an
# unreviewed push that looks reviewed is the failure mode this whole codebase
# keeps rediscovering, so every skip is announced loudly *and* recorded, so it
# can still be found after the push output has scrolled away.
CLAUDE_AGENTS_SKIP_LOG="${CLAUDE_AGENTS_SKIP_LOG:-${XDG_STATE_HOME:-$HOME/.local/state}/claude-agents/skipped.log}"

# Args: <reason>. Prints an unmissable banner, appends a TSV record, and runs
# CLAUDE_AGENTS_ON_SKIP if set (for desktop notifications, Slack, etc).
record_skip() {
  local reason="$1" repo range ts
  ts="$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
  repo="$(basename "$(git rev-parse --show-toplevel 2>/dev/null || echo unknown)")"
  range="${CLAUDE_AGENTS_SKIP_RANGE:-?}"

  printf '\033[41;97m %s \033[0m\n' "REVIEW SKIPPED — this push was NOT reviewed"
  printf '\033[31m  reason: %s\033[0m\n' "$reason"
  printf '\033[31m  logged: %s\033[0m\n' "$CLAUDE_AGENTS_SKIP_LOG"

  mkdir -p "$(dirname "$CLAUDE_AGENTS_SKIP_LOG")" 2>/dev/null || true
  printf '%s\t%s\t%s\t%s\t%s\n' \
    "$ts" "$repo" "$range" "$CLAUDE_AGENTS_MODEL_LABEL" "$reason" \
    >> "$CLAUDE_AGENTS_SKIP_LOG" 2>/dev/null || true

  # Never let the notifier itself break the push.
  [ -n "${CLAUDE_AGENTS_ON_SKIP:-}" ] && \
    CLAUDE_AGENTS_SKIP_REASON="$reason" sh -c "$CLAUDE_AGENTS_ON_SKIP" >/dev/null 2>&1 || true
  return 0
}

# Recent skips, newest first. Args: [count]
recent_skips() {
  [ -r "$CLAUDE_AGENTS_SKIP_LOG" ] || return 1
  tail -n "${1:-5}" "$CLAUDE_AGENTS_SKIP_LOG" | tail -r 2>/dev/null \
    || tail -n "${1:-5}" "$CLAUDE_AGENTS_SKIP_LOG" | sed '1!G;h;$!d'
}

skip_count() {
  [ -r "$CLAUDE_AGENTS_SKIP_LOG" ] && wc -l < "$CLAUDE_AGENTS_SKIP_LOG" | tr -d ' ' || echo 0
}

# Run the blocking reviewer over a diff spec (a range like origin/main..HEAD, a
# ref like HEAD, or --cached). Prints findings. Returns 1 only when the verdict
# is 'block'; empty/unparseable output fails open (returns 0). Args: <spec>.
run_review() {
  local spec="$1" diff brain prompt raw t0="$SECONDS"
  export CLAUDE_AGENTS_SKIP_RANGE="$spec"
  diff="$(agent_diff "$spec")"
  [ -z "$diff" ] && { echo "  (nothing to review)"; return 0; }
  brain="$(load_brain)"
  prompt="You are a rigorous staff-level engineer reviewing the diff below.
$brain

Your entire response must be a single JSON object and nothing else. Start with
{ and end with }. No preamble, no explanation, no markdown fences, no closing
remark. Shape:
{\"findings\":[{\"severity\":\"error|warning|suggestion\",\"file\":\"\",\"line\":0,\"rule\":\"\",\"comment\":\"\"}],\"verdict\":\"block|pass\"}
Rules:
- severity 'error' ONLY for things that must block a push: bugs, security,
  data loss, broken contracts, or a repeat of a listed past lesson.
- verdict is 'block' iff any finding is 'error'.
- Report at most the 12 most severe findings. Be concise.

DIFF:
$diff"
  # Distinguish the three ways this can go wrong. They all fail open, but
  # collapsing them into one "unparseable" line hid a machine whose model id
  # didn't exist for an entire release — every push looked reviewed and wasn't.
  local envelope err
  envelope="$(printf '%s' "$prompt" | claude_raw)"
  err="$(claude_error "$envelope")"
  # run_timeout kills the CLI mid-stream, which it reports as aborted_streaming
  # rather than as a timeout — surface it as the timeout it actually is.
  if [ -z "$envelope" ] || case "$err" in *aborted_streaming*) true ;; *) false ;; esac; then
    echo "  reviewer: no response within ${CLAUDE_AGENTS_TIMEOUT}s — allowing."
    echo "    the model may be too slow for this diff; raise CLAUDE_AGENTS_TIMEOUT,"
    echo "    or pick a faster model (run: claude-agents doctor)"
    record_skip "no response within ${CLAUDE_AGENTS_TIMEOUT}s (timeout)"
    return 0
  elif [ -n "$err" ]; then
    echo "  reviewer: model call failed — $err"
    echo "    allowing the push; run 'claude-agents doctor' to diagnose"
    record_skip "model call failed — $err"
    return 0
  fi

  raw="$(claude_result "$envelope")"
  local parsed
  if ! parsed="$(extract_json "$raw")"; then
    echo "  reviewer: expected JSON, got prose — allowing. First 200 chars:"
    printf '%s\n' "$raw" | head -c 200 | sed 's/^/    /'
    echo
    record_skip "reviewer returned prose, not JSON"
    return 0
  fi
  raw="$parsed"
  echo "$raw" | jq -r '.findings[]? | "  [\(.severity)] \(.file):\(.line) — \(.rule): \(.comment)"'

  # A clean review prints no findings, which on its own is indistinguishable
  # from the reviewer having quietly done nothing — the failure mode this whole
  # code path exists to make visible. Always confirm that it ran, and on what.
  local n_all n_err
  n_all="$(echo "$raw" | jq -r '(.findings // []) | length' 2>/dev/null || echo 0)"
  n_err="$(echo "$raw" | jq -r '[(.findings // [])[] | select(.severity == "error")] | length' 2>/dev/null || echo 0)"
  if [ "$n_all" = "0" ]; then
    echo "  reviewed in $((SECONDS - t0))s — no findings ($CLAUDE_AGENTS_MODEL_LABEL)"
  else
    echo "  reviewed in $((SECONDS - t0))s — $n_all finding(s), $n_err error(s) ($CLAUDE_AGENTS_MODEL_LABEL)"
  fi

  [ "$(echo "$raw" | jq -r '.verdict')" = "block" ] && return 1 || return 0
}
