#!/usr/bin/env bash
#
# learnharness-dev-check-update.sh — flag when upstream LearnHarness is ahead of the fork's
# `main` mirror. Run daily by the fleet automations dispatcher
# (~/fleet/automations/mac/tools/learnharness-dev-update); safe to run anytime (it only fetches).
#
# Same shape as vorssaint-dev-check-update.sh: reports PR merges, closes and feedback, then
# posts one macOS notification when the pending upstream count changes. Installing stays with
# learnharness-dev-update (the 02:00 fleet update runs it, or run it by hand).
set -uo pipefail

REPO="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd)"
MIRROR_BRANCH="${LEARNHARNESS_DEV_MIRROR_BRANCH:-main}"
STATE_FILE="/tmp/learnharness-dev-update-available"
export PATH="/opt/homebrew/bin:/usr/bin:/bin:$PATH"

cd "$REPO" || exit 1
git rev-parse --git-dir >/dev/null 2>&1 || exit 0
git fetch --quiet origin 2>/dev/null || exit 0
# PR merges, closes and new feedback notify on their own, even with nothing upstream.
"$REPO/scripts/learnharness-dev-prs.sh" --notify >/dev/null
behind="$(git rev-list --count "${MIRROR_BRANCH}..origin/${MIRROR_BRANCH}" 2>/dev/null || echo 0)"

if [[ "$behind" == "0" ]]; then
    rm -f "$STATE_FILE"
    exit 0
fi

previous="$(cat "$STATE_FILE" 2>/dev/null || true)"
echo "$behind" > "$STATE_FILE"
[[ "$previous" == "$behind" ]] && exit 0

plural="commit"; [[ "$behind" != "1" ]] && plural="commits"
body="$behind new $plural upstream. The 02:00 fleet update installs them, or run learnharness-dev-update."
/usr/bin/osascript -e "display notification \"${body//\"/\\\"}\" with title \"LearnHarness update available\"" >/dev/null 2>&1 || true
