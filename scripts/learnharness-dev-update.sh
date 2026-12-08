#!/usr/bin/env bash
#
# learnharness-dev-update.sh — pull upstream LearnHarness into Aryan's fork, rebuild, reinstall.
#
# Same flow as vorssaint-dev-update: auto-commit tracked local work -> check Aryan's upstream
# PRs (learnharness-dev-prs.sh) -> fast-forward the `main` mirror -> rebase `my-changes` onto
# it, dropping PR commits upstream merged (headless Claude resolves conflicts, aborts
# safely if it can't) -> verify the fork's patches survived -> hold new outbound hosts for
# review -> build -> swap /Applications/LearnHarness Dev.app (old copy kept, rolled back if
# its server never starts) -> push the branch to the fork.
#
#   learnharness-dev-update            # only rebuilds when upstream moved
#   learnharness-dev-update --force    # rebuild anyway
#   learnharness-dev-update --approve  # accept the new outbound hosts it held, then build
#   learnharness-dev-update --now      # rebuild and swap even while the app is in use
#
# The Dev app is com.learnharness.LearnHarness.dev with its own data in
# ~/Library/Application Support/LearnHarness Dev, signed with Aryan's Apple Development
# identity, never self-updating. Exit 3 = REVIEW (new hosts held). Fork patches:
#   - GPT/Codex on the custom endpoint deliver prose via send_to_user (CLIProxyAPI files
#     Codex commentary as reasoning_content, which rendered as collapsed thinking)
#   - show_image takes a PDF page (rendered locally, instant), and the teacher must show a
#     slide before talking about it
#   - "LearnHarness Dev" name, bundle id, DEV icon, FORK_BUILD (no upstream auto-update)
set -uo pipefail

REPO="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd)"
WORK_BRANCH=my-changes
MIRROR_BRANCH=main
APP="/Applications/LearnHarness Dev.app"
NAME="LearnHarness Dev"
USERDATA="$HOME/Library/Application Support/$NAME"
APPLOG="$USERDATA/logs/main.log"
BUILDLOG="${LEARNHARNESS_DEV_LOG:-/tmp/learnharness-dev-update.log}"
CACHE="$HOME/.cache/learnharness-dev-update"
STATE="$HOME/.local/state/learnharness-dev-update"
# Apple Development: Aryan Saini (D949RXKYAM), pinned by hash like Vorssaint DEV.
SIGN_HASH=BD77994E73F3EFFE094B181DC4302AF23AF5D6AD
SIGN_NAME="Aryan Saini (D949RXKYAM)"
FORCE=0; APPROVE=0; NOW=0
# --now: install even if the app is open and the Mac in use (Aryan asked for the build).
for a in "$@"; do case "$a" in --force) FORCE=1 ;; --approve) APPROVE=1; FORCE=1 ;; --now) NOW=1; FORCE=1 ;; esac; done
export PATH="/opt/homebrew/bin:$HOME/.local/bin:/usr/bin:/bin:/usr/sbin:/sbin:$PATH"
export GIT_EDITOR=true
mkdir -p "$CACHE" "$STATE"
cd "$REPO" || exit 1

log() { printf '%s %s\n' "$(date '+%H:%M:%S')" "$*"; }
notify() {
    log "$1 — $2"
    /usr/bin/osascript -e "display notification \"${2//\"/\\\"}\" with title \"${1//\"/\\\"}\"" >/dev/null 2>&1 || true
}
fail() { notify "LearnHarness Dev update failed" "$1"; exit 1; }
rebase_in_progress() { [[ -d .git/rebase-merge || -d .git/rebase-apply ]]; }
running() { pgrep -f "$APP/Contents/MacOS/" >/dev/null; }
app_ver() { defaults read "$APP/Contents/Info" CFBundleShortVersionString 2>/dev/null; }

patches_intact() {
    grep -q 'CUSTOM_PROVIDER.id && /gpt|codex/' src/agent/tools/send-to-user.ts \
    && grep -q 'REASONING_CONTENT_SIGNATURE' src/agent/narration-guard.ts \
    && grep -q 'loadShown(path, page, signal)' src/agent/tools/show-image.ts \
    && grep -q "Never talk about a slide" src/agent/prompts/teacher/55-images.md \
    && grep -q 'const PRODUCT_NAME = "LearnHarness Dev"' electron/main.cjs \
    && grep -q 'if (FORK_BUILD)' electron/main.cjs \
    && grep -q 'productName: LearnHarness Dev' electron-builder.yml \
    && grep -q 'icon-dev.icns' scripts/after-pack.cjs \
    && [[ -f build/icon-dev.icns ]]
}

resolve_rebase_with_claude() {
    local claude_bin; claude_bin="$(command -v claude 2>/dev/null || true)"
    [[ -n "$claude_bin" ]] || { log "claude not on PATH; cannot auto-resolve."; return 1; }
    log "Asking Claude to resolve the rebase…"
    ( cd "$REPO" && "$claude_bin" -p "You are in the git repository at ${REPO}, Aryan's fork of \
amosblomqvist/learnharness. A 'git rebase ${MIRROR_BRANCH}' of branch '${WORK_BRANCH}' stopped on conflicts. \
Resolve every conflict so the fork's patches survive on top of upstream: needsSendToUser in \
src/agent/tools/send-to-user.ts also covering GPT/Codex models on the custom provider; the \
REASONING_CONTENT_SIGNATURE commentary check in src/agent/narration-guard.ts; in electron/main.cjs \
PRODUCT_NAME \"LearnHarness Dev\" and the FORK_BUILD constant that skips the auto-updater; in \
electron-builder.yml the LearnHarness Dev productName, the .dev appId, mac icon build/icon-dev.icns and \
notarize false; scripts/after-pack.cjs copying build/icon-dev.icns; this script; and their tests. \
Otherwise take upstream's code. Commits whose subject ends in '(PR <number>)' are Aryan's upstream PRs \
cherry-picked early: if upstream already contains that feature, even edited by reviewers, keep upstream's \
version and git rebase --skip the commit. Their status on GitHub (sha, PR, state, newest feedback): \
${PR_STATUS:-unknown}. Keep OPEN and CLOSED ones, adapting them to upstream's current code. For each step: edit the files to a correct merge, git add them, \
git rebase --continue. Never git rebase --abort, never push. Finish with no rebase in progress." \
        --dangerously-skip-permissions ) || true
    ! rebase_in_progress && [[ -z "$(git diff --name-only --diff-filter=U)" ]]
}

# Hostnames hard-coded in shipped source at a ref (tests and docs excluded).
hosts() {
    git grep -ohE 'https?://[A-Za-z0-9.-]+\.[A-Za-z]{2,}' "$1" -- \
        app electron src lib plugins core-plugins.json config.ts package.json electron-builder.yml \
        ':!*.test.*' ':!tests/**' ':!**/*.md' 2>/dev/null |
        sed -E 's#https?://##' | tr '[:upper:]' '[:lower:]' | sort -u
}

# Bring the app up and wait for its server, judged by a fresh "server up" line in its log.
launch_ok() {
    local before; before=$({ wc -l <"$APPLOG"; } 2>/dev/null || echo 0)
    open -g "$APP" 2>/dev/null || return 1
    for _ in $(seq 1 30); do
        sleep 2
        tail -n +"$((before + 1))" "$APPLOG" 2>/dev/null | grep -q "server up:" && return 0
    done
    return 1
}

# npm 12 blocks install scripts the repo hasn't allow-listed; these four are needed on macOS.
install_deps() {
    log "npm ci (lockfile changed or node_modules missing)…"
    npm ci --no-audit --no-fund >>"$BUILDLOG" 2>&1 || return 1
    (cd node_modules/esbuild && node install.js) >>"$BUILDLOG" 2>&1 || return 1
    (cd node_modules/unrs-resolver && node postinstall.js) >>"$BUILDLOG" 2>&1 || return 1
    (cd node_modules/protobufjs && node scripts/postinstall) >>"$BUILDLOG" 2>&1 || return 1
    (cd node_modules/electron && node install.js) >>"$BUILDLOG" 2>&1 || return 1
    npm run plugins:setup >>"$BUILDLOG" 2>&1
}

build_app() {
    local xcode; xcode=$(ls -d /Applications/Xcode-*.app 2>/dev/null | sort -V | tail -1)
    rm -rf dist .next/standalone
    npm run build >>"$BUILDLOG" 2>&1 \
    && node scripts/smoke-provider-runtime.mjs >>"$BUILDLOG" 2>&1 \
    && node scripts/build-server.mjs >>"$BUILDLOG" 2>&1 \
    && node scripts/smoke-server.mjs >>"$BUILDLOG" 2>&1 \
    && DEVELOPER_DIR="$xcode/Contents/Developer" CSC_IDENTITY_AUTO_DISCOVERY=false \
       npx electron-builder --mac dir --arm64 -c.mac.type=development "-c.mac.identity=$SIGN_NAME" >>"$BUILDLOG" 2>&1
}

install_app() {
    local built="$REPO/dist/mac-arm64/$NAME.app" was_running=$1 cur
    [[ -d "$built" ]] || { log "build produced no app"; return 1; }
    codesign --verify --deep --strict "$built" 2>/dev/null || { log "built app fails codesign"; return 1; }
    cur=$(app_ver)
    if [[ "$was_running" == 1 ]]; then
        osascript -e "quit app \"$NAME\"" >/dev/null 2>&1
        for _ in $(seq 1 15); do running || break; sleep 1; done
        running && { log "app would not quit"; return 1; }
    fi
    rm -rf "$CACHE/prev.app"
    [[ -d "$APP" ]] && { mv "$APP" "$CACHE/prev.app" || return 1; }
    ditto "$built" "$APP" || { rm -rf "$APP"; [[ -d "$CACHE/prev.app" ]] && mv "$CACHE/prev.app" "$APP"; return 1; }
    # Spotlight indexes the build output as a second "LearnHarness Dev"; only /Applications should have one.
    rm -rf "$REPO/dist"
    if ! launch_ok; then
        osascript -e "quit app \"$NAME\"" >/dev/null 2>&1; sleep 3
        rm -rf "$APP"; [[ -d "$CACHE/prev.app" ]] && mv "$CACHE/prev.app" "$APP"
        [[ "$was_running" == 1 ]] && open -g "$APP"
        log "new build never started its server, rolled back${cur:+ to $cur}"; return 1
    fi
    [[ "$was_running" == 1 ]] || osascript -e "quit app \"$NAME\"" >/dev/null 2>&1
    return 0
}

log "Repo: $REPO (branch=$WORK_BRANCH)"

if rebase_in_progress; then
    [[ "$(cat .git/rebase-merge/head-name .git/rebase-apply/head-name 2>/dev/null)" == "refs/heads/$WORK_BRANCH" ]] \
        || fail "a rebase of another branch is in progress; finish or abort it by hand"
    resolve_rebase_with_claude || { git rebase --abort >/dev/null 2>&1; fail "leftover rebase not resolved, aborted"; }
fi
[[ "$(git branch --show-current)" == "$WORK_BRANCH" ]] || fail "not on $WORK_BRANCH; check it out first"

if [[ -n "$(git status --porcelain --untracked-files=no)" ]]; then
    log "Uncommitted tracked changes — auto-committing before update."
    git add -u && git commit -q -m "chore: auto-commit local changes before learnharness dev update" || fail "auto-commit failed"
fi

git fetch --quiet --force --tags origin || fail "git fetch failed (network?)"
behind=$(git rev-list --count "${MIRROR_BRANCH}..origin/${MIRROR_BRANCH}" 2>/dev/null || echo 0)

# What happened to each upstream PR the fork carries ("(PR <n>)" commits). Merged ones are
# upstream now, so their fork copies are dropped instead of left for the rebase to trip over.
PR_STATUS="$(scripts/learnharness-dev-prs.sh --notify)"
while IFS=$'\t' read -r _ n state note; do
    [[ -n "${n:-}" ]] && log "PR $n: $state${note:+ (latest: ${note#* })}"
done <<< "$PR_STATUS"
merged="$(awk -F'\t' '$3 == "MERGED" { print $1 }' <<< "$PR_STATUS")"
merged_prs="$(awk -F'\t' '$3 == "MERGED" { printf "%s#%s", sep, $2; sep = ", " }' <<< "$PR_STATUS")"

# A deferred or failed run has already rebased, so "nothing upstream" alone isn't "installed".
installed="$(cat "$STATE/installed" 2>/dev/null)"
if [[ "$behind" == 0 && -z "$merged" && "$FORCE" == 0 && -d "$APP" && "$installed" == "$(git rev-parse HEAD)" ]]; then
    echo "LearnHarness Dev is up to date ($(app_ver), +0 upstream)"; exit 0
fi

old_main=$(git rev-parse "$MIRROR_BRANCH")
if [[ "$behind" != 0 ]]; then
    # Leak guard: hold upstream commits that add outbound hosts until approved.
    new_hosts=$(comm -13 <(hosts "$old_main") <(hosts "origin/$MIRROR_BRANCH"))
    approved_for=$(git rev-parse "origin/$MIRROR_BRANCH")
    if [[ -n "$new_hosts" && "$(cat "$STATE/approved" 2>/dev/null)" != "$approved_for" ]]; then
        if [[ "$APPROVE" == 1 ]]; then echo "$approved_for" >"$STATE/approved"
        else
            echo "REVIEW: upstream +$behind adds outbound hosts:"; sed 's/^/  /' <<<"$new_hosts"
            echo "held. Approve with: learnharness-dev-update --approve"; exit 3
        fi
    fi
    git fetch --quiet origin "${MIRROR_BRANCH}:${MIRROR_BRANCH}" || fail "$MIRROR_BRANCH could not fast-forward"
fi
if [[ "$behind" != 0 || -n "$merged" ]]; then
    # Turn each merged PR's pick into a drop. The todo abbreviates to at least 7 characters.
    drop_merged="$(mktemp)"; trap 'rm -f "$drop_merged"' EXIT
    {
        echo '#!/bin/sh'
        for sha in $merged; do echo "sed -i '' -E 's/^pick ${sha:0:7}[0-9a-f]* /drop ${sha:0:7} /' \"\$1\""; done
    } > "$drop_merged"
    chmod +x "$drop_merged"
    [[ -n "$merged" ]] && log "Dropping merged PR commit(s): $merged_prs"
    if ! GIT_SEQUENCE_EDITOR="$drop_merged" git rebase -q -i "$MIRROR_BRANCH"; then
        notify "LearnHarness Dev update: resolving conflicts" "Rebase hit conflicts, launching Claude…"
        resolve_rebase_with_claude || { git rebase --abort >/dev/null 2>&1; fail "rebase conflict not resolved, aborted; branch untouched"; }
    fi
fi

git merge-base --is-ancestor "$MIRROR_BRANCH" "$WORK_BRANCH" || fail "$WORK_BRANCH is not on top of $MIRROR_BRANCH; not building"
patches_intact || fail "a fork patch was lost in the rebase; restore it before building"
security find-identity -v -p codesigning | grep -q "$SIGN_HASH" || fail "signing identity $SIGN_HASH is not in the keychain"

was_running=0
if running; then
    idle=$(ioreg -c IOHIDSystem | awk -F'= ' '/HIDIdleTime/{print int($2/1e9); exit}')
    # Quitting mid-lesson drops an unsent answer, so wait for an idle Mac.
    (( idle < 600 && NOW == 0 )) && { echo "DEFERRED: LearnHarness Dev is open and the Mac is in use (+$behind upstream)"; exit 0; }
    was_running=1
fi

: >"$BUILDLOG"
lock_changed=0
git diff --quiet "$old_main" "$MIRROR_BRANCH" -- package-lock.json 'plugins/*/package-lock.json' || lock_changed=1
if [[ "$lock_changed" == 1 || ! -x node_modules/.bin/electron-builder || ! -d node_modules/electron/dist ]]; then
    install_deps || fail "dependency install failed; see $BUILDLOG"
fi
log "Building (output: $BUILDLOG)…"
build_app; built=$?
git checkout -q -- next-env.d.ts 2>/dev/null   # next build rewrites it every time
(( built == 0 )) || fail "build failed; see $BUILDLOG"
install_app "$was_running" || fail "install failed; see $BUILDLOG"

git rev-parse HEAD >"$STATE/installed"
rm -f /tmp/learnharness-dev-update-available
git push --quiet --force-with-lease fork "$WORK_BRANCH" >>"$BUILDLOG" 2>&1 || log "push to fork failed (not fatal)"
notify "LearnHarness Dev updated" "$(app_ver), +$behind upstream, rebuilt and reinstalled.${merged_prs:+ Dropped merged $merged_prs.}"
echo "LearnHarness Dev $(app_ver) installed (+$behind upstream, $(git rev-parse --short HEAD))"
