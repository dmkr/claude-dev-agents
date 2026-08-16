#!/usr/bin/env bash
# Agent: codebase Q&A. On-demand, not a hook.
# Usage: ask "where do we validate auth tokens?"
# Symlink onto PATH:  ln -sf "$PWD/scripts/ask.sh" ~/.local/bin/ask
set -euo pipefail
Q="$*"
[ -z "$Q" ] && { echo "usage: ask \"your question about this codebase\""; exit 1; }

# Let the model read the repo to answer. Read-only tools, via the adapter so
# this works on whichever CLI is configured.
DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
. "$DIR/lib.sh"

provider_ask "Answer this question about the current codebase. Cite the specific files
and functions involved. If you're unsure, say what you'd need to check.

Question: $Q"
