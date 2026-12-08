#!/usr/bin/env bash
#
# One-off migration: drop every Git LFS object from the history of this repo
# while keeping its commits, tags and GitHub Releases.
#
#   ./scripts/rewrite-history.sh            # rewrite + verify locally (no push)
#   ./scripts/rewrite-history.sh --push     # rewrite + force-push branches/tags
#
# Why this works:
#   - public/ is generated from the pinned upstream releases and no longer
#     committed, so removing it from history removes every LFS pointer.
#   - Tag names are derived from the bytes of .craft-versions, not from the
#     commit SHA, so tag names (and therefore release URLs) are unchanged.
#   - Tags are force-updated (not deleted/recreated) so GitHub keeps the
#     release attached to each tag name.
#
# Commit SHAs DO change. Stars, watchers, forks, issues and release notes are
# untouched. Run this only after the new layout (no public/, assets/ committed,
# .gitattributes removed) has been committed to the branch.
#
set -Eeuo pipefail

ROOT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

PUSH=false
for arg in "$@"; do
  case "$arg" in
    --push) PUSH=true ;;
    -h|--help) sed -n '2,22p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "error: unknown option: $arg" >&2; exit 1 ;;
  esac
done

log()  { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33mwarning:\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31merror:\033[0m %s\n' "$*" >&2; exit 1; }

command -v git >/dev/null 2>&1 || die "git is required"

FILTER_REPO="$(command -v git-filter-repo || true)"
if [[ -z "$FILTER_REPO" && -x "$HOME/.local/bin/git-filter-repo" ]]; then
  FILTER_REPO="$HOME/.local/bin/git-filter-repo"
fi
if [[ -z "$FILTER_REPO" ]]; then
  die "git-filter-repo is required:
    python3 -m pip install --user git-filter-repo
  or download https://raw.githubusercontent.com/newren/git-filter-repo/main/git-filter-repo
  into ~/.local/bin and make it executable."
fi

git rev-parse --is-inside-work-tree >/dev/null 2>&1 || die "$ROOT_DIR is not a git repository"
BRANCH="$(git symbolic-ref --quiet --short HEAD)" || die "HEAD is detached; check out a branch"
REMOTE_URL="$(git remote get-url origin 2>/dev/null || true)"
[[ -n "$REMOTE_URL" ]] || die "no 'origin' remote configured"

if ! git diff --quiet || ! git diff --cached --quiet; then
  die "working tree has uncommitted tracked changes; commit them first"
fi
if [[ -n "$(git status --porcelain --untracked-files=normal | grep '^??' || true)" ]]; then
  warn "untracked files present; they are ignored by the rewrite but will stay in your worktree"
fi

if git remote get-url --push origin >/dev/null 2>&1; then
  PUSH_URL="$(git remote get-url --push origin)"
else
  PUSH_URL="$REMOTE_URL"
fi

STAMP="$(date -u '+%Y%m%dT%H%M%SZ')"
WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/craft-rewrite.XXXXXX")"
BUNDLE="$ROOT_DIR/../deploy-usecraftapps-backup-$STAMP.bundle"
trap 'rm -rf "$WORK_DIR"' EXIT

log "Backing up every ref to $BUNDLE"
git bundle create "$BUNDLE" --all

log "Cloning history (bare) into $WORK_DIR"
git clone --bare --no-local "$ROOT_DIR" "$WORK_DIR/old.git"
git init --bare -q "$WORK_DIR/new.git"

log "Rewriting history: removing public/ and .gitattributes (LFS) from all commits"
"$FILTER_REPO" \
  --source "$WORK_DIR/old.git" \
  --target "$WORK_DIR/new.git" \
  --invert-paths \
  --path public/ \
  --path .gitattributes \
  --prune-empty=never \
  --force >/dev/null

git -C "$WORK_DIR/new.git" symbolic-ref HEAD "refs/heads/$BRANCH"

log "Verifying the rewritten history"
[[ "$(git -C "$WORK_DIR/new.git" rev-list --count "$BRANCH")" -gt 0 ]] || die "rewritten branch is empty"
[[ -z "$(git -C "$WORK_DIR/new.git" ls-tree -r --name-only "$BRANCH" -- public/ .gitattributes)" ]] \
  || die "public/ or .gitattributes still present in rewritten HEAD"
if git -C "$WORK_DIR/new.git" rev-list --objects --all \
    | awk '{print $2}' | grep -qE '^public/|^\.gitattributes$|\.wasm$|\.part-'; then
  die "rewritten history still references public/, .gitattributes or wasm blobs"
fi
git -C "$WORK_DIR/new.git" cat-file -e "$BRANCH:.craft-versions" 2>/dev/null \
  || die ".craft-versions missing from rewritten HEAD"

OLD_COMMITS="$(git rev-list --count --all)"
NEW_COMMITS="$(git -C "$WORK_DIR/new.git" rev-list --count --all)"
OLD_TAGS="$(git tag | wc -l | tr -d ' ')"
NEW_TAGS="$(git -C "$WORK_DIR/new.git" tag | wc -l | tr -d ' ')"
diff <(git tag | sort) <(git -C "$WORK_DIR/new.git" tag | sort) >/dev/null \
  || die "tag names changed; aborting"

printf '\n  commits: %s -> %s\n  tags:    %s -> %s\n  size:    %s -> %s\n\n' \
  "$OLD_COMMITS" "$NEW_COMMITS" "$OLD_TAGS" "$NEW_TAGS" \
  "$(du -sh "$ROOT_DIR/.git" | cut -f1)" "$(du -sh "$WORK_DIR/new.git" | cut -f1)"

if ! $PUSH; then
  log "Dry run complete; nothing was pushed."
  cat <<EOF

Before pushing all tags, sanity-check release retention with a single tag:

  git push --force origin refs/tags/<some-old-tag>:refs/tags/<some-old-tag>

and confirm on GitHub that the release for that tag is still published with
its notes. Then publish everything with:

  $0 --push

Disable GitHub Actions first (Settings -> Actions -> Disable) so the 27 tag
force-updates do not start 27 Docker builds; re-enable it afterwards.

Then run, in this checkout:

  git fetch --prune --force origin
  git fetch --tags --force
  git reset --hard origin/$BRANCH
  git lfs uninstall --local || true
  git lfs prune --force || true
  rm -rf .git/lfs
  git reflog expire --expire=now --all
  git gc --prune=now --aggressive

Finally open a GitHub Support request asking to garbage-collect the
unreferenced Git LFS objects for this repository (storage only drops after
GitHub GCs them; regular git pushes are not affected meanwhile).

EOF
  exit 0
fi

log "Pushing rewritten branch and force-updating tags to $PUSH_URL"
warn "make sure GitHub Actions is disabled for this repository before this push;"
warn "force-updating 27 tags would otherwise start 27 Docker builds."
warn "if you have not already, verify one tag's release survived a force-update."
git -C "$WORK_DIR/new.git" remote add origin "$PUSH_URL"
git -C "$WORK_DIR/new.git" push --force origin \
  "refs/heads/*:refs/heads/*" \
  "refs/tags/*:refs/tags/*"

log "Pushed. GitHub Releases stay attached to the (force-updated) tag names."
cat <<EOF

IMPORTANT: force-updating tags triggers the tag workflows. If you did not
disable GitHub Actions first, the Docker workflow may have started for every
tag. Disable Actions before pushing tags, or cancel the extra runs.

Now update this local checkout and purge local LFS objects:

  git fetch --prune --force origin
  git fetch --tags --force
  git reset --hard origin/$BRANCH
  git lfs uninstall --local || true
  git lfs prune --force || true
  rm -rf .git/lfs
  git reflog expire --expire=now --all
  git gc --prune=now --aggressive

Backup bundle: $BUNDLE
EOF
