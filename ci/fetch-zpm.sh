#!/usr/bin/env bash
# Puts the pinned zpm (ci/zpm.commit) into DEST: the compiler takes its optimizer and its PDB writer from there.
# Usage: fetch-zpm.sh DEST
set -euo pipefail
dest="$1"
commit="$(tr -d ' \r\n' < "$(dirname "${BASH_SOURCE[0]}")/zpm.commit")"
[[ "$commit" =~ ^[0-9a-f]{40}$ ]] || { echo "ci/zpm.commit is not a commit" >&2; exit 1; }
if [ "$(git -C "$dest" rev-parse HEAD 2>/dev/null || true)" != "$commit" ] || [ ! -f "$dest/src/opt/opt.sig" ] || [ ! -f "$dest/src/pdb/pdb.sig" ] || [ ! -f "$dest/src/cxx/cxx.sig" ]; then
  mkdir -p "$dest"
  git -C "$dest" init -q
  # Little more than the packages the compiler uses; a commit's name also proves its content.
  git -C "$dest" fetch -q --depth 1 --filter=blob:none https://github.com/SB0LTD/zpm.git "$commit"
  git -C "$dest" config remote.origin.url https://github.com/SB0LTD/zpm.git
  git -C "$dest" config remote.origin.promisor true
  git -C "$dest" config remote.origin.partialclonefilter blob:none
  git -C "$dest" sparse-checkout set --cone src/opt src/archive src/pdb src/assembler src/cxx
  git -C "$dest" -c advice.detachedHead=false checkout -q "$commit"
fi
test -f "$dest/src/opt/opt.sig"
test -f "$dest/src/pdb/pdb.sig"
test -f "$dest/src/cxx/cxx.sig"
