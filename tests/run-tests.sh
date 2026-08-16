#!/usr/bin/env bash
# Test suite for claude-agents. Runs offline: no credentials, no model calls.
#
# Every case here corresponds to a bug that actually shipped or was caught
# during development. The recurring failure mode in this codebase is the
# *silent pass* — the hooks fail open, so a broken reviewer is indistinguishable
# from a clean review unless something explicitly checks. These tests are that
# something.
#
# Usage: tests/run-tests.sh
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PASS=0; FAIL=0
ok()   { PASS=$((PASS+1)); printf '  \033[32mok\033[0m   %s\n' "$1"; }
bad()  { FAIL=$((FAIL+1)); printf '  \033[31mFAIL\033[0m %s\n' "$1"; [ -n "${2:-}" ] && printf '         %s\n' "$2"; }
is()   { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "expected [$3], got [$2]"; fi; }
true_() { if "$@" >/dev/null 2>&1; then ok "$1"; else bad "$1" "expected success"; fi; }

section() { printf '\n\033[1m%s\033[0m\n' "$1"; }

# ---------------------------------------------------------------- syntax
section "Syntax"
for f in "$ROOT"/claude-agents "$ROOT"/libexec/*.sh "$ROOT"/libexec/providers/*.sh "$ROOT"/tests/*.sh; do
  [ -e "$f" ] || continue
  if bash -n "$f" 2>/dev/null; then ok "parses: ${f#$ROOT/}"; else bad "parses: ${f#$ROOT/}"; fi
done

# ---------------------------------------------------------------- contract
# A provider that silently lacks a function would fall back to whatever the
# previously sourced adapter defined, or error at call time deep inside a hook.
section "Provider contract"
CONTRACT="provider_cli provider_setting_env provider_backend provider_init_perf_args
provider_raw provider_text provider_error provider_result provider_probe
provider_models_in_use provider_candidates provider_default_model
provider_fast_class provider_ask"
for p in "$ROOT"/libexec/providers/*.sh; do
  name="$(basename "$p" .sh)"
  for fn in $CONTRACT; do
    if grep -qE "^${fn}\(\)" "$p"; then ok "$name defines $fn"; else bad "$name defines $fn"; fi
  done
done


# ---------------------------------------------------------------- provider
# The config file must be read BEFORE the adapter is sourced. Selecting first
# let a config-set provider update the variable while the other adapter was
# already loaded — labels, doctor and the ledger would all name a CLI that
# never ran.
section "Provider selection"
prov() { # <config contents|-> [env...]
  local cfg="$1"; shift
  local tmp; tmp="$(mktemp)"
  if [ "$cfg" = "-" ]; then rm -f "$tmp"; else printf '%s\n' "$cfg" > "$tmp"; fi
  env -i HOME="$HOME" PATH="$PATH" CLAUDE_AGENTS_CONFIG="$tmp" "$@" \
    bash -c "cd '$ROOT' && . ./libexec/lib.sh && printf '%s|%s' \"\$CLAUDE_AGENTS_PROVIDER\" \"\$(provider_cli)\"" 2>/dev/null
  rm -f "$tmp"
}
is "config selects the adapter (no mismatch)" "$(prov "CLAUDE_AGENTS_PROVIDER=codex")"          "codex|codex"
is "env overrides the config file"            "$(prov "CLAUDE_AGENTS_PROVIDER=codex" CLAUDE_AGENTS_PROVIDER=claude)" "claude|claude"
is "variable and adapter never disagree"      "$(prov "CLAUDE_AGENTS_PROVIDER=claude")"         "claude|claude"

# An unknown provider must fail loudly rather than silently falling back.
if env -i HOME="$HOME" PATH="$PATH" CLAUDE_AGENTS_PROVIDER=nope \
     bash -c "cd '$ROOT' && . ./libexec/lib.sh" >/dev/null 2>&1; then
  bad "unknown provider is rejected"
else
  ok "unknown provider is rejected"
fi

# ---------------------------------------------------------------- helpers
section "is_json / extract_json"
# shellcheck source=../libexec/lib.sh
. "$ROOT/libexec/lib.sh"

# `jq empty` succeeds on empty input, so a naive is_json returns true for "" —
# an empty reviewer result then parses as valid, yields no findings and no
# verdict, and is reported as a clean pass. This shipped.
if is_json ""      ; then bad "is_json '' is false (empty must not parse)"; else ok "is_json '' is false"; fi
if is_json "   "   ; then bad "is_json whitespace is false"; else ok "is_json whitespace is false"; fi
if is_json '{"a":1}'; then ok "is_json accepts an object"; else bad "is_json accepts an object"; fi
if is_json 'nope'  ; then bad "is_json rejects prose"; else ok "is_json rejects prose"; fi

is "extract_json: bare"         "$(extract_json '{"verdict":"pass"}' 2>/dev/null)"                    '{"verdict":"pass"}'
is "extract_json: prose-wrapped" "$(extract_json 'Here: {"verdict":"pass"} done' 2>/dev/null)"         '{"verdict":"pass"}'
is "extract_json: nested"       "$(extract_json 'x {"a":{"b":1}} y' 2>/dev/null)"                      '{"a":{"b":1}}'
if extract_json 'no json at all' >/dev/null 2>&1; then bad "extract_json rejects prose-only"; else ok "extract_json rejects prose-only"; fi
if extract_json '' >/dev/null 2>&1;              then bad "extract_json rejects empty";      else ok "extract_json rejects empty"; fi

# ---------------------------------------------------------------- resolution
# Model resolution has to distinguish unset from set-but-empty: an empty value
# means "pass no --model", and treating it as unset reintroduces the 404 that
# setup probed its way around.
section "Model resolution"
resolve() { # <config contents|-> [env assignments...]
  local cfg="$1"; shift
  local tmp; tmp="$(mktemp)"
  if [ "$cfg" = "-" ]; then rm -f "$tmp"; else printf '%s\n' "$cfg" > "$tmp"; fi
  env -i HOME="$HOME" PATH="$PATH" CLAUDE_AGENTS_CONFIG="$tmp" "$@" \
    bash -c "cd '$ROOT' && . ./libexec/lib.sh && printf '%s|%s' \"\$CLAUDE_AGENTS_MODEL\" \"\${CLAUDE_AGENTS_MODEL_ARGS[*]+\${CLAUDE_AGENTS_MODEL_ARGS[*]}}\"" 2>/dev/null
  rm -f "$tmp"
}
is "config file is used"            "$(resolve "CLAUDE_AGENTS_MODEL='m1'")"                    "m1|--model m1"
is "env overrides config"           "$(resolve "CLAUDE_AGENTS_MODEL='m1'" CLAUDE_AGENTS_MODEL=m2)" "m2|--model m2"
is "explicit-empty means no flag"   "$(resolve "CLAUDE_AGENTS_MODEL=''")"                      "|"
is "unset falls back to a default"  "$(resolve - | cut -d'|' -f1)"                             "claude-haiku-4-5"

# ---------------------------------------------------------------- run_review
# All three failure kinds fail open, but each needs its own message: they have
# different fixes, and one shared "unparseable" line hid a machine whose model
# id did not resolve for an entire release.
section "run_review branches"
review_with() { # <provider_raw body> ; echoes output, sets REVIEW_RC
  local body="$1" out
  out="$(cd "$ROOT" && bash -c "
    . ./libexec/lib.sh
    # lib.sh sets -e; a blocking verdict returns 1 and would abort this harness
    # shell before the status is recorded.
    set +e
    agent_diff() { printf 'diff --git a/x b/x\n+changed\n'; }
    load_brain()  { printf ''; }
    provider_raw() { $body; }
    run_review HEAD 2>&1; echo \"RC=\$?\"" 2>&1)"
  # review_with is always called inside $( ), so an assignment here would not
  # reach the caller — hand the exit status back through a file instead.
  printf '%s' "$out" | sed -n 's/^RC=//p' | tail -1 > "$RCFILE"
  printf '%s' "$out" | grep -v '^RC='
}
RCFILE="$(mktemp)"
trap 'rm -f "$RCFILE"' EXIT
rc() { cat "$RCFILE"; }

out="$(review_with 'printf "%s" "{\"is_error\":false,\"result\":\"{\\\"findings\\\":[],\\\"verdict\\\":\\\"pass\\\"}\"}"')"
case "$out" in *"no findings"*) ok "clean review reports it ran" ;; *) bad "clean review reports it ran" "$out" ;; esac
is "clean review allows" "$(rc)" "0"

out="$(review_with 'printf "%s" "{\"is_error\":false,\"result\":\"prefix {\\\"findings\\\":[{\\\"severity\\\":\\\"error\\\",\\\"file\\\":\\\"a\\\",\\\"line\\\":1,\\\"rule\\\":\\\"r\\\",\\\"comment\\\":\\\"c\\\"}],\\\"verdict\\\":\\\"block\\\"} suffix\"}"')"
is "prose-wrapped block still blocks" "$(rc)" "1"

out="$(review_with 'printf "%s" "{\"is_error\":true,\"api_error_status\":404,\"result\":\"bad model\"}"')"
case "$out" in *"model call failed"*404*) ok "API error names the status" ;; *) bad "API error names the status" "$out" ;; esac
is "API error still allows (fail open)" "$(rc)" "0"

out="$(review_with 'printf ""')"
case "$out" in *"no response within"*) ok "timeout is reported as a timeout" ;; *) bad "timeout is reported as a timeout" "$out" ;; esac
is "timeout still allows (fail open)" "$(rc)" "0"

out="$(review_with 'printf "%s" "{\"is_error\":false,\"result\":\"I reviewed it and it looks fine to me.\"}"')"
case "$out" in *"got prose"*) ok "prose-only is reported as prose" ;; *) bad "prose-only is reported as prose" "$out" ;; esac

# ---------------------------------------------------------------- failing loud
# An adapter that reports a failed call as success is the worst outcome: the
# push is allowed and looks reviewed. Every provider must report *something*.
section "Providers fail loud"
for p in "$ROOT"/libexec/providers/*.sh; do
  name="$(basename "$p" .sh)"
  err="$(cd "$ROOT" && bash -c "
    . ./libexec/lib.sh 2>/dev/null
    . '$p'
    provider_error '{\"exit\":1,\"error\":\"boom\",\"is_error\":true,\"api_error_status\":500,\"result\":\"boom\"}'" 2>/dev/null)"
  if [ -n "$err" ]; then ok "$name reports a failed call"; else bad "$name reports a failed call" "provider_error returned empty"; fi
done


# ---------------------------------------------------------------- skip ledger
# Failing open is fine; failing open *silently* is not. Every skip must be
# announced and recorded, and a clean review must never record one — a ledger
# that cries wolf gets ignored, which returns us to invisible skips.
section "Skip ledger"
LOG="$(mktemp)"; rm -f "$LOG"
skip_case() { # <provider_raw body> -> prints run output
  cd "$ROOT" && CLAUDE_AGENTS_SKIP_LOG="$LOG" bash -c "
    . ./libexec/lib.sh
    set +e
    agent_diff() { printf 'diff --git a/x b/x\n+y\n'; }
    load_brain()  { printf ''; }
    provider_raw() { $1; }
    run_review HEAD" 2>&1
}

out="$(skip_case 'printf ""')"
case "$out" in *"REVIEW SKIPPED"*) ok "timeout announces a skip" ;; *) bad "timeout announces a skip" "$out" ;; esac
is "timeout writes one ledger entry" "$(wc -l < "$LOG" | tr -d ' ')" "1"

out="$(skip_case 'printf "%s" "{\"is_error\":true,\"api_error_status\":404,\"result\":\"nope\"}"')"
case "$out" in *"REVIEW SKIPPED"*) ok "API error announces a skip" ;; *) bad "API error announces a skip" "$out" ;; esac
is "ledger now has two entries" "$(wc -l < "$LOG" | tr -d ' ')" "2"
case "$(cat "$LOG")" in *404*) ok "ledger records the reason" ;; *) bad "ledger records the reason" ;; esac

rm -f "$LOG"
out="$(skip_case 'printf "%s" "{\"is_error\":false,\"result\":\"{\\\"findings\\\":[],\\\"verdict\\\":\\\"pass\\\"}\"}"')"
case "$out" in *"REVIEW SKIPPED"*) bad "clean review records no skip" "announced a skip" ;; *) ok "clean review records no skip" ;; esac
is "clean review leaves the ledger empty" "$([ -f "$LOG" ] && wc -l < "$LOG" | tr -d ' ' || echo 0)" "0"

# The notifier must never be able to break a push.
out="$(cd "$ROOT" && CLAUDE_AGENTS_SKIP_LOG="$LOG" CLAUDE_AGENTS_ON_SKIP='exit 7' bash -c "
  . ./libexec/lib.sh
  set +e
  agent_diff() { printf 'diff\n'; }; load_brain() { printf ''; }
  provider_raw() { printf ''; }
  run_review HEAD >/dev/null 2>&1; echo \"RC=\$?\"" 2>&1)"
is "a failing notifier still allows the push" "$(printf '%s' "$out" | sed -n 's/^RC=//p')" "0"
rm -f "$LOG"

# ---------------------------------------------------------------- summary
printf '\n%s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
