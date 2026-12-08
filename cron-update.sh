#!/usr/bin/env bash
#
# Cron-friendly updater:
#   1. pulls the latest commit from origin
#   2. refreshes the pinned upstream release tags (.craft-versions/.craft-refs)
#   3. commits, tags and pushes only when a pinned release actually changed
#
# No large binaries are stored in git; public/ is generated at build time.
#
# Intended for a crontab entry such as:
#   0 4 * * * /home/yli/deploy-photocraftweb/cron-update.sh >> /home/yli/photocraft-update.log 2>&1
#
# The repository must have an "origin" remote and a configured git identity.

set -Eeuo pipefail

ROOT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
cd "$ROOT_DIR"

log() { printf '%s %s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "$*"; }
die() { printf '%s ERROR: %s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "$*" >&2; exit 1; }

# Avoid overlapping runs if a download is slow.
if command -v flock >/dev/null 2>&1; then
  exec 9>"${TMPDIR:-/tmp}/photocraft-cron-update.lock"
  if ! flock -n 9; then
    log "Another update is already running; exiting."
    exit 0
  fi
fi

git rev-parse --is-inside-work-tree >/dev/null 2>&1 || die "$ROOT_DIR is not a git repository"
git config user.name >/dev/null 2>&1 || die "git user.name is not configured"
git config user.email >/dev/null 2>&1 || die "git user.email is not configured"
git remote get-url origin >/dev/null 2>&1 || die "git remote 'origin' is not configured"
[[ -x "$ROOT_DIR/update-crafts.sh" ]] || die "update-crafts.sh is missing or not executable"

BRANCH="$(git symbolic-ref --quiet --short HEAD)" || die "HEAD is detached; check out a branch"
[[ -n "$BRANCH" ]] || die "could not determine the current branch"

if [[ -n "$(git status --porcelain --untracked-files=no)" ]]; then
  die "working tree has uncommitted tracked changes; refusing to update"
fi

log "Fetching origin/$BRANCH"
if git ls-remote --exit-code --heads origin "$BRANCH" >/dev/null 2>&1; then
  git fetch --prune origin "$BRANCH"
  git pull --ff-only origin "$BRANCH"
else
  log "origin/$BRANCH does not exist yet; skipping pull"
fi

log "Checking for new Craft releases"
"$ROOT_DIR/update-crafts.sh" --update

# update-crafts.sh --update commits and tags internally when a pin changed.
# This fallback stages any leftover metadata (e.g. a new app in crafts.txt) and
# makes sure a commit/tag that failed to push is retried here.
if [[ -n "$(git status --porcelain --untracked-files=no)" ]]; then
  git add -A -- .craft-versions .craft-refs crafts.txt assets
  if ! git diff --cached --quiet; then
    log "Committing Craft apps update"
    git commit -m "Update Craft apps web"
  fi
fi

if git rev-parse --verify --quiet "origin/$BRANCH" >/dev/null \
   && [[ -z "$(git rev-list "origin/$BRANCH..HEAD")" ]]; then
  log "Already up to date; nothing to push."
  exit 0
fi

log "Pushing to origin/$BRANCH (including tags)"
if ! git push --follow-tags origin "$BRANCH"; then
  log "Push rejected; rebasing on origin/$BRANCH and retrying once"
  git pull --rebase origin "$BRANCH"
  git push --follow-tags origin "$BRANCH"
fi

log "Update complete: Craft apps pushed to origin/$BRANCH"
