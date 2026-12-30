#!/usr/bin/env bash
# Decide where the next sync starts. Prints what it decided and, when the review branch goes on,
# checks it out.
#
#   review_branch.sh <review branch>
#
# Needs a checkout of master and upstream's history from master's last integrated commit on
# (fetch_upstream.sh). The review branch goes on only if it is further along than master. Otherwise
# master has its commits already, through this branch or another one, and the sync starts from master.
set -euo pipefail

branch="$1"
manifest=tools/sig_sync/manifest.json
upstream=refs/remotes/upstream/master

on_master="$(jq -er .last_integrated_commit "$manifest")"
found=0
git ls-remote --exit-code --heads origin "refs/heads/$branch" >/dev/null || found=$?
if [ "$found" != 0 ] && [ "$found" != 2 ]; then exit "$found"; fi # 2: there is none
if [ "$found" = 2 ]; then
  echo "No review branch: starting from master at upstream $on_master"
  exit 0
fi
git fetch --quiet --depth=1 origin "+refs/heads/$branch:refs/remotes/origin/$branch"
on_branch="$(git show "refs/remotes/origin/$branch:$manifest" | jq -er .last_integrated_commit)"
waiting="$(git rev-list --first-parent "$upstream" "^$on_master")"
if grep -qx "$on_branch" <<<"$waiting"; then
  echo "Continuing the review branch at upstream $on_branch"
  git switch --quiet --detach "refs/remotes/origin/$branch"
else
  echo "Master is at upstream $on_master, the review branch no further ($on_branch): starting again from master"
fi
