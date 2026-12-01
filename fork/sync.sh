#!/usr/bin/env bash
# Rebuild the fork's `deploy` branch and start its image build.
#
#   deploy = upstream main + this fork's main (fork-only tooling) + the branches
#            listed in fork/carried-branches, merged in that order.
#
# Steps:
#   1. Fetch upstream (LrGenius/LrGeniusAI) and origin.
#   2. Merge upstream/main into origin/main and push main (a plain merge, so main
#      never needs a force push).
#   3. Build deploy from scratch: main, then each carried branch merged with
#      --no-ff. A branch whose commits upstream already has is skipped, with a
#      note to drop it from the list.
#   4. Push deploy (force: it is generated) when its tree changed, then start
#      fork-image.yml for it, which publishes
#      ghcr.io/<owner>/lrgeniusai:sha-<commit>-aarch64 and the plugin artifact.
#
# All merging happens in a temporary worktree, so the checkout you run it from
# is not touched. On a conflict the worktree is kept and its path printed.
#
#   fork/sync.sh               everything
#   fork/sync.sh --dry-run     merge locally, push and build nothing
#   fork/sync.sh --no-build    push, but don't start the image build
#   fork/sync.sh --base REF    start from REF instead of origin/main (to try a
#                              change to this tooling before it is merged; implies --dry-run)
set -euo pipefail

UPSTREAM_URL=https://github.com/LrGenius/LrGeniusAI.git
DRY_RUN=0
BUILD=1
BASE=origin/main
while (( $# )); do
  case "$1" in
    --dry-run) DRY_RUN=1; BUILD=0 ;;
    --no-build) BUILD=0 ;;
    --base) BASE=${2:?--base needs a ref}; DRY_RUN=1; BUILD=0; shift ;;
    *) echo "usage: fork/sync.sh [--dry-run] [--no-build] [--base REF]" >&2; exit 2 ;;
  esac
  shift
done

repo=$(git rev-parse --show-toplevel)
cd "$repo"
git remote get-url upstream >/dev/null 2>&1 || git remote add upstream "$UPSTREAM_URL"
git fetch -q upstream main
git fetch -q --prune origin

list=$(git show "$BASE:fork/carried-branches" 2>/dev/null) || {
  echo "sync: $BASE has no fork/carried-branches" >&2; exit 1; }
carried=()
while read -r line; do
  line=${line%%#*}; line=${line//[[:space:]]/}
  [[ -n "$line" ]] && carried+=("$line")
done <<<"$list"

wt=$(mktemp -d "${TMPDIR:-/tmp}/lrgenius-sync.XXXXXX")
cleanup() { git -C "$repo" worktree remove --force "$wt" >/dev/null 2>&1 || true; }
conflict() {
  trap - EXIT
  echo "sync: $1 does not merge cleanly. Resolve it in $wt (or rebase the branch" >&2
  echo "      onto upstream/main and push it), then run fork/sync.sh again." >&2
  echo "      Remove the worktree afterwards: git worktree remove --force $wt" >&2
  exit 1
}
trap cleanup EXIT
git worktree add -q --detach "$wt" "$BASE"
cd "$wt"

# 2. main follows upstream.
behind=$(git rev-list --count HEAD..upstream/main)
if (( behind > 0 )); then
  git merge -q --no-edit -m "Merge upstream main into the fork" upstream/main || conflict "upstream/main into main"
  echo "sync: main takes $behind new upstream commit(s)"
  if (( DRY_RUN )); then echo "sync: (dry run) main not pushed"; else git push -q origin HEAD:refs/heads/main; fi
else
  echo "sync: main is up to date with upstream"
fi
main_commit=$(git rev-parse HEAD)

# 3. deploy = main + carried branches.
for b in "${carried[@]}"; do
  if ! git rev-parse -q --verify "origin/$b^{commit}" >/dev/null; then
    echo "sync: carried branch $b is not on origin; skipping it" >&2; continue
  fi
  if ! git cherry upstream/main "origin/$b" | grep -q '^+'; then
    echo "sync: $b looks merged upstream; skipping it. Remove it from fork/carried-branches."
    continue
  fi
  git merge -q --no-ff --no-edit -m "Carry $b" "origin/$b" || conflict "$b"
  echo "sync: carried $b ($(git rev-list --count "$main_commit..origin/$b") commit(s))"
done

if git rev-parse -q --verify origin/deploy >/dev/null &&
   [[ "$(git rev-parse "HEAD^{tree}")" == "$(git rev-parse "origin/deploy^{tree}")" ]]; then
  echo "sync: deploy is unchanged ($(git rev-parse --short=7 origin/deploy)); nothing to build"
  exit 0
fi

sha=$(git rev-parse HEAD | cut -c1-7)
if (( DRY_RUN )); then
  echo "sync: (dry run) deploy would be $sha; nothing pushed"
  exit 0
fi
git push -q --force origin HEAD:refs/heads/deploy
echo "sync: deploy is now $sha"

if (( BUILD )); then
  owner_repo=$(git remote get-url origin | sed -E 's#^(git@github.com:|https://github.com/)##; s#\.git$##')
  gh workflow run fork-image.yml -R "$owner_repo" -f ref=deploy
  echo "sync: image build started. Watch it: gh run watch -R $owner_repo \$(gh run list -R $owner_repo -w fork-image.yml -L1 --json databaseId -q '.[0].databaseId')"
  echo "      When it's done, on the Lightroom Mac: lrgenius update"
fi
