#!/usr/bin/env python3
"""Tests of integrate.py, fetch_upstream.sh and review_branch.sh on small made-up histories.

  python3 tools/sig_sync/test_integrate.py
"""
import fnmatch
import json
import os
import shutil
import subprocess
import sys
import tempfile
import time
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import integrate
MANIFEST = "tools/sig_sync/manifest.json"

BASE = """const std = @import("std");
const Ast = std.zig.Ast;
const other = @import("other.zig");

pub fn first() void {
    std.log.info("zig first", .{});
}

pub fn middle() void {}

pub fn last() u32 {
    return 1;
}
"""
SIG = BASE.replace("std.zig.", "std.sig.").replace("other.zig", "other.sig").replace("zig first", "Sig first").replace("fn middle() void {}", "fn middle() void {\n    sigOnly();\n}")


class Case(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.dir = os.path.join(self.tmp.name, "r")
        os.mkdir(self.dir)
        self.git("init", "-q", "-b", "upstream")
        for k, v in (("user.name", "t"), ("user.email", "t@localhost"), ("core.autocrlf", "false"), ("commit.gpgsign", "false")):
            self.git("config", k, v)
        self.commit({"src/a.zig": BASE, "src/other.zig": "// zig\n", "lib/std/zig/Ast.zig": "x\n", "build.zig": "b\n", "README.md": "Zig\n"}, "base")
        self.cursor = self.git("rev-parse", "HEAD")
        self.git("checkout", "-q", "--orphan", "sig")
        self.git("rm", "-rfq", ".")
        self.commit({"src/a.sig": SIG, "src/other.sig": "// sig\n", "lib/std/sig/Ast.sig": "x\n", "README.md": "Sig\n",
                     MANIFEST: json.dumps({"last_integrated_commit": self.cursor, "last_integration_timestamp": 1, "bootstrap_tag": "keep"})}, "sig")
        self.git("checkout", "-q", "upstream")

    def tearDown(self):
        self.tmp.cleanup()

    def git(self, *args, **kw):
        return subprocess.run(["git", *args], cwd=self.dir, check=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE, encoding="utf-8", **kw).stdout.strip()

    def commit(self, files, message):
        for path, content in files.items():
            full = os.path.join(self.dir, path)
            if content is None:
                os.unlink(full)
                continue
            os.makedirs(os.path.dirname(full), exist_ok=True)
            with open(full, "w", newline="\n") as f:
                f.write(content)
        self.git("add", "-A")
        self.git("commit", "-q", "-m", message)

    def run_tool(self, *args, code=0):
        self.git("checkout", "-q", "sig")
        run = subprocess.run([sys.executable, "-B", os.path.join(HERE, "integrate.py"), "--upstream", "upstream", *args], cwd=self.dir, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, encoding="utf-8")
        self.assertEqual(run.returncode, code, run.stdout)
        return run.stdout

    def read(self, path):
        with open(os.path.join(self.dir, path), newline="") as f:
            return f.read()

    def at(self):
        return json.loads(self.git("show", "HEAD:" + MANIFEST))["last_integrated_commit"]

    def test_change_next_to_sig_names_keeps_sig_code(self):
        self.commit({"src/a.zig": BASE.replace("zig first", "zig is first").replace("return 1", "return std.zig.two")}, "change")
        self.run_tool()
        self.assertEqual(self.read("src/a.sig"), SIG.replace("Sig first", "Sig is first").replace("return 1", "return std.sig.two"))
        self.assertEqual(self.at(), self.git("rev-parse", "upstream"))
        self.assertEqual(json.loads(self.read(MANIFEST))["bootstrap_tag"], "keep")

    def test_prose_does_not_name_the_namespace(self):
        # "Zig" is "Sig" in most text, and that habit must not reach `std.zig`.
        names = integrate.Names()
        names.learn("the zig way", "the Sig way")
        self.assertEqual(names.rewrite("    std.zig.fmtChar(c), // zig", integrate.Names()), "    std.sig.fmtChar(c), // Sig")
        self.assertEqual(names.rewrite("const z = std.zig;", integrate.Names()), "const z = std.sig;")

    def test_real_conflict_stops_before_the_commit_and_keeps_the_earlier_one(self):
        self.commit({"src/new.zig": 'const a = @import("a.zig");\n'}, "good")
        good = self.git("rev-parse", "HEAD")
        self.commit({"src/a.zig": BASE.replace("fn middle() void {}", "fn middle() void { upstream(); }")}, "bad")
        self.commit({"src/new.zig": "later\n"}, "after")
        out = self.run_tool(code=4)
        self.assertIn("src/a.sig: 1 conflicting place", out)
        self.assertEqual(self.read("src/new.sig"), 'const a = @import("a.sig");\n')
        self.assertEqual(self.read("src/a.sig"), SIG)
        self.assertEqual(self.at(), good)
        self.assertEqual(self.git("status", "--porcelain"), "")

    def test_open_then_commit_goes_on(self):
        self.commit({"src/a.zig": BASE.replace("fn middle() void {}", "fn middle() void { upstream(); }"), "src/new.zig": "n\n"}, "bad")
        self.commit({"src/new.zig": "later\n"}, "after")
        self.run_tool("--open", code=4)
        self.assertIn("<<<<<<< sig", self.read("src/a.sig"))
        self.assertNotIn("src/a.sig", self.git("diff", "--cached", "--name-only"))
        self.commit({"src/a.sig": SIG.replace("sigOnly();", "sigOnly();\n    upstream();")}, "settled")
        self.run_tool()
        self.assertEqual(self.read("src/new.sig"), "later\n")
        self.assertIn("upstream();", self.read("src/a.sig"))
        self.assertEqual(self.at(), self.git("rev-parse", "upstream"))

    def test_delete_rename_and_owned_files(self):
        self.commit({"src/other.zig": None, "README.md": "Zig 2\n", "build.zig": "b2\n"}, "delete")
        self.git("mv", "lib/std/zig/Ast.zig", "lib/std/zig/Tree.zig")
        self.git("commit", "-q", "-m", "rename")
        self.run_tool()
        self.assertEqual(sorted(self.git("ls-files").split("\n")), ["README.md", "lib/std/sig/Tree.sig", "src/a.sig", MANIFEST])
        self.assertEqual(self.read("README.md"), "Sig\n")
        self.assertEqual(self.git("status", "--porcelain"), "")  # nothing deleted is left behind

    def test_delete_of_a_file_sig_changed_is_a_conflict(self):
        self.commit({"src/a.zig": None}, "delete")
        self.assertIn("deleted upstream, changed in Sig", self.run_tool(code=4))
        self.assertEqual(self.read("src/a.sig"), SIG)

    def delete_on_purpose(self, *patterns):
        self.git("checkout", "-q", "sig")
        self.commit({"tools/sig_sync/deleted_paths.txt": "# not part of Sig\n\n" + "".join(p + "\n" for p in patterns)}, "deleted")
        self.git("checkout", "-q", "upstream")

    def test_deleted_paths_stay_deleted(self):
        self.commit({"src/llvm/a.zig": "one\n", "src/llvm.zig": "one\n", "src/zig_llvm.cpp": "one\n"}, "before Sig")
        self.git("checkout", "-q", "sig")
        self.commit({MANIFEST: json.dumps({"last_integrated_commit": self.git("rev-parse", "upstream"), "last_integration_timestamp": 1})}, "at")
        self.delete_on_purpose("src/llvm/", "src/llvm.sig", "src/zig_llvm*")
        self.commit({"src/llvm/a.zig": "two\n", "src/llvm.zig": "two\n", "src/zig_llvm.cpp": "two\n", "src/other.zig": "// zig 2\n"}, "change")
        self.commit({"src/llvm/b/new.zig": "new\n", "src/zig_llvm-ar.cpp": "new\n", "src/llvmish.zig": "new\n"}, "add")
        self.git("mv", "src/llvm/a.zig", "src/llvm/c.zig")
        self.git("commit", "-q", "-m", "rename below")
        self.commit({"src/llvm.zig": None}, "delete")
        out = self.run_tool()
        for path in ("src/llvm/a.sig", "src/llvm.sig", "src/zig_llvm.cpp", "src/llvm/b/new.sig", "src/zig_llvm-ar.cpp", "src/llvm/c.sig"):
            self.assertIn("stays deleted: " + path, out)
        files = self.git("ls-files", "src").split("\n")
        self.assertEqual(sorted(files), ["src/a.sig", "src/llvmish.sig", "src/other.sig"])
        self.assertEqual(self.read("src/other.sig"), "// sig 2\n")
        self.assertEqual(self.at(), self.git("rev-parse", "upstream"))
        self.assertEqual(self.git("status", "--porcelain"), "")

    def test_file_moved_to_a_deleted_path_is_gone(self):
        self.delete_on_purpose("src/llvm/")
        os.mkdir(os.path.join(self.dir, "src", "llvm"))
        self.git("mv", "src/other.zig", "src/llvm/other.zig")
        self.git("commit", "-q", "-m", "move")
        self.assertIn("stays deleted: src/llvm/other.sig, moved from src/other.sig", self.run_tool())
        self.assertEqual(self.git("ls-files", "src"), "src/a.sig")

    def test_changed_file_moved_to_a_deleted_path_is_a_conflict(self):
        self.delete_on_purpose("src/llvm/")
        os.mkdir(os.path.join(self.dir, "src", "llvm"))
        self.git("mv", "src/a.zig", "src/llvm/a.zig")
        self.git("commit", "-q", "-m", "move")
        self.assertIn("src/a.sig: deleted upstream, changed in Sig", self.run_tool(code=4))
        self.assertEqual(self.read("src/a.sig"), SIG)

    def test_file_moved_out_of_a_deleted_path_stops(self):
        self.commit({"src/llvm/a.zig": "one\ntwo\nthree\n"}, "before Sig")
        self.git("checkout", "-q", "sig")
        self.commit({MANIFEST: json.dumps({"last_integrated_commit": self.git("rev-parse", "upstream"), "last_integration_timestamp": 1})}, "at")
        self.delete_on_purpose("src/llvm/")
        self.git("mv", "src/llvm/a.zig", "src/shared.zig")
        self.git("commit", "-q", "-m", "move")
        self.assertIn("src/shared.sig: moved from src/llvm/a.sig, which Sig deleted", self.run_tool(code=4))
        self.assertEqual(self.git("ls-files", "src").split("\n"), ["src/a.sig", "src/other.sig"])

    def test_deleted_path_that_is_back_is_merged(self):
        self.delete_on_purpose("src/other.sig")
        self.commit({"src/other.zig": "// zig 2\n"}, "change")
        self.run_tool()
        self.assertEqual(self.read("src/other.sig"), "// sig 2\n")

    def test_the_list_names_nothing_that_is_in_the_tree(self):
        root = os.path.dirname(os.path.dirname(HERE))
        tracked = subprocess.run(["git", "ls-files"], cwd=root, check=True, stdout=subprocess.PIPE, encoding="utf-8").stdout.split("\n")
        with open(os.path.join(HERE, "deleted_paths.txt"), encoding="utf-8") as f:
            patterns = [line.strip() for line in f if line.strip() and not line.startswith("#")]
        self.assertTrue(patterns)
        for pattern in patterns:
            pattern += "*" if pattern.endswith("/") else ""
            self.assertEqual([path for path in tracked if fnmatch.fnmatchcase(path, pattern)], [], pattern)

    def test_readme_shows_the_position(self):
        self.git("checkout", "-q", "sig")
        readme = ("![s](https://img.shields.io/badge/last%20Zig%20sync-2020--01--01-2ea44f?style=flat)\nkeep\n"
                  "<!-- sig-sync:begin (written by the tool) -->\nold\n<!-- sig-sync:end -->\nafter\n")
        version = "const zig_version: std.SemanticVersion = .{ .major = 0, .minor = %d, .patch = 0 };\n"
        self.commit({"README.md": readme + "badge/language-Zig%200.17.0--dev-blue\n", "build.sig": "// Sig's\n" + version % 17}, "readme")
        self.git("checkout", "-q", "upstream")
        self.commit({"src/other.zig": "// zig 2\n", "README.md": "Zig 2\n", "build.zig": version % 18}, "change")
        new = self.git("rev-parse", "HEAD")
        self.run_tool()
        got = self.read("README.md")
        today = json.loads(self.read(MANIFEST))["last_integration_timestamp"]
        day = time.strftime("%Y-%m-%d", time.gmtime(today))
        self.assertIn("zig/commit/" + new, got)
        self.assertIn("| **Last sync** | %s |" % day, got)
        self.assertIn("sync-%s-2ea44f?" % day.replace("-", "--"), got)
        self.assertNotIn("old", got)
        self.assertIn("badge/language-Zig%200.18.0--dev-blue", got)
        self.assertEqual(self.read("build.sig"), "// Sig's\n" + version % 18)
        self.assertTrue(got.endswith("<!-- sig-sync:end -->\nafter\nbadge/language-Zig%200.18.0--dev-blue\n") and "\nkeep\n" in got, got)
        self.assertEqual(self.git("status", "--porcelain"), "")

    def test_survey_changes_nothing(self):
        self.commit({"src/a.zig": BASE.replace("fn middle() void {}", "fn middle() void { upstream(); }")}, "bad")
        before = self.git("rev-parse", "sig")
        self.assertIn("1 with a conflict", self.run_tool("--survey"))
        self.assertEqual(self.git("rev-parse", "sig"), before)
        self.assertEqual(self.git("status", "--porcelain"), "")

    def test_fetch_widens_until_the_main_line_is_complete(self):
        # The commit after the cursor is old by date: a date window cuts there.
        day = 86400
        now = 1_700_000_000
        source = os.path.join(self.tmp.name, "source")
        subprocess.run(["git", "init", "-q", "-b", "master", source], check=True)

        def add(name, when):
            env = dict(os.environ, GIT_AUTHOR_DATE="%d +0000" % when, GIT_COMMITTER_DATE="%d +0000" % when)
            for k in ("AUTHOR", "COMMITTER"):
                env.update({"GIT_%s_NAME" % k: "t", "GIT_%s_EMAIL" % k: "t@localhost"})
            subprocess.run(["git", "commit", "-q", "--allow-empty", "-m", name], cwd=source, env=env, check=True)
            return subprocess.run(["git", "rev-parse", "HEAD"], cwd=source, check=True, stdout=subprocess.PIPE, encoding="utf-8").stdout.strip()

        add("root", now - 900 * day)
        cursor = add("cursor", now)
        add("old date", now - 200 * day)
        add("new", now + day)
        url = "file://" + ("" if source.startswith("/") else "/") + source.replace("\\", "/")
        env = dict(os.environ, SIG_SYNC_MIRROR=url, SIG_SYNC_UPSTREAM=url, SIG_SYNC_API="")
        script = os.path.join(HERE, "fetch_upstream.sh").replace("\\", "/")
        run = subprocess.run([shutil.which("bash"), script, cursor, str(now)], cwd=self.dir, env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, encoding="utf-8")
        self.assertEqual(run.returncode, 0, run.stdout)
        self.assertIn("from 365 days", run.stdout)
        self.assertIn("2 commits waiting", run.stdout)

    def test_fetch_when_the_mirror_is_older_than_the_last_integrated_commit(self):
        def url(path):
            return "file://" + ("" if path.startswith("/") else "/") + path.replace("\\", "/")

        source, mirror = (os.path.join(self.tmp.name, x) for x in ("source", "mirror"))
        subprocess.run(["git", "init", "-q", "-b", "master", source], check=True)

        def add(name):
            subprocess.run(["git", "-c", "user.name=t", "-c", "user.email=t@localhost", "commit", "-q", "--allow-empty", "-m", name], cwd=source, check=True)
            return subprocess.run(["git", "rev-parse", "HEAD"], cwd=source, check=True, stdout=subprocess.PIPE, encoding="utf-8").stdout.strip()

        add("root")
        subprocess.run(["git", "clone", "-q", "--bare", source, mirror], check=True)
        cursor = add("cursor")
        newest = add("new")
        # GitHub's copy knows the newest commit, but not on its branch.
        full = os.path.join(self.tmp.name, "full")
        subprocess.run(["git", "clone", "-q", "--bare", source, full], check=True)
        subprocess.run(["git", "update-ref", "refs/heads/master", "master~2"], cwd=full, check=True)
        subprocess.run(["git", "update-ref", "refs/heads/of-a-fork", newest], cwd=full, check=True)
        named = os.path.join(self.tmp.name, "api.json")
        with open(named, "w") as f:
            json.dump([{"sha": newest, "parents": [{"sha": cursor}]}, {"sha": cursor, "parents": []}], f)
        # A commit that no copy on GitHub has yet: the one before it is taken.
        early = os.path.join(self.tmp.name, "early.json")
        with open(early, "w") as f:
            json.dump([{"sha": "1" * 40, "parents": [{"sha": newest}, {"sha": "2" * 40}]}, {"sha": "2" * 40, "parents": [{"sha": cursor}]},
                       {"sha": newest, "parents": [{"sha": cursor}]}, {"sha": cursor, "parents": []}], f)
        nothing = url(os.path.join(self.tmp.name, "nothing"))
        script = os.path.join(HERE, "fetch_upstream.sh").replace("\\", "/")
        for case in ({"SIG_SYNC_MIRROR": url(full), "SIG_SYNC_UPSTREAM": nothing, "SIG_SYNC_API": url(named)},
                     {"SIG_SYNC_MIRROR": url(full), "SIG_SYNC_UPSTREAM": nothing, "SIG_SYNC_API": url(early)},
                     {"SIG_SYNC_MIRROR": url(mirror), "SIG_SYNC_UPSTREAM": url(source), "SIG_SYNC_API": ""}):
            run = subprocess.run([shutil.which("bash"), script, cursor, str(int(time.time()))], cwd=self.dir, env=dict(os.environ, **case), stdout=subprocess.PIPE, stderr=subprocess.STDOUT, encoding="utf-8")
            self.assertEqual(run.returncode, 0, run.stdout)
            self.assertIn("1 commits waiting", run.stdout)
            self.git("update-ref", "-d", "refs/remotes/upstream/master")

    def test_review_branch_goes_on_only_when_it_is_further_than_master(self):
        upstream = [self.cursor]
        for name in ("one", "two", "three"):
            self.commit({"src/%s.zig" % name: "// %s\n" % name}, name)
            upstream.append(self.git("rev-parse", "HEAD"))
        self.git("update-ref", "refs/remotes/upstream/master", "upstream")
        self.git("remote", "add", "origin", "file://" + ("" if self.dir.startswith("/") else "/") + self.dir.replace("\\", "/"))
        script = os.path.join(HERE, "review_branch.sh").replace("\\", "/")

        def at(branch, position):
            self.git("checkout", "-q", "-B", branch, "sig")
            self.commit({MANIFEST: json.dumps({"last_integrated_commit": upstream[position], "last_integration_timestamp": 1}), "position": branch}, branch)

        def decide():
            self.git("checkout", "-q", "main")
            run = subprocess.run([shutil.which("bash"), script, "review"], cwd=self.dir, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, encoding="utf-8")
            self.assertEqual(run.returncode, 0, run.stdout)
            return self.read("position"), run.stdout

        at("main", 2)
        self.assertEqual(decide()[0], "main")  # no review branch
        for position, expected in ((3, "review"), (2, "main"), (1, "main")):
            at("review", position)
            self.assertEqual(decide()[0], expected, position)


if __name__ == "__main__":
    unittest.main()
