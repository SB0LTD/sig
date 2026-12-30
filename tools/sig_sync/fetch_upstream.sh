#!/usr/bin/env bash
# Fetch upstream Zig's main line from the last integrated commit on, into
# refs/remotes/upstream/master.
#
#   fetch_upstream.sh <last integrated commit> <its unix time>
#
# Codeberg's git service answers from a CI runner with HTTP 504 or stalls, whatever the number of
# retries, but its web API works. So Codeberg, the canonical repository, only names its newest commits,
# and GitHub sends it: for a commit named by its hash it looks in every copy of Zig there, and the hash
# proves the content. The branch of Zig's own mirror on GitHub ended on 2026-12-09, with a commit that
# is not upstream's. It is only the start for Codeberg's git service, should GitHub not have the commit.
# A commit takes a while to appear in some copy on GitHub: then the newest one before it that GitHub
# has will do, and the rest waits for the next run.
#
# The history is cut by date. A date can cut upstream's main line in the middle
# without an error, so the line is followed back to the last integrated commit,
# and the window is widened until it gets there.
set -euo pipefail

cursor="$1"
cursor_time="$2"
mirror="${SIG_SYNC_MIRROR:-https://github.com/ziglang/zig.git}"
canonical="${SIG_SYNC_UPSTREAM:-https://codeberg.org/ziglang/zig.git}"
# Empty: do not ask.
api="${SIG_SYNC_API-https://codeberg.org/api/v1/repos/ziglang/zig/commits?sha=master&limit=50&stat=false&verification=false&files=false}"
ref=refs/remotes/upstream/master
day=86400

export GIT_TERMINAL_PROMPT=0
net=(-c http.lowSpeedLimit=1000 -c http.lowSpeedTime=60)

retry() {
  local attempt delay=10
  for attempt in 1 2 3 4; do
    "$@" && return 0
    echo "attempt $attempt failed: ${*: -3}" >&2
    [ "$attempt" = 4 ] || sleep "$delay"
    delay=$((delay * 2))
  done
  return 1
}

complete() {
  local first
  git cat-file -e "$cursor^{commit}" 2>/dev/null || return 1
  [ "$(git rev-parse "$1")" = "$cursor" ] && return 0
  first="$(git rev-list --first-parent "$1" "^$cursor" | tail -n 1)"
  [ -n "$first" ] && [ "$(git rev-parse -q --verify "$first^1" || true)" = "$cursor" ]
}

# git cannot always deepen a history cut by date ("error in object: unshallow"),
# so a wider window starts again from the state before the first one.
shallow="$(git rev-parse --git-path shallow)"
first_shallow="$(mktemp)"
trap 'rm -f "$first_shallow"' EXIT
if [ -f "$shallow" ]; then cp "$shallow" "$first_shallow"; fi
restart() {
  git update-ref -d "$ref"
  if [ -s "$first_shallow" ]; then cp "$first_shallow" "$shallow"; else rm -f "$shallow"; fi
}

# The main line, from the newest commit back.
tips=()
if [ -n "$api" ]; then
  names="$(curl -fsS --max-time 60 --retry 3 "$api" | jq -er '
    (map({key: .sha, value: .parents[0].sha}) | from_entries) as $parent
    | .[0].sha | recurse($parent[.] // empty) | select(test("^[0-9a-f]{40}$"))')" || {
    names=
    echo "::warning::$api did not name upstream's newest commits"
  }
  for name in $names; do
    tips+=("$name")
    [ "$name" != "$cursor" ] || break
  done
fi

# Only a commit that GitHub does not have is a reason to take an older one. That answer is final, so
# it is not asked again.
fetch_named() {
  local name errors status
  errors="$(mktemp)"
  for name in ${tips[@]+"${tips[@]}"}; do
    status=0
    git "${net[@]}" fetch --quiet --no-tags "${window[@]}" "$mirror" "+$name:$ref" 2>"$errors" || status=$?
    if [ "$status" != 0 ] && ! grep -q 'not our ref' "$errors"; then
      cat "$errors" >&2
      status=0
      retry git "${net[@]}" fetch --quiet --no-tags "${window[@]}" "$mirror" "+$name:$ref" || status=$?
      [ "$status" = 0 ] || break
    fi
    if [ "$status" = 0 ]; then
      rm -f "$errors"
      return 0
    fi
    echo "::warning::GitHub does not have $name yet"
  done
  rm -f "$errors"
  return 1
}

have=false
canonical_answers=true
for days in 365 0; do
  if [ "$days" = 0 ]; then
    echo "GitHub: complete history"
    window=()
    if [ "$(git rev-parse --is-shallow-repository)" = true ]; then window=(--depth=2147483647); fi
  else
    echo "GitHub: from $days days before the last integrated commit"
    window=(--shallow-since="$((cursor_time - days * day))")
  fi
  if ! fetch_named; then
    tips=()
    retry git "${net[@]}" fetch --quiet --no-tags "${window[@]}" "$mirror" "+master:$ref" || true
    # No date or depth here: the mirror's commits are present, so this is smaller.
    if [ "$canonical_answers" = true ] && git rev-parse -q --verify "$ref" >/dev/null &&
      ! retry git "${net[@]}" fetch --quiet --no-tags "$canonical" "+master:$ref"; then
      canonical_answers=false
      echo "::warning::$canonical did not answer: continuing with its mirror, which is older"
    fi
  fi
  if git rev-parse -q --verify "$ref" >/dev/null && complete "$ref"; then
    have=true
    break
  fi
  [ "$days" = 0 ] || restart
done
if [ "$have" != true ]; then
  echo "::error::Neither $mirror nor $canonical provided upstream's main line from $cursor on" >&2
  exit 1
fi
echo "upstream: $(git log -1 --format='%h, %cs' "$ref"), $(git rev-list --first-parent --count "$ref" "^$cursor") commits waiting"
