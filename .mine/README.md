# Your own T3 Code build

This fork (`Tide-Trends/t3code`) builds a personal T3 Code that stays on the official nightly track and adds:

1. **Upstream PRs** listed in [`prs.txt`](prs.txt) (applied as patches on top of each nightly),
2. **Your own changes** on the `mine/features` branch, and
3. **Local patches** in `.mine/patches/*.patch` (applied after PRs and `mine/features`, e.g. fixes on top of unmerged PRs).

## How it works

`.mine/rebuild.sh` runs every 3 hours from launchd (`~/Library/LaunchAgents/dev.t3code-mine.rebuild.plist`):

0. On battery it does nothing (except install an already-built app if T3 Code is closed); it only builds while plugged in. `--force` builds anyway.
1. Fetches upstream and picks the newest `v*-nightly.*` tag.
2. Skips work if the tag, the PRs' heads and `mine/features` haven't changed since the last build.
3. Creates `mine/build` from the tag, applies each PR's diff (PRs already merged into the tag are skipped), then merges `mine/features`.
4. `vp i`, `vp run typecheck`, then `vp run dist:desktop:dmg:arm64` with the nightly's version number (so connected servers stay compatible).
5. Stages the app. If T3 Code is closed it installs right away; if it's open you're asked whether to restart now or later.
6. Pushes `mine/build` to the fork for reference.

The build is installed over `/Applications/T3 Code (Nightly).app`, so it shares your threads, settings and sign-in. The official signed app is kept once at `~/Applications/T3 Code (Nightly) (official backup).app`. Updates still show up in T3 Code's native sidebar Update button, Settings → Updates, and **T3 Code → Check for Updates…** menu (via `app-update.yml` pointing at `pingdotgg/t3code`), while `apps/desktop/src/electron/mineForkUpdater.ts` routes Download and Restart to `.mine/rebuild.sh` so updates rebuild your fork instead of overwriting it with the official app.

## Everyday use

- Add or remove a PR: edit `prs.txt` on `mine/features`, commit, push, then `.mine/rebuild.sh`.
- Add a feature: work on `mine/features` (use a separate worktree; the main checkout is reset by every rebuild), push, then rebuild.
- Force a rebuild: `.mine/rebuild.sh --force`.
- Logs: `~/Library/Logs/t3code-mine/`. Last failure: `~/Library/Application Support/t3code-mine/last-error`.
- Go back to the official app: quit T3 Code, `launchctl bootout gui/$(id -u)/dev.t3code-mine.rebuild`, then copy the backup app back to `/Applications/T3 Code (Nightly).app` (or download the latest nightly).

## When a build fails

A notification tells you which step failed. Usually a PR or `mine/features` conflicts with a new nightly: refresh `mine/features` onto the new tag (`git rebase --onto <new tag> <old tag> mine/features`), or drop or update the PR in `prs.txt`. Until it's fixed you keep running the last good build.
