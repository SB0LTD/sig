#!/usr/bin/env bash
# The linker for macOS with programs built without LLVM: every output is read back by
# test/link/macho/check.sig, which knows what dyld demands, and runs on a Mac.
#   test-macho.sh build SIG DEST   on any machine; the programs go to DEST/aarch64 and DEST/x86_64
#   test-macho.sh run DIR          on a Mac with that processor (or with Rosetta for x86_64)
set -euo pipefail
FORMS=(dynamic archive object)
if [[ "${1:-}" == run && $# == 2 ]]; then
  cd "$2"
  chmod +x ./*-Debug ./*-ReleaseFast # artifacts of GitHub lose this
  status=0 count=0
  # Where a program crashed. The system writes its report a moment later.
  crash() {
    local report="" i
    for i in 1 2 3 4 5 6 7 8 9 10; do
      report="$(ls -t "$HOME/Library/Logs/DiagnosticReports/$1"-*.ips 2>/dev/null | head -1 || true)"
      [[ -z $report ]] || break
      sleep 1
    done
    [[ -n $report ]] || { echo "no crash report"; return 0; }
    python3 - "$report" <<'END' || true
import json, sys
text = open(sys.argv[1]).read()
r = json.loads(text[text.index("\n") + 1:])
print(r.get("exception"), r.get("vmRegionInfo", ""))
images = r["usedImages"]
for f in r["threads"][r.get("faultingThread", 0)]["frames"][:20]:
    print("  ", images[f["imageIndex"]].get("name"), hex(f["imageOffset"]), f.get("symbol", ""))
END
  }
  one() {
    local code=0
    "$@" >"$1.log" 2>&1 || code=$?
    echo "== $*: exit $code"
    [[ $code == 0 ]] || { tail -c 1500 "$1.log"; status=1; }
    [[ $code -lt 128 ]] || crash "$(basename "$1")"
    count=$((count + 1))
  }
  for mode in Debug ReleaseFast; do
    one "./program-$mode"
    one "./stripped-$mode"
    one "./chained-$mode"
    one "./opcodes-$mode"
    one "./opens_library-$mode" "$PWD/liblibrary-$mode.dylib"
    one "./opens_plugin-$mode" "$PWD/plugin-loader-$mode.bundle" "$PWD/plugin-lookup-$mode.bundle"
    for form in "${FORMS[@]}"; do one "./uses_$form-$mode"; done
  done
  [[ $count == 18 ]] || exit 1
  exit "$status"
fi
if [[ "${1:-}" != build || $# != 3 ]]; then
  sed -n '2,6p' "$0" >&2
  exit 2
fi
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SIG="$(realpath "$2")"
mkdir -p "$3"
DEST="$(realpath "$3")"
cd "$ROOT"
"$SIG" build-exe test/link/macho/check.sig --Sig-lib-dir lib --cache-dir "$DEST/cache" "-femit-bin=$DEST/check"
status=0
for arch in aarch64 x86_64; do
  OUT="$DEST/$arch"
  mkdir -p "$OUT"
  for mode in Debug ReleaseFast; do
    # Every command is one program; the ones that need a library come after it.
    make() {
      local file="$1" log="$DEST/$arch-$1.log"
      shift
      "$SIG" "$@" -target "$arch-macos" "-O$mode" -fno-llvm -fno-lld --Sig-lib-dir lib \
        --cache-dir "$DEST/cache" "-femit-bin=$OUT/$file" >"$log" 2>&1 || {
        echo "$arch $file does not compile:" >&2
        tail -30 "$log" >&2
        status=1
        return
      }
      local files=("$OUT/$file")
      if [[ -d "$OUT/$file.dSYM" ]]; then files+=("$OUT/$file.dSYM/Contents/Resources/DWARF/$file"); fi
      "$DEST/check" "${files[@]}" || status=1
    }
    T=test/link/macho
    make "program-$mode" build-exe "$T/program.sig"
    make "stripped-$mode" build-exe "$T/program.sig" -dead_strip -headerpad_max_install_names
    # The two ways to tell dyld what to relocate; the others have the default of the target.
    make "chained-$mode" build-exe "$T/program.sig" -fixup_chains
    make "opcodes-$mode" build-exe "$T/program.sig" -no_fixup_chains
    make "liblibrary-$mode.dylib" build-lib -dynamic "$T/library.sig" -install_name "@executable_path/liblibrary-$mode.dylib"
    make "liblibrary-$mode.a" build-lib "$T/library.sig"
    make "library-$mode.o" build-obj "$T/library.sig"
    make "opens_library-$mode" build-exe "$T/opens_library.sig"
    make "uses_dynamic-$mode" build-exe "$T/uses_library.sig" "$OUT/liblibrary-$mode.dylib"
    make "uses_archive-$mode" build-exe "$T/uses_library.sig" "$OUT/liblibrary-$mode.a"
    make "uses_object-$mode" build-exe "$T/uses_library.sig" "$OUT/library-$mode.o" \
      -order_file "$T/order.txt" -map "$OUT/uses_object-$mode.map"
    grep -q '_addInts$' "$OUT/uses_object-$mode.map" || { echo "$arch: no map" >&2; status=1; }
    make "opens_plugin-$mode" build-exe "$T/opens_plugin.sig" -alias _hostFunction _hostAlias \
      -sectcreate __DATA __created "$T/created.txt"
    PLUGIN=(build-lib -dynamic "$T/plugin.sig" -bundle -alias _pluginEntry _pluginAlias
      -exported_symbol _pluginEntry -exported_symbol '_plugin[A]*')
    make "plugin-loader-$mode.bundle" "${PLUGIN[@]}" -bundle_loader "$OUT/opens_plugin-$mode"
    make "plugin-lookup-$mode.bundle" "${PLUGIN[@]}" -U _hostFunction -U _host_variable
  done
done
exit "$status"
