#!/bin/bash
# Rebuild "your own" T3 Code: newest upstream nightly + PRs in .mine/prs.txt + branch mine/features.
#
#   .mine/rebuild.sh                          build if anything changed (on AC power), stage/install
#   .mine/rebuild.sh --force                  rebuild even if nothing changed or on battery
#   .mine/rebuild.sh --stage-only             build if needed (even on battery) and stage for in-app restart
#   .mine/rebuild.sh --install                only install an already-built (staged) app, if T3 Code isn't running
#   .mine/rebuild.sh --install-after-exit PID wait for PID + app to exit, install staged app, and relaunch
#
# Runs every few hours from launchd (see .mine/README.md). Logs: ~/Library/Logs/t3code-mine/
set -euo pipefail

REPO="$HOME/Projects/t3code-mine"
STATE="$HOME/Library/Application Support/t3code-mine"
LOGDIR="$HOME/Library/Logs/t3code-mine"
APP_NAME="T3 Code (Nightly)"
APP="/Applications/$APP_NAME.app"
BACKUP="$HOME/Applications/$APP_NAME (official backup).app"
STAGED="$STATE/staged/$APP_NAME.app"
UPSTREAM_REPO="pingdotgg/t3code"

export PATH="$HOME/.local/share/vite-plus/bin:$HOME/.cargo/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:$PATH"
export GIT_TERMINAL_PROMPT=0

mkdir -p "$STATE/staged" "$LOGDIR"
LOG="$LOGDIR/rebuild-$(date +%Y%m%d-%H%M%S).log"
exec > >(tee -a "$LOG") 2>&1
ls -1t "$LOGDIR"/rebuild-*.log 2>/dev/null | tail -n +31 | xargs -I{} rm -f "{}"

notify() { osascript -e "display notification \"$2\" with title \"$1\"" >/dev/null 2>&1 || true; }
fail() { echo "FAILED: $*"; notify "T3 Code (Mine) build failed" "$*"; echo "$*" > "$STATE/last-error"; exit 1; }

MODE="${1:-}"
WAIT_PID="${2:-}"
FORCE=0
STAGE_ONLY=0
case "$MODE" in
  --force) FORCE=1 ;;
  --stage-only) STAGE_ONLY=1 ;;
  --install|--install-after-exit|"") ;;
  *) echo "Unknown option: $MODE"; exit 2 ;;
esac

# One run at a time.
LOCK="$STATE/lock"
if ! mkdir "$LOCK" 2>/dev/null; then
  if [ -f "$LOCK/pid" ] && kill -0 "$(cat "$LOCK/pid")" 2>/dev/null; then
    OTHER_PID=$(cat "$LOCK/pid")
    if [ "$STAGE_ONLY" = "1" ]; then
      echo "Waiting for running rebuild (pid $OTHER_PID) to finish..."
      while kill -0 "$OTHER_PID" 2>/dev/null; do sleep 2; done
      if [ -d "$STAGED" ] && [ -f "$STATE/staged-build" ]; then
        echo "== staged $(head -1 "$STATE/staged-build")"
        exit 0
      fi
      [ -f "$STATE/last-error" ] && fail "$(cat "$STATE/last-error")"
      fail "Previous rebuild finished without staging an app."
    fi
    echo "Another rebuild is running."
    exit 0
  fi
  rm -rf "$LOCK"; mkdir "$LOCK"
fi
echo $$ > "$LOCK/pid"
cleanup() {
  rm -rf "$LOCK"
  # Never leave the repo on a branch without .mine/rebuild.sh (otherwise launchd fails on every future run).
  if [ -d "$REPO/.git" ] && [ ! -f "$REPO/.mine/rebuild.sh" ]; then
    git -C "$REPO" reset --quiet --hard || true
    git -C "$REPO" checkout --quiet -f mine/features || true
  fi
}
trap cleanup EXIT

# Fixed-string match: the app name contains regex characters like "(".
app_running() { ps -axo command= | grep -F "$APP/Contents/MacOS/" | grep -vq -F "grep"; }

install_staged() {
  [ -d "$STAGED" ] || { echo "Nothing staged."; return 0; }
  if app_running; then echo "T3 Code is running; staged build waits."; return 0; fi
  # Keep the official signed app once, as a fallback.
  if [ -d "$APP" ] && [ ! -d "$BACKUP" ] && codesign -dv "$APP" 2>&1 | grep -q '^TeamIdentifier=[A-Z0-9]\{10\}$'; then
    mkdir -p "$HOME/Applications"
    echo "Backing up official app to $BACKUP"
    ditto "$APP" "$BACKUP"
  fi
  echo "Installing staged build into $APP"
  rm -rf "$APP.mine-old"
  [ -d "$APP" ] && mv "$APP" "$APP.mine-old"
  if ditto "$STAGED" "$APP"; then
    xattr -dr com.apple.quarantine "$APP" 2>/dev/null || true
    rm -rf "$APP.mine-old" "$STAGED"
    cp "$STATE/staged-build" "$STATE/installed-build" 2>/dev/null || true
    echo "Installed $(cat "$STATE/installed-build" 2>/dev/null)"
    notify "T3 Code (Mine) updated" "$(head -1 "$STATE/installed-build" 2>/dev/null)"
  else
    rm -rf "$APP"; mv "$APP.mine-old" "$APP"
    fail "Could not copy the new app into /Applications"
  fi
}

offer_restart() {
  # Ask (from launchd) whether to restart now; "Later" keeps the staged build for the next quiet moment.
  local answer
  answer=$(osascript -e "display dialog \"A new build of T3 Code (Mine) is ready:\n$(head -1 "$STATE/staged-build")\n\nRestart T3 Code now to install it? Running agents will stop.\" buttons {\"Later\", \"Restart now\"} default button \"Later\" with title \"T3 Code (Mine)\" giving up after 1800" 2>/dev/null || true)
  if [[ "$answer" == *"Restart now"* ]]; then
    osascript -e "tell application \"$APP_NAME\" to quit" >/dev/null 2>&1 || true
    for _ in $(seq 1 60); do app_running || break; sleep 1; done
    app_running && { echo "T3 Code did not quit; leaving build staged."; return 0; }
    install_staged
    open "$APP"
  fi
}

if [ "$MODE" = "--install" ]; then install_staged; exit 0; fi

if [ "$MODE" = "--install-after-exit" ]; then
  for _ in $(seq 1 60); do
    if [ -n "$WAIT_PID" ] && kill -0 "$WAIT_PID" 2>/dev/null; then
      sleep 1
      continue
    fi
    app_running || break
    sleep 1
  done
  app_running && fail "T3 Code did not quit in time; leaving build staged."
  install_staged
  if [ "${MINE_RELAUNCH:-1}" = "1" ]; then
    open "$APP"
  fi
  exit 0
fi

# Builds take several minutes of full CPU: only build when plugged in (manual --force / in-app --stage-only still build).
if [ "$FORCE" != "1" ] && [ "$STAGE_ONLY" != "1" ] && ! pmset -g batt | grep -q "AC Power"; then
  echo "== $(date) on battery; skipping. Will check again next run."
  install_staged
  exit 0
fi

cd "$REPO"
echo "== $(date) rebuild start"
git fetch --quiet origin

TAG=$(git ls-remote --tags --refs upstream 'v*-nightly.*' | awk -F/ '{print $NF}' | python3 -c 'import sys, re; tags=[l.strip() for l in sys.stdin if l.strip()]; print(max(tags, key=lambda t: [int(x) for x in re.findall(r"\d+", t)])) if tags else None')
[ -n "$TAG" ] || fail "No upstream nightly tag found"
git fetch --quiet --no-tags upstream main "refs/tags/$TAG:refs/tags/$TAG"
VERSION="${TAG#v}"
FEATURES_SHA=$(git rev-parse origin/mine/features)

# PR list comes from the pushed mine/features branch.
PRS=$(git show origin/mine/features:.mine/prs.txt | sed 's/#.*//' | tr -s ' \t' '\n' | grep -E '^[0-9]+$' || true)
PR_STATE=""
for pr in $PRS; do
  head=$(gh pr view "$pr" -R "$UPSTREAM_REPO" --json headRefOid --jq .headRefOid) || fail "Could not read PR #$pr"
  refreshed=$(git rev-parse --verify --quiet "origin/mine/pr-$pr" || true)
  PR_STATE="$PR_STATE $pr@$head${refreshed:+/refreshed@$refreshed}"
done
FINGERPRINT="$TAG features@$FEATURES_SHA$PR_STATE"
echo "Inputs: $FINGERPRINT"

if [ "$FORCE" != "1" ]; then
  if [ "$STAGE_ONLY" = "1" ] && [ -d "$STAGED" ] && [ "$FINGERPRINT" = "$(sed -n 2p "$STATE/staged-build" 2>/dev/null)" ]; then
    echo "Latest build is already staged."
    echo "== staged $(head -1 "$STATE/staged-build")"
    exit 0
  fi
  if [ "$STAGE_ONLY" != "1" ] && { [ "$FINGERPRINT" = "$(sed -n 2p "$STATE/installed-build" 2>/dev/null)" ] || [ "$FINGERPRINT" = "$(sed -n 2p "$STATE/staged-build" 2>/dev/null)" ]; }; then
    echo "Nothing changed since the last build."
    install_staged
    exit 0
  fi
fi

# Auto-merge trivial conflicts when ONLY flat i18n translation JSON catalogs conflict.
resolve_i18n_only_conflicts() {
  local base_ref="$1"
  local theirs_ref="$2"
  local conflicts
  conflicts=$(git diff --name-only --diff-filter=U)
  [ -n "$conflicts" ] || return 0
  if echo "$conflicts" | grep -qvE '/i18n/translations/[^/]+\.json$'; then
    return 1
  fi
  python3 - "$REPO" "$base_ref" "$theirs_ref" <<'PY'
import json, subprocess, sys

repo, base_ref, theirs_ref = sys.argv[1:4]
files = subprocess.check_output(["git", "-C", repo, "diff", "--name-only", "--diff-filter=U"], text=True).splitlines()
for f in files:
    base_d = json.loads(subprocess.check_output(["git", "-C", repo, "show", f"{base_ref}:{f}"], text=True))
    ours_raw = subprocess.check_output(["git", "-C", repo, "show", f"HEAD:{f}"], text=True)
    ours_d = json.loads(ours_raw)
    theirs_d = json.loads(subprocess.check_output(["git", "-C", repo, "show", f"{theirs_ref}:{f}"], text=True))
    added, updated = {}, {}
    for k, v in theirs_d.items():
        if k not in base_d or base_d[k] != v:
            if k in ours_d:
                if ours_d[k] != v:
                    updated[k] = v
            else:
                added[k] = v
    lines = ours_raw.splitlines()
    new_lines = []
    for line in lines:
        if line.startswith('  "') and '": ' in line:
            key = json.loads(line[2:].split('": ', 1)[0] + '"')
            if key in updated:
                comma = "," if line.rstrip().endswith(",") else ""
                val_s = json.dumps(updated[key], ensure_ascii=False)
                new_lines.append(f'  {json.dumps(key, ensure_ascii=False)}: {val_s}{comma}')
                continue
        new_lines.append(line)
    if added:
        close_idx = len(new_lines) - 1
        while close_idx >= 0 and new_lines[close_idx].strip() != "}":
            close_idx -= 1
        prev_idx = close_idx - 1
        while prev_idx >= 0 and not new_lines[prev_idx].strip():
            prev_idx -= 1
        if prev_idx >= 0 and not new_lines[prev_idx].rstrip().endswith(","):
            new_lines[prev_idx] = new_lines[prev_idx].rstrip() + ","
        items = list(added.items())
        insert_lines = [
            f'  {json.dumps(k, ensure_ascii=False)}: {json.dumps(v, ensure_ascii=False)}{"," if i < len(items) - 1 else ""}'
            for i, (k, v) in enumerate(items)
        ]
        new_lines = new_lines[:close_idx] + insert_lines + new_lines[close_idx:]
    result = "\n".join(new_lines) + "\n"
    assert len(json.loads(result)) == len(ours_d) + len(added), f"Key count mismatch in {f}"
    with open(f"{repo}/{f}", "w", encoding="utf-8") as fp:
        fp.write(result)
    subprocess.check_call(["git", "-C", repo, "add", f])
PY
}

apply_pr_ref() {
  local pr="$1"
  local ref="$2"
  local base
  base=$(git merge-base "$ref" upstream/main)
  git diff --binary "$base" "$ref" > "$STATE/pr-$pr.patch"
  if git apply --3way --index "$STATE/pr-$pr.patch"; then
    return 0
  fi
  if resolve_i18n_only_conflicts "$base" "$ref"; then
    echo "Auto-merged i18n translation conflicts for PR #$pr ($ref)."
    return 0
  fi
  return 1
}

# Fresh build branch: nightly tag -> PRs -> your features.
git reset --quiet --hard
git clean -fdq -e node_modules -e .mine-local
git checkout --quiet -B mine/build "$TAG"

APPLIED=""
for pr in $PRS; do
  info=$(gh pr view "$pr" -R "$UPSTREAM_REPO" --json state,mergeCommit --jq '.state + " " + (.mergeCommit.oid // "")')
  st=${info%% *}; mc=${info#* }
  if [ "$st" = "MERGED" ] && [ -n "$mc" ] && git merge-base --is-ancestor "$mc" "$TAG" 2>/dev/null; then
    echo "PR #$pr is already in $TAG; skipping (you can remove it from prs.txt)."
    continue
  fi
  git fetch --quiet --no-tags upstream "pull/$pr/head:refs/mine/pr/$pr" --force
  used_ref="refs/mine/pr/$pr"
  if ! apply_pr_ref "$pr" "$used_ref"; then
    git reset --quiet --hard
    if git rev-parse --verify --quiet "origin/mine/pr-$pr" >/dev/null; then
      echo "Upstream PR #$pr conflicted on $TAG; trying refreshed branch origin/mine/pr-$pr..."
      used_ref="origin/mine/pr-$pr"
      if ! apply_pr_ref "$pr" "$used_ref"; then
        git status --short | grep -E '^(UU|AA|DU|UD) ' || true
        git reset --quiet --hard
        fail "PR #$pr (and refreshed origin/mine/pr-$pr) no longer applies cleanly on $TAG."
      fi
    else
      git status --short | grep -E '^(UU|AA|DU|UD) ' || true
      fail "PR #$pr no longer applies cleanly on $TAG (conflict). Refresh it onto $TAG."
    fi
  fi
  git commit --quiet --no-verify -m "mine: apply upstream PR #$pr ($(git rev-parse --short "$used_ref"))"
  APPLIED="$APPLIED #$pr"
done

if ! git merge --quiet --no-ff --no-edit -m "mine: merge mine/features" origin/mine/features; then
  git merge --abort || true
  fail "mine/features conflicts with $TAG. Rebase mine/features onto $TAG."
fi

for patch in .mine/patches/*.patch; do
  [ -f "$patch" ] || continue
  name=$(basename "$patch")
  if git apply --check --reverse "$patch" 2>/dev/null; then
    echo "Patch $name is already applied; skipping."
    continue
  fi
  if ! git apply --3way --index "$patch"; then
    git status --short | grep -E '^(UU|AA|DU|UD) ' || true
    git reset --quiet --hard
    fail "Patch $name no longer applies cleanly on $TAG +$APPLIED."
  fi
  git commit --quiet --no-verify -m "mine: apply patch $name"
done

# Bake in official T3 Connect public identifiers from .env.example (Clerk + relay) and the official
# update feed (app-update.yml) so T3 Connect works and new nightlies show up in T3 Code's native
# Update menu / sidebar Update button (while ElectronUpdater routes downloads/installs through us).
env_example() { sed -n "s|^$1=||p" .env.example | head -1; }
export T3CODE_CLERK_PUBLISHABLE_KEY="$(env_example T3CODE_CLERK_PUBLISHABLE_KEY)"
export T3CODE_CLERK_JWT_TEMPLATE="$(env_example T3CODE_CLERK_JWT_TEMPLATE)"
export T3CODE_CLERK_CLI_OAUTH_CLIENT_ID="$(env_example T3CODE_CLERK_CLI_OAUTH_CLIENT_ID)"
export T3CODE_RELAY_URL="$(env_example T3CODE_RELAY_URL)"
export T3CODE_DESKTOP_UPDATE_REPOSITORY="$UPSTREAM_REPO"
[ -n "$T3CODE_CLERK_PUBLISHABLE_KEY" ] && [ -n "$T3CODE_CLERK_JWT_TEMPLATE" ] && [ -n "$T3CODE_CLERK_CLI_OAUTH_CLIENT_ID" ] && [ -n "$T3CODE_RELAY_URL" ] || fail "Missing T3 Connect public config in .env.example"

echo "== install deps"
vp i || fail "Dependency install failed"
echo "== typecheck"
vp exec effect-tsgo vp check --no-lint --no-fmt || fail "Typecheck failed on $TAG +$APPLIED + mine/features"
echo "== build $VERSION"
rm -rf release
T3CODE_DESKTOP_VERSION="$VERSION" vp run dist:desktop:dmg:arm64 || fail "Desktop build failed"
DMG=$(ls -t release/*.dmg 2>/dev/null | head -1)
[ -n "$DMG" ] || fail "Build produced no DMG"

MNT=$(mktemp -d)
hdiutil attach -nobrowse -readonly -mountpoint "$MNT" "$DMG" >/dev/null || fail "Could not open DMG"
SRC=$(ls -d "$MNT"/*.app | head -1)
rm -rf "$STAGED"
ditto "$SRC" "$STAGED"
hdiutil detach "$MNT" >/dev/null || true
rm -rf "$MNT" release

git push --quiet --force origin mine/build || echo "(could not push mine/build; continuing)"
printf '%s +%s + mine/features\n%s\n' "$TAG" "${APPLIED:- no PRs}" "$FINGERPRINT" > "$STATE/staged-build"
rm -f "$STATE/last-error"
echo "== staged $(head -1 "$STATE/staged-build")"

if [ "$STAGE_ONLY" = "1" ]; then
  echo "Staged for in-app restart."
elif app_running; then
  echo "T3 Code is running; the build is staged and ready to install from T3 Code's Update menu (or '.mine/rebuild.sh --install')."
else
  install_staged
fi
echo "== $(date) done"
