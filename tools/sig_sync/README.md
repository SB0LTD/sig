# Upstream sync

The `sig-sync` workflow brings upstream Zig's commits into the branch
`sig-sync/upstream`, one commit each, with upstream's author and message. It
never writes to master and never starts a release.

| File | What it does |
|---|---|
| `fetch_upstream.sh` | Asks Codeberg for upstream's newest commits and gets the newest one that GitHub has, with its history, from there |
| `review_branch.sh` | Goes on with the review branch, or starts again from master when master is as far |
| `integrate.py` | Merges the waiting commits, in Sig's names |
| `deleted_paths.txt` | The upstream files that Sig deleted on purpose |
| `manifest.json` | The last upstream commit that is in this tree |
| `test_integrate.py` | Tests of both, on made-up histories |

With the manifest, `integrate.py` updates the sync badge and status table in the
repository's README. They reach master when the review branch is merged.

## Reviewing

Open a pull request from `sig-sync/upstream` to master yourself: checks do not
run on a pull request that a workflow opens. The code merged without a conflict,
which does not mean that it compiles, so wait for the checks. Use a merge commit.
The next sync starts again from master, also when the commits reached it through
another branch.

Whether the bootstrap compiler has to be rebuilt, and when to release, is decided
after the merge.

## Files that Sig deleted

LLVM, Clang, LLD and the CMake build are gone from Sig, and upstream keeps
changing them. A path in `deleted_paths.txt` stays deleted: changes to it and new
files below it are left out, and the run prints `stays deleted: <path>`. When you
delete an upstream file for good, add it there in the same commit. A file that
upstream moves out of such a path stops the sync: a person decides whether Sig
needs it.

## Settling a conflict

The workflow stops before a commit that changes the same lines as Sig did, and
stays red. To see how many such commits are waiting, add `--survey` below.

```bash
git fetch origin sig-sync/upstream && git switch sig-sync/upstream
# If the branch does not exist yet: git switch -c sig-sync/upstream origin/master
manifest=tools/sig_sync/manifest.json
bash tools/sig_sync/fetch_upstream.sh \
  "$(jq -r .last_integrated_commit $manifest)" "$(jq -r .last_integration_timestamp $manifest)"
python3 tools/sig_sync/integrate.py --open
```

The files with a conflict have the usual markers. Settle them, then:

```bash
git add <files> && git commit
python3 tools/sig_sync/integrate.py --open   # on to the next one
git push origin sig-sync/upstream
```
