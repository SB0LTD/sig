#!/usr/bin/env python3
"""Make a checkout of the bridge revision buildable by the previous Sig.

usage: bridge_tree.py TREE OLD_LIB

The language moved between two releases (`packed` became `bitpack`, CPU features were renamed or
removed), so the previous compiler cannot build today's source. It can build the bridge revision once
its spelling is put back: that compiler knows the new language and builds today's source.
See ci/build-bridge.sh.
"""
import os
import re
import sys

FEATURES = re.compile(r"pub const Feature = enum \{\r?\n(.*?)\n\};", re.S)
LLVM_NAME = re.compile(
    r"result\[@backingInt\(Feature\.(@\"[^\"]+\"|\w+)\)\] = \.\{\r?\n\s+\.llvm_name = \"([^\"]+)\""
)


def read(path):
    with open(path, encoding="utf-8", newline="") as f:
        return f.read()


def write(path, text):
    with open(path, "w", encoding="utf-8", newline="") as f:
        f.write(text)


def feature_names(text):
    return re.findall(r"^    (@\"[^\"]+\"|\w+),\r?$", FEATURES.search(text)[1], re.M)


def respell_bitpack(tree):
    changed = 0
    for top in ("src", "lib"):
        for root, _, files in os.walk(os.path.join(tree, top)):
            for name in files:
                if not name.endswith(".sig"):
                    continue
                path = os.path.join(root, name)
                old = read(path)
                new = re.sub(r"\bbitpack (struct|union)", r"packed \1", old)
                if new != old:
                    write(path, new)
                    changed += 1
    print(f"bitpack spelled packed in {changed} files")


def restore_cpu_features(tree, old_lib, arch):
    """The previous compiler writes the CPU features it knows into the `builtin` module."""
    path = os.path.join(tree, "lib", "std", "Target", arch + ".sig")
    text = read(path)
    old_text = read(os.path.join(old_lib, "std", "Target", arch + ".sig"))
    have = set(feature_names(text))
    gone = [name for name in feature_names(old_text) if name not in have]
    if not gone:
        return
    by_llvm_name = {llvm: name for name, llvm in LLVM_NAME.findall(text)}
    renamed = {name: by_llvm_name[llvm] for name, llvm in LLVM_NAME.findall(old_text)
               if name in gone and llvm in by_llvm_name}
    removed = [name for name in gone if name not in renamed]
    end = FEATURES.search(text).end(1)
    text = (text[:end]
            + "".join(f"\n    {name}," for name in removed)
            + "".join(f"\n    pub const {old}: Feature = .{new};" for old, new in renamed.items())
            + text[end:])
    at = text.index("    const ti = @typeInfo(Feature);\n")
    text = (text[:at]
            + "".join(f"    result[@backingInt(Feature.{name})] = .{{ .llvm_name = null, .description = \"\", "
                      f".dependencies = featureSet(&[_]Feature{{}}) }};\n" for name in removed)
            + text[at:])
    write(path, text)
    print(f"{arch}: {len(renamed)} renamed and {len(removed)} removed CPU features restored")


def fix_glibc_detection(tree):
    """std.elf had new field names here already; this file, compiled only on Linux, still had the old ones."""
    path = os.path.join(tree, "lib/std/sig/system/glibc.sig")
    write(path, re.sub(r"\b(shstr|shdr)\.sh_(\w+)", r"\1.\2", read(path)))


def main():
    if len(sys.argv) != 3:
        sys.exit(__doc__)
    tree, old_lib = sys.argv[1:]
    respell_bitpack(tree)
    fix_glibc_detection(tree)
    for arch in ("x86", "aarch64"):
        restore_cpu_features(tree, old_lib, arch)


if __name__ == "__main__":
    main()
