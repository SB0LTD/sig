#!/usr/bin/env python3
"""Integrate upstream Zig commits into the Sig tree, one commit at a time.

Sig keeps upstream's files under its own names (`x.zig` is `x.sig`,
`lib/std/zig/` is `lib/std/sig/`) and spells many identifiers its own way
(`std.zig.` is `std.sig.`). A plain cherry-pick sees all of that as conflicts,
and settling such a conflict by taking upstream's file throws Sig's own changes
away. This tool works per file instead:

  1. the upstream path is mapped to Sig's path;
  2. upstream's file before and after the commit is rewritten in the spelling
     Sig's file already uses, learned from the lines that differ in naming only;
  3. the three versions are merged.

A merge that is clean is committed with upstream's author and message. A real
conflict is never guessed at: the tool stops before that commit, with every
earlier commit in place, and reports the files (exit code 4).

Files that Sig deleted on purpose are listed in deleted_paths.txt and stay
deleted, whatever upstream does to them.

  integrate.py [--upstream REF] [--limit N] [--report FILE] [--open | --survey]

It commits on the current branch, needs a clean checkout and records its
position in tools/sig_sync/manifest.json. Upstream's history from there on must
be complete (fetch_upstream.sh).

  --open    also puts the commit it stopped at in the checkout, uncommitted,
            with conflict markers. Settle them, `git add` and `git commit`, and
            the next run goes on after it.
  --survey  changes nothing. It goes on after a conflict, with upstream's side
            of the conflicting lines, to estimate how many commits need a person.
"""
import argparse
import collections
import fnmatch
import json
import os
import re
import subprocess
import sys
import tempfile
import time

MANIFEST = "tools/sig_sync/manifest.json"
README = "README.md"
DELETED = "tools/sig_sync/deleted_paths.txt"

# Never merged: build.sig replaces upstream's build file, and the README is Sig's.
SKIP = {"build.zig", "README.md"}
# On a real conflict Sig's version stays.
OWNED = {
    "CHANGELOG.md", "build.sig", "build_wasm.sig", ".gitignore",
    "bootstrap.ps1", "stage1/config.sig.in",
    "stage1/zig1.wasm",  # generated from Sig's own source (regen-zig1-wasm.yaml)
}
OWNED_DIRS = (
    "lib/sig/", "lib/init/", "tools/sig_sync/", "tools/sig_sync_watcher/",
    "tools/setup-sig/", "tools/upstream-watcher/", ".github/",
)

WORD = re.compile(r"\w+|\W")
GENERIC = ((re.compile(r'\.zig"'), '.sig"'), (re.compile(r"\bstd\.(?:zig|Sig)\b"), "std.sig"))


def git(*args, data=None, ok=(0,)):
    run = subprocess.run(["git", *args], input=data, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    if run.returncode not in ok:
        sys.exit("git %s: exit %d\n%s" % (" ".join(args), run.returncode, run.stderr.decode("utf-8", "replace")))
    return run.stdout


def text(data):
    return data.decode("latin-1")


class Blobs:
    """Reads objects through one `git cat-file --batch`."""

    def __init__(self):
        self.proc = subprocess.Popen(["git", "cat-file", "--batch"], stdin=subprocess.PIPE, stdout=subprocess.PIPE)

    def read(self, name):
        self.proc.stdin.write(name.encode() + b"\n")
        self.proc.stdin.flush()
        head = self.proc.stdout.readline().split()
        if len(head) != 3:
            sys.exit("missing object " + name)
        data = self.proc.stdout.read(int(head[2]))
        self.proc.stdout.read(1)
        return data


def key(line):
    return line.lower().replace("zig", "sig")


def split(s):
    return s.split("\n")


def aligned(a, b, tmp):
    """Pairs (i, j) of equal lines of two lists, as git's diff matches them."""
    paths = []
    for name, lines in (("a", a), ("b", b)):
        path = os.path.join(tmp, name)
        with open(path, "wb") as f:
            f.write("".join(line + "\n" for line in lines).encode("latin-1"))
        paths.append(path)
    out = text(git("diff", "--no-index", "--no-ext-diff", "--no-textconv", "--text", "-U0", *paths, ok=(0, 1)))
    pairs, i, j = [], 0, 0
    for m in re.finditer(r"^@@ -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@", out, re.M):
        a0, an, b0, bn = int(m[1]), int(m[2] or 1), int(m[3]), int(m[4] or 1)
        stop = a0 - 1 if an else a0
        while i < stop:
            pairs.append((i, j))
            i, j = i + 1, j + 1
        i, j = i + an, (b0 - 1 if bn else b0) + bn
    while i < len(a) and j < len(b):
        pairs.append((i, j))
        i, j = i + 1, j + 1
    return pairs


class Names:
    """Sig's spelling of upstream's words, with and without the words before."""

    def __init__(self):
        self.seen = collections.defaultdict(collections.Counter)

    @staticmethod
    def words(line):
        parts = WORD.findall(line)
        for n, part in enumerate(parts):
            if "zig" in part.lower():
                yield n, part, "".join(parts[max(0, n - 2):n]), parts

    def learn(self, theirs, ours):
        ours_parts = WORD.findall(ours)
        for n, part, before, parts in self.words(theirs):
            if len(parts) != len(ours_parts):
                return
            self.seen[(key(before), part)][ours_parts[n]] += 1
            self.seen[(None, part)][ours_parts[n]] += 1

    def find(self, before, part):
        for k in ((key(before), part), (None, part)):
            if k in self.seen:
                return self.seen[k].most_common(1)[0][0]
        return None

    def rewrite(self, line, more):
        if "zig" not in line.lower():
            return line
        parts = WORD.findall(line)
        for n, part, before, _ in self.words(line):
            parts[n] = self.find(before, part) or more.find(before, part) or part
        line = "".join(parts)
        for pattern, to in GENERIC:
            line = pattern.sub(to, line)
        return line


def merge(base, ours, theirs, everywhere, tmp, side=None):
    """Merges upstream's change into Sig's file. Returns (text, conflicts)."""
    base, ours_lines, theirs = split(base), split(ours), split(theirs)
    names = Names()
    sig_base = list(base)
    for i, j in aligned([key(x) for x in base], [key(x) for x in ours_lines], tmp):
        names.learn(base[i], ours_lines[j])
        everywhere.learn(base[i], ours_lines[j])
        sig_base[i] = ours_lines[j]
    kept = dict((j, i) for i, j in aligned(base, theirs, tmp))
    sig_theirs = [sig_base[kept[j]] if j in kept else names.rewrite(line, everywhere) for j, line in enumerate(theirs)]
    paths = []
    for name, content in (("ours", ours), ("base", "\n".join(sig_base)), ("theirs", "\n".join(sig_theirs))):
        path = os.path.join(tmp, name)
        with open(path, "wb") as f:
            f.write(content.encode("latin-1"))
        paths.append(path)
    args = ["git", "merge-file", "-p", "--diff3", "-L", "sig", "-L", "base", "-L", "upstream"] + ([side] if side else [])
    run = subprocess.run(args + paths, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    if run.returncode > 127:
        sys.exit("git merge-file: " + run.stderr.decode("utf-8", "replace"))
    return text(run.stdout), run.returncode


def sig_path(path, tree):
    if path.startswith("lib/std/zig/"):
        path = "lib/std/sig/" + path[len("lib/std/zig/"):]
    elif path == "lib/std/zig.zig":
        return "lib/std/sig.sig"
    if path.endswith(".zig"):
        return path[:-4] + ".sig"
    if path.endswith("build.zig.zon"):
        renamed = path[:-len("build.zig.zon")] + "build.sig.zon"
        if renamed in tree and path not in tree:
            return renamed
    return path


def owned(path):
    return path in OWNED or path.startswith(OWNED_DIRS)


def deleted_paths(tree):
    """The patterns of the paths that Sig deleted on purpose, from the commit
    that is checked out."""
    if DELETED not in tree:
        return []
    lines = [line.strip() for line in text(git("cat-file", "blob", tree[DELETED][1])).splitlines()]
    return [line + "*" if line.endswith("/") else line for line in lines if line and not line.startswith("#")]


def integrate(commit, tree, blobs, everywhere, tmp, side=None, partial=False, deleted=()):
    """Returns ({path: (mode, blob) or None}, notes, conflicts) for one commit.

    `deleted` are the patterns of deleted_paths().

    With `partial`, conflicting files are written too: with markers, or with the
    lines of `side` ("--theirs").
    """
    raw = text(git("diff-tree", "-r", "-z", "-M", "--no-commit-id", "--raw", "--no-abbrev", commit + "^1", commit))
    fields = raw.split("\0")
    changes, notes, conflicts = {}, [], []
    at = 0

    def current(path):
        return changes[path] if path in changes else tree.get(path)

    def stays_deleted(path):
        return current(path) is None and any(fnmatch.fnmatchcase(path, pattern) for pattern in deleted)

    def write(path, mode, data):
        blob = text(git("hash-object", "-w", "--stdin", data=data.encode("latin-1"))).strip()
        changes[path] = (mode, blob)

    while at < len(fields) and fields[at]:
        old_mode, mode, old, new, status = fields[at][1:].split(" ")
        source = fields[at + 1]
        target = source
        at += 2
        if status[0] in "RC":
            target = fields[at]
            at += 1
        if source in SKIP or target in SKIP:
            notes.append("skipped " + target)
            continue
        if mode == "160000":
            conflicts.append((target, "submodule"))
            continue
        path, before = sig_path(target, tree), sig_path(source, tree)
        if stays_deleted(path):
            if status[0] != "R" or stays_deleted(before):
                notes.append("stays deleted: " + path)
                continue
            # Moved to where Sig keeps nothing: gone from where it was, as if deleted.
            notes.append("stays deleted: %s, moved from %s" % (path, before))
            status, path = "D", before
        elif status[0] == "R" and stays_deleted(before):
            # Upstream uses the code elsewhere now, and Sig may need it there.
            conflicts.append((path, "moved from %s, which Sig deleted" % before))
            if partial:
                changes[path] = (mode, new)
            continue
        have = current(before if status[0] in "RCMTD" else path)

        if status[0] == "A":
            theirs = text(blobs.read(new))
            if "\0" not in theirs:
                theirs = "\n".join(everywhere.rewrite(line, everywhere) for line in split(theirs))
            if have is None:
                if "\0" in theirs:
                    changes[path] = (mode, new)
                else:
                    write(path, mode, theirs)
            elif text(blobs.read(have[1])) != theirs:
                if owned(path):
                    notes.append("kept Sig's " + path)
                else:
                    conflicts.append((path, "added on both sides"))
            continue

        if have is None:
            notes.append("not in Sig: " + before)
            continue
        base, ours = text(blobs.read(old)), text(blobs.read(have[1]))
        if status[0] == "D":
            if key(ours) == key(base):
                changes[path] = None
            elif owned(path):
                notes.append("kept Sig's " + path)
            else:
                conflicts.append((path, "deleted upstream, changed in Sig"))
                if side:
                    changes[path] = None
            continue
        if status[0] == "R":
            changes[before] = None
        # Sig's mode stays unless upstream changed it.
        new_mode = mode if mode != old_mode else have[0]
        if ours == base:
            theirs = text(blobs.read(new))
            if "\0" not in theirs and "zig" in theirs.lower():
                merged, _ = merge(base, ours, theirs, everywhere, tmp)
                write(path, new_mode, merged)
            else:
                changes[path] = (new_mode, new)
            continue
        theirs = text(blobs.read(new))
        if "\0" in ours or "\0" in base or "\0" in theirs:
            if owned(path):
                notes.append("kept Sig's " + path)
            else:
                conflicts.append((path, "binary, changed on both sides"))
            continue
        merged, count = merge(base, ours, theirs, everywhere, tmp)
        if count == 0:
            write(path, new_mode, merged)
        elif owned(path):
            changes.pop(before, None)
            notes.append("kept Sig's " + path)
        else:
            conflicts.append((path, "%d conflicting place%s" % (count, "" if count == 1 else "s")))
            if partial:
                if side:
                    merged, _ = merge(base, ours, theirs, everywhere, tmp, side=side)
                write(path, new_mode, merged)
    return changes, notes, conflicts


def stage_index(changes):
    lines = []
    for path, entry in changes.items():
        lines.append("0 %s\t%s\0" % ("0" * 40, path) if entry is None else "%s %s\t%s\0" % (entry[0], entry[1], path))
    git("update-index", "-z", "--index-info", data="".join(sorted(lines)).encode("latin-1"))


def stage(changes):
    """Puts the changes in the index and the checkout."""
    stage_index(changes)
    for path, entry in changes.items():
        if entry is None:
            if os.path.exists(path):
                os.unlink(path)
        else:
            git("checkout-index", "--force", "--", path)


def commit_tree(changes, commit, head):
    stage_index(changes)
    tree = text(git("write-tree")).strip()
    if tree == text(git("rev-parse", head + "^{tree}")).strip():
        return head
    info = text(git("log", "-1", "--format=%an%x00%ae%x00%aI%x00%B", commit)).split("\0")
    env = dict(os.environ, GIT_AUTHOR_NAME=info[0].encode("latin-1").decode("utf-8", "replace"), GIT_AUTHOR_EMAIL=info[1], GIT_AUTHOR_DATE=info[2])
    message = info[3].rstrip("\n") + "\n\n(cherry picked from commit %s)\n" % commit
    run = subprocess.run(["git", "commit-tree", tree, "-p", head, "-F", "-"], input=message.encode("latin-1"), stdout=subprocess.PIPE, env=env, check=True)
    return text(run.stdout).strip()


def rewrite(path, change):
    """Stages `path` with `change(text)` as its text. A missing file is left alone."""
    try:
        with open(path, encoding="utf-8", newline="") as f:
            before = f.read()
    except FileNotFoundError:
        return
    after = change(before)
    if after != before:
        with open(path, "w", encoding="utf-8", newline="") as f:
            f.write(after)
        git("add", path)


VERSION_LINE = re.compile(r"^const zig_version: std\.SemanticVersion = \.\{ \.major = (\d+), \.minor = (\d+), \.patch = (\d+) \};", re.M)


def update_language_version(commit):
    """Copies the version of the Zig language from upstream's build file to Sig's,
    which is its own file and not merged. Returns it, or None."""
    shown = subprocess.run(["git", "show", commit + ":build.zig"], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
    line = VERSION_LINE.search(shown.stdout.decode("utf-8", "replace"))
    if not line:
        return None
    rewrite("build.sig", lambda text: VERSION_LINE.sub(lambda _: line.group(0), text, count=1))
    return ".".join(line.groups())


def update_readme(manifest, language):
    """Writes the README's badges and the table between its markers."""
    commit = manifest["last_integrated_commit"]
    link = "https://codeberg.org/ziglang/zig/commit/" + commit
    day = lambda seconds: time.strftime("%Y-%m-%d", time.gmtime(seconds))
    synced = day(manifest["last_integration_timestamp"])
    rows = [
        ("Latest upstream commit", "[`%s`](%s) of %s" % (commit[:8], link, day(int(git("show", "-s", "--format=%ct", commit))))),
        ("Last sync", synced),
    ]
    if language:
        rows.append(("Language and `std`", "Zig %s-dev" % language))
    table = "| Upstream Zig | In Sig now |\n|---|---|\n" + "".join("| **%s** | %s |\n" % row for row in rows)

    def change(text):
        text = re.sub(r"(<!-- sig-sync:begin[^\n]*-->\n).*?(<!-- sig-sync:end -->)", lambda m: m.group(1) + "\n" + table + "\n" + m.group(2), text, flags=re.S)
        if language:
            text = re.sub(r"(badge/language-Zig%20)\d+\.\d+\.\d+", lambda m: m.group(1) + language, text)
            text = re.sub(r"(Language base: Zig )\d+\.\d+\.\d+", lambda m: m.group(1) + language, text)
        return re.sub(r"(img\.shields\.io/badge/last%20Zig%20sync-)[0-9-]+?(-[a-z0-9]+\?)", lambda m: m.group(1) + synced.replace("-", "--") + m.group(2), text)

    rewrite(README, change)


def record(commit):
    """Moves the position in the manifest, the README and the language version to
    `commit`, and stages them."""
    with open(MANIFEST, encoding="utf-8") as f:
        manifest = json.load(f)
    manifest["last_integrated_commit"] = commit
    manifest["last_integration_timestamp"] = int(time.time())
    with open(MANIFEST, "w", encoding="utf-8", newline="\n") as f:
        json.dump(manifest, f, indent=2)
        f.write("\n")
    git("add", MANIFEST)
    update_readme(manifest, update_language_version(commit))


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--upstream", default="upstream/master")
    ap.add_argument("--limit", type=int, default=0)
    ap.add_argument("--report")
    how = ap.add_mutually_exclusive_group()
    how.add_argument("--open", action="store_true")
    how.add_argument("--survey", action="store_true")
    args = ap.parse_args()

    if not args.survey and git("status", "--porcelain", "--untracked-files=no"):
        sys.exit("the checkout has uncommitted changes")
    cursor = text(git("rev-parse", json.loads(git("show", "HEAD:" + MANIFEST))["last_integrated_commit"] + "^{commit}")).strip()
    chain = text(git("rev-list", "--first-parent", args.upstream, "^" + cursor)).split()[::-1]
    # Cut-off history makes this list start somewhere else, without an error.
    for commit in chain[:1]:
        parent = text(git("rev-parse", commit + "^1")).strip()
        if parent != cursor:
            sys.exit("upstream's main line from %s is incomplete: it starts at %s, whose parent is %s" % (cursor, commit, parent))
    total = len(chain)
    if args.limit:
        chain = chain[:args.limit]

    index = None
    if args.survey:
        index = tempfile.NamedTemporaryFile(prefix="sig-sync-index", delete=False).name
        os.unlink(index)
        os.environ["GIT_INDEX_FILE"] = index
        git("read-tree", "HEAD")
    tree = {}
    for line in text(git("ls-tree", "-r", "-z", "HEAD")).split("\0"):
        if line:
            meta, path = line.split("\t", 1)
            mode, _, blob = meta.split(" ")
            tree[path] = (mode, blob)
    head = start = text(git("rev-parse", "HEAD")).strip()
    blobs, everywhere, deleted = Blobs(), Names(), deleted_paths(tree)
    done, last, stopped, conflicted, files = 0, cursor, [], 0, collections.Counter()
    with tempfile.TemporaryDirectory() as tmp:
        for n, commit in enumerate(chain, 1):
            subject = git("log", "-1", "--format=%s", commit).decode("utf-8", "replace").strip()
            changes, notes, conflicts = integrate(commit, tree, blobs, everywhere, tmp, "--theirs" if args.survey else None, args.survey, deleted)
            print("[%d/%d] %s %s%s" % (n, total, commit[:10], subject, "  CONFLICT" if conflicts else ""), flush=True)
            for note in notes:
                print("    " + note)
            for path, why in conflicts:
                print("    conflict: %s (%s)" % (path, why))
                files[path] += 1
            if conflicts:
                conflicted += 1
                if not args.survey:
                    stopped = [commit, subject, conflicts]
                    if args.open:
                        opened, _, _ = integrate(commit, tree, blobs, everywhere, tmp, None, True, deleted)
                    break
            if changes:
                head = commit_tree(changes, commit, head)
                for path, entry in changes.items():
                    if entry is None:
                        tree.pop(path, None)
                    else:
                        tree[path] = entry
            done, last = n, commit
    if args.survey:
        os.unlink(index)
        print("survey: %d commits, %d clean, %d with a conflict" % (len(chain), len(chain) - conflicted, conflicted))
        for path, count in files.most_common(40):
            print("  %3d %s" % (count, path))
        print("resulting commit: " + head)
        return 0
    # The index already lacks what upstream deleted. Reset from the first index, or
    # those files stay in the checkout and the workflow's `git add -A` revives them.
    git("read-tree", start)
    git("reset", "--hard", head)
    if last != cursor:
        record(last)
        git("commit", "--quiet", "-m", "sig-sync: up to upstream %s" % last[:10])
    print("integrated %d of %d waiting commits, up to %s" % (done, total, last))
    if args.report:
        with open(args.report, "w", encoding="utf-8", newline="\n") as f:
            f.write("integrated=%d\nwaiting=%d\nlast=%s\n" % (done, total - done, last))
            if stopped:
                f.write("stopped_at=%s\n" % stopped[0])
    if stopped:
        print("stopped before %s %s:" % (stopped[0], stopped[1]))
        for path, why in stopped[2]:
            print("  %s: %s" % (path, why))
        if args.open:
            stage(opened)
            record(stopped[0])
            # Not staged, so a plain `git commit` cannot take the markers along.
            git("reset", "--quiet", "--", *[path for path, _ in stopped[2]])
            print("It is in the checkout. Settle the files above, `git add` them and `git commit`.")
        return 4
    return 0


if __name__ == "__main__":
    sys.exit(main())
