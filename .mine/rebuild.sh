#!/bin/bash
# Rebuild "your own" T3 Code: newest upstream nightly + PRs in .mine/prs.txt + branch mine/features.
#
#   .mine/rebuild.sh                          build if anything changed (on AC power), stage/install
#   .mine/rebuild.sh --force                  rebuild even if nothing changed or on battery
#   .mine/rebuild.sh --stage-only             build if needed (even on battery) and stage for in-app restart
#   .mine/rebuild.sh --install                only install an already-built (staged) app, if T3 Code isn't running
#   .mine/rebuild.sh --install-after-exit PID wait for PID + app to exit, install staged app, and relaunch
#   .mine/rebuild.sh --sign-current           copy the currently installed app to staging and sign it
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

export PATH="$HOME/.local/bin:$HOME/.local/share/vite-plus/bin:$HOME/.cargo/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:$PATH"
export GIT_TERMINAL_PROMPT=0

mkdir -p "$STATE/staged" "$LOGDIR"
LOG="$LOGDIR/rebuild-$(date +%Y%m%d-%H%M%S).log"
exec > >(tee -a "$LOG") 2>&1
ls -1t "$LOGDIR"/rebuild-*.log 2>/dev/null | tail -n +31 | xargs -I{} rm -f "{}"

FINGERPRINT=""
notify() { osascript -e "display notification \"$2\" with title \"$1\"" >/dev/null 2>&1 || true; }
fail() {
  echo "FAILED: $*"
  notify "T3 Code (Mine) build failed" "$*"
  echo "$*" > "$STATE/last-error"
  if [ -n "$FINGERPRINT" ]; then
    printf '%s\n%s\n' "$FINGERPRINT" "$(date +%s)" > "$STATE/last-failed-fingerprint"
  fi
  exit 1
}

retry_cmd() {
  local attempts="$1"
  local delay="$2"
  shift 2
  local i=1
  while true; do
    if "$@"; then
      return 0
    fi
    if [ "$i" -ge "$attempts" ]; then
      return 1
    fi
    echo "Command failed (attempt $i/$attempts), retrying in ${delay}s: $*"
    sleep "$delay"
    i=$((i + 1))
  done
}

MODE="${1:-}"
WAIT_PID="${2:-}"
FORCE=0
STAGE_ONLY=0
case "$MODE" in
  --force) FORCE=1 ;;
  --stage-only) STAGE_ONLY=1 ;;
  --install|--install-after-exit|--sign-current|"") ;;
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

# Sign the staged .app with a stable local Developer ID (or Apple Development) certificate so
# macOS Keychain ACLs and TCC Privacy & Security permissions bind to the Team ID + bundle ID
# instead of a per-build ad-hoc CDHash that resets on every update.
sign_app() {
  local target_app="$1"
  local identity="${MINE_SIGN_IDENTITY:-}"
  if [ -z "$identity" ]; then
    identity=$(security find-identity -v -p codesigning 2>/dev/null \
      | sed -n 's/^[[:space:]]*[0-9]*)[[:space:]]*\([0-9A-F]\{40\}\)[[:space:]]*"Developer ID Application: .*"/\1/p' \
      | head -1 || true)
  fi
  if [ -z "$identity" ]; then
    identity=$(security find-identity -v -p codesigning 2>/dev/null \
      | sed -n 's/^[[:space:]]*[0-9]*)[[:space:]]*\([0-9A-F]\{40\}\)[[:space:]]*"Apple Development: .*"/\1/p' \
      | head -1 || true)
  fi
  if [ -z "$identity" ]; then
    echo "WARNING: No valid Developer ID Application or Apple Development signing identity found; leaving app ad-hoc signed."
    notify "T3 Code (Mine) signing skipped" "No valid code-signing certificate found in login keychain."
    return 0
  fi

  local ent_plist
  ent_plist=$(mktemp -t t3code-mine-entitlements)
  cat > "$ent_plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
  <dict>
    <key>com.apple.security.cs.allow-jit</key>
    <true/>
    <key>com.apple.security.cs.allow-unsigned-executable-memory</key>
    <true/>
    <key>com.apple.security.cs.disable-library-validation</key>
    <true/>
    <key>com.apple.security.automation.apple-events</key>
    <true/>
    <key>com.apple.security.device.camera</key>
    <true/>
    <key>com.apple.security.device.audio-input</key>
    <true/>
  </dict>
</plist>
PLIST

  echo "== sign $target_app ($identity)"
  if ! NODE_PATH="$REPO/scripts/node_modules" node - "$target_app" "$identity" "$ent_plist" <<'JS'
const { sign } = require("@electron/osx-sign");
const [app, identity, entitlements] = process.argv.slice(2);
sign({
  app,
  platform: "darwin",
  identity,
  batchCodesignCalls: true,
  preAutoEntitlements: false,
  preEmbedProvisioningProfile: false,
  ignore: (file) => file.includes("/Contents/Resources/server-compile-cache/"),
  optionsForFile: () => ({
    entitlements,
    hardenedRuntime: true,
    timestamp: "none",
  }),
}).catch((err) => {
  console.error(err);
  process.exit(1);
});
JS
  then
    rm -f "$ent_plist"
    fail "Failed to code-sign $target_app with identity $identity"
  fi
  rm -f "$ent_plist"
  codesign --verify --deep --strict "$target_app" || fail "Code signature verification failed for $target_app"
}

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

if [ "$MODE" = "--sign-current" ]; then
  [ -d "$APP" ] || fail "App not found at $APP"
  rm -rf "$STAGED"
  ditto "$APP" "$STAGED"
  sign_app "$STAGED"
  [ -f "$STATE/installed-build" ] && cp "$STATE/installed-build" "$STATE/staged-build"
  echo "== staged signed copy of current app at $STAGED"
  if ! app_running; then
    install_staged
  else
    echo "T3 Code is running; quit it and run '.mine/rebuild.sh --install' to install the signed app."
  fi
  exit 0
fi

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
retry_cmd 3 3 git fetch --quiet origin || fail "Could not fetch origin"

TAG=$(retry_cmd 3 3 git ls-remote --tags --refs upstream 'v*-nightly.*' | awk -F/ '{print $NF}' | python3 -c 'import sys, re; tags=[l.strip() for l in sys.stdin if l.strip()]; print(max(tags, key=lambda t: [int(x) for x in re.findall(r"\d+", t)])) if tags else None')
[ -n "$TAG" ] || fail "No upstream nightly tag found"
retry_cmd 3 3 git fetch --quiet --no-tags upstream main "refs/tags/$TAG:refs/tags/$TAG" || fail "Could not fetch upstream $TAG"
VERSION="${TAG#v}"
FEATURES_SHA=$(git rev-parse origin/mine/features)

# PR list comes from the pushed mine/features branch.
PRS=$(git show origin/mine/features:.mine/prs.txt | sed 's/#.*//' | tr -s ' \t' '\n' | grep -E '^[0-9]+$' || true)
PR_STATE=""
for pr in $PRS; do
  head=$(retry_cmd 3 3 gh pr view "$pr" -R "$UPSTREAM_REPO" --json headRefOid --jq .headRefOid) || fail "Could not read PR #$pr"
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
  if [ "$STAGE_ONLY" != "1" ] && [ "$FINGERPRINT" = "$(sed -n 1p "$STATE/last-failed-fingerprint" 2>/dev/null)" ]; then
    echo "Skipping background rebuild: this exact input set already failed. Waiting for a new nightly/branch or --force."
    exit 0
  fi
fi

# Always auto-merge trivial conflicts (flat i18n JSON catalogs + pnpm-lock.yaml).
# Returns 0 only if zero unmerged files remain afterwards.
resolve_trivial_conflicts() {
  local base_ref="$1"
  local theirs_ref="$2"
  local conflicts
  conflicts=$(git diff --name-only --diff-filter=U)
  [ -n "$conflicts" ] || return 1

  if echo "$conflicts" | grep -qx 'pnpm-lock.yaml'; then
    git checkout --ours -- pnpm-lock.yaml
    git add pnpm-lock.yaml
    echo "Auto-resolved pnpm-lock.yaml conflict (vp i will reconcile)."
  fi

  local i18n_conflicts
  i18n_conflicts=$(git diff --name-only --diff-filter=U | grep -E '/i18n/translations/[^/]+\.json$' || true)
  if [ -n "$i18n_conflicts" ] && [ -n "$base_ref" ] && [ -n "$theirs_ref" ]; then
    python3 - "$REPO" "$base_ref" "$theirs_ref" <<'PY'
import json, subprocess, sys

repo, base_ref, theirs_ref = sys.argv[1:4]
files = [
    f for f in subprocess.check_output(["git", "-C", repo, "diff", "--name-only", "--diff-filter=U"], text=True).splitlines()
    if "/i18n/translations/" in f and f.endswith(".json")
]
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
  fi

  [ -z "$(git diff --name-only --diff-filter=U)" ]
}

find_codex_bin() {
  if command -v codex >/dev/null 2>&1; then command -v codex; return 0; fi
  local active
  active=$(python3 -c 'import json, os; p=os.path.expanduser("~/.t3/tools/codex/active.json"); print(json.load(open(p)).get("version","")) if os.path.exists(p) else None' 2>/dev/null || true)
  if [ -n "$active" ] && [ -x "$HOME/.t3/tools/codex/$active/bin/codex" ]; then
    echo "$HOME/.t3/tools/codex/$active/bin/codex"; return 0
  fi
  ls -1t "$HOME"/.t3/tools/codex/*/bin/codex 2>/dev/null | head -1 || true
}

find_devin_bin() {
  if command -v devin >/dev/null 2>&1; then command -v devin; return 0; fi
  ls -1t "$HOME"/.t3/tools/devin/*/darwin-aarch64/bin/devin 2>/dev/null | head -1 || true
}

run_with_timeout() {
  local seconds="$1"
  shift
  python3 -c '
import subprocess, sys
timeout = int(sys.argv[1])
cmd = sys.argv[2:]
try:
    proc = subprocess.run(cmd, timeout=timeout)
    sys.exit(proc.returncode)
except subprocess.TimeoutExpired:
    print(f"Auto-heal agent timed out after {timeout}s", file=sys.stderr)
    sys.exit(124)
' "$seconds" "$@"
}

has_conflict_markers() {
  python3 - "$REPO" <<'PY'
import os, subprocess, sys
repo = sys.argv[1]
files = subprocess.check_output(["git", "-C", repo, "diff", "--name-only", "HEAD"], text=True).splitlines()
for f in files:
    p = os.path.join(repo, f)
    if not os.path.isfile(p):
        continue
    try:
        with open(p, "r", encoding="utf-8", errors="ignore") as fh:
            for line in fh:
                if line.startswith(("<<<<<<< ", ">>>>>>> ")):
                    print(f"Conflict marker remains in {f}", file=sys.stderr)
                    sys.exit(0)
    except OSError:
        pass
sys.exit(1)
PY
}

auto_heal_cooldown_active() {
  [ "$FORCE" = "1" ] && return 1
  local prev_fp prev_ts now
  prev_fp=$(sed -n 1p "$STATE/last-failed-fingerprint" 2>/dev/null || true)
  prev_ts=$(sed -n 2p "$STATE/last-failed-fingerprint" 2>/dev/null || true)
  now=$(date +%s)
  if [ "$prev_fp" = "$FINGERPRINT" ] && [[ "$prev_ts" =~ ^[0-9]+$ ]] && [ $((now - prev_ts)) -lt 1800 ]; then
    echo "Skipping auto-heal: this exact input set already failed auto-heal within the last 30 minutes (use --force to retry)."
    return 0
  fi
  return 1
}

run_auto_heal_agent() {
  local prompt="$1"
  local verify_mode="$2" # "conflicts" or "typecheck"
  [ "${MINE_AUTO_RESOLVE:-1}" = "1" ] || return 1
  auto_heal_cooldown_active && return 1

  local codex_bin devin_bin claude_bin provider
  codex_bin=$(find_codex_bin)
  devin_bin=$(find_devin_bin)
  claude_bin=$(command -v claude 2>/dev/null || true)

  for provider in codex devin claude; do
    case "$provider" in
      codex)
        [ -n "$codex_bin" ] || continue
        echo "== auto-heal: trying codex ($codex_bin)"
        printf '%s' "$prompt" | run_with_timeout 300 "$codex_bin" exec --ephemeral --skip-git-repo-check --sandbox workspace-write -C "$REPO" - || true
        ;;
      devin)
        [ -n "$devin_bin" ] || continue
        echo "== auto-heal: trying devin ($devin_bin)"
        (cd "$REPO" && run_with_timeout 300 "$devin_bin" --permission-mode accept-edits -p "$prompt") || true
        ;;
      claude)
        [ -n "$claude_bin" ] || continue
        echo "== auto-heal: trying claude ($claude_bin)"
        printf '%s' "$prompt" | run_with_timeout 300 "$claude_bin" -p --no-session-persistence --permission-mode acceptEdits --allowedTools "Read,Edit,Write,Glob,Grep,Bash(git *)" || true
        ;;
    esac

    if [ "$verify_mode" = "conflicts" ]; then
      if [ -z "$(git diff --name-only --diff-filter=U)" ] && ! has_conflict_markers; then
        echo "== auto-heal ($provider): conflicts cleanly resolved"
        return 0
      fi
      echo "== auto-heal ($provider): conflicts still unresolved; trying next provider if available"
    elif [ "$verify_mode" = "typecheck" ]; then
      if vp exec effect-tsgo vp check --no-lint --no-fmt; then
        echo "== auto-heal ($provider): typecheck now passes"
        return 0
      fi
      echo "== auto-heal ($provider): typecheck still failing; trying next provider if available"
    fi
  done
  return 1
}

auto_resolve_conflicts() {
  local context="$1"
  local patch_file="${2:-}"
  local remaining
  remaining=$(git diff --name-only --diff-filter=U)
  [ -n "$remaining" ] || return 1
  echo "Remaining non-trivial conflicts while applying $context:"
  echo "$remaining"

  local prompt
  prompt=$(cat <<EOF
You are resolving git merge/apply conflicts in $REPO while applying $context.

Remaining unmerged files:
$remaining
${patch_file:+
The full patch being applied is at: $patch_file}

Instructions:
1. Inspect each unmerged file and its conflict markers (<<<<<<< / ======= / >>>>>>>).
2. If upstream refactored or moved a function/type to another file (for example into packages/client-runtime), keep upstream's clean refactor in the original file AND port the PR/branch's intended behavior into the new location.
3. Preserve BOTH upstream's latest changes and the PR/branch's functionality. Make minimal, surgical edits only.
4. Stage every resolved or newly edited file with 'git add'. Do NOT run 'git commit', 'git push', or 'git reset'.
5. Leave zero unmerged files ('git diff --name-only --diff-filter=U' must be empty) and zero conflict markers.
EOF
)
  run_auto_heal_agent "$prompt" "conflicts"
}

apply_pr_ref() {
  local pr="$1"
  local ref="$2"
  local allow_ai="${3:-0}"
  local base
  base=$(git merge-base "$ref" upstream/main)
  git diff --binary "$base" "$ref" > "$STATE/pr-$pr.patch"
  if git apply --3way --index "$STATE/pr-$pr.patch"; then
    return 0
  fi
  if resolve_trivial_conflicts "$base" "$ref"; then
    echo "Auto-merged trivial conflicts (i18n/lockfile) for PR #$pr ($ref)."
    return 0
  fi
  if [ "$allow_ai" = "1" ]; then
    if auto_resolve_conflicts "PR #$pr ($ref) onto $TAG" "$STATE/pr-$pr.patch"; then
      return 0
    fi
  fi
  return 1
}

# Fresh build branch: nightly tag -> PRs -> your features.
git reset --quiet --hard
git clean -fdq -e node_modules -e .mine-local
git checkout --quiet -B mine/build "$TAG"

APPLIED=""
HEALED_PR_SHAS=""
for pr in $PRS; do
  info=$(retry_cmd 3 3 gh pr view "$pr" -R "$UPSTREAM_REPO" --json state,mergeCommit --jq '.state + " " + (.mergeCommit.oid // "")') || fail "Could not read state of PR #$pr"
  st=${info%% *}; mc=${info#* }
  if [ "$st" = "MERGED" ] && [ -n "$mc" ] && git merge-base --is-ancestor "$mc" "$TAG" 2>/dev/null; then
    echo "PR #$pr is already in $TAG; skipping (you can remove it from prs.txt)."
    continue
  fi
  retry_cmd 3 3 git fetch --quiet --no-tags upstream "pull/$pr/head:refs/mine/pr/$pr" --force || fail "Could not fetch PR #$pr"
  used_ref="refs/mine/pr/$pr"
  pr_healed=0
  if ! apply_pr_ref "$pr" "$used_ref" 0; then
    git reset --quiet --hard
    if git rev-parse --verify --quiet "origin/mine/pr-$pr" >/dev/null; then
      echo "Upstream PR #$pr conflicted on $TAG; trying refreshed branch origin/mine/pr-$pr..."
      used_ref="origin/mine/pr-$pr"
      if ! apply_pr_ref "$pr" "$used_ref" 0; then
        echo "Refreshed origin/mine/pr-$pr had non-trivial conflicts on $TAG; attempting automatic conflict resolution..."
        if auto_resolve_conflicts "PR #$pr ($used_ref) onto $TAG" "$STATE/pr-$pr.patch"; then
          pr_healed=1
        else
          git status --short | grep -E '^(UU|AA|DU|UD) ' || true
          git reset --quiet --hard
          fail "PR #$pr (and refreshed origin/mine/pr-$pr) no longer applies cleanly on $TAG."
        fi
      fi
    else
      echo "Upstream PR #$pr had non-trivial conflicts on $TAG; attempting automatic conflict resolution..."
      if apply_pr_ref "$pr" "$used_ref" 1; then
        pr_healed=1
      else
        git status --short | grep -E '^(UU|AA|DU|UD) ' || true
        git reset --quiet --hard
        fail "PR #$pr no longer applies cleanly on $TAG (conflict). Refresh it onto $TAG."
      fi
    fi
  fi
  upstream_short=$(git rev-parse --short "refs/mine/pr/$pr")
  if [ "$pr_healed" = "1" ]; then
    git commit --quiet --no-verify -m "mine: refresh PR #$pr ($upstream_short) onto $TAG"
    HEALED_PR_SHAS="$HEALED_PR_SHAS $pr:$(git rev-parse HEAD)"
  else
    git commit --quiet --no-verify -m "mine: apply upstream PR #$pr ($(git rev-parse --short "$used_ref"))"
  fi
  APPLIED="$APPLIED #$pr"
done

if ! git merge --quiet --no-ff --no-edit -m "mine: merge mine/features" origin/mine/features; then
  if resolve_trivial_conflicts "$(git merge-base HEAD origin/mine/features)" "origin/mine/features" || auto_resolve_conflicts "mine/features merge onto $TAG"; then
    git commit --quiet --no-verify --no-edit
  else
    git merge --abort || true
    fail "mine/features conflicts with $TAG. Rebase mine/features onto $TAG."
  fi
fi

for patch in .mine/patches/*.patch; do
  [ -f "$patch" ] || continue
  name=$(basename "$patch")
  if git apply --check --reverse "$patch" 2>/dev/null; then
    echo "Patch $name is already applied; skipping."
    continue
  fi
  if ! git apply --3way --index "$patch"; then
    if ! auto_resolve_conflicts "local patch $name onto $TAG +$APPLIED" "$REPO/$patch"; then
      git status --short | grep -E '^(UU|AA|DU|UD) ' || true
      git reset --quiet --hard
      fail "Patch $name no longer applies cleanly on $TAG +$APPLIED."
    fi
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
TYPECHECK_HEALED=0
if ! typecheck_out=$(vp exec effect-tsgo vp check --no-lint --no-fmt 2>&1); then
  echo "$typecheck_out"
  echo "Typecheck failed; attempting automatic fix..."
  tc_prompt=$(cat <<EOF
You are fixing TypeScript typecheck errors in $REPO on $TAG +$APPLIED + mine/features.

Typecheck output from 'vp exec effect-tsgo vp check --no-lint --no-fmt':
$(printf '%s\n' "$typecheck_out" | tail -n 120)

Instructions:
1. Fix the type errors minimally while preserving both upstream $TAG behavior and the applied PRs ($APPLIED) / mine/features.
2. Verify with 'vp exec effect-tsgo vp check --no-lint --no-fmt' that zero type errors remain.
3. Stage all edited files with 'git add'. Do NOT run 'git commit', 'git push', or 'git reset'.
EOF
)
  if run_auto_heal_agent "$tc_prompt" "typecheck"; then
    git add -A
    if ! git diff --cached --quiet; then
      git commit --quiet --no-verify -m "mine: auto-fix typecheck on $TAG"
    fi
    TYPECHECK_HEALED=1
  else
    fail "Typecheck failed on $TAG +$APPLIED + mine/features"
  fi
fi

# Persist any cleanly auto-refreshed PR branches back to origin so future nightlies apply cleanly without re-healing.
if [ -n "$HEALED_PR_SHAS" ] && [ "$TYPECHECK_HEALED" = "0" ]; then
  tag_commit=$(git rev-parse "$TAG^{commit}")
  for entry in $HEALED_PR_SHAS; do
    h_pr="${entry%%:*}"
    h_sha="${entry#*:}"
    if [ "$(git rev-parse "${h_sha}^")" = "$tag_commit" ]; then
      echo "== persisting refreshed branch origin/mine/pr-$h_pr ($h_sha)"
      git push --quiet --force origin "$h_sha:refs/heads/mine/pr-$h_pr" || echo "(could not push mine/pr-$h_pr; continuing)"
    fi
  done
fi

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

sign_app "$STAGED"

git push --quiet --force origin mine/build || echo "(could not push mine/build; continuing)"
printf '%s +%s + mine/features\n%s\n' "$TAG" "${APPLIED:- no PRs}" "$FINGERPRINT" > "$STATE/staged-build"
rm -f "$STATE/last-error" "$STATE/last-failed-fingerprint"
echo "== staged $(head -1 "$STATE/staged-build")"

if [ "$STAGE_ONLY" = "1" ]; then
  echo "Staged for in-app restart."
elif app_running; then
  echo "T3 Code is running; the build is staged and ready to install from T3 Code's Update menu (or '.mine/rebuild.sh --install')."
else
  install_staged
fi
echo "== $(date) done"
