#!/usr/bin/env bash
# Build the module that follows this one: the same source with the one-time migration from
# the first installed module (daccbe9b…) removed. This module's migration reads that
# module's state layout, so it can be applied exactly once; the release after it must not
# carry it. The tests install this build over the current module (mock suite, check U1) to
# show the next upgrade keeps everything.
#
#   verification/next_module.sh <out.wasm>
#
# Needs moc 1.4.1 and mops on PATH. Writes <out.wasm> and <out>.most (its stable signature).
set -euo pipefail
OUT="$(realpath -m "$1")"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
cp -r "$ROOT/src" "$TMP/src"
cp "$ROOT/mops.toml" "$ROOT/mops.lock" "$TMP/"
ln -s "$ROOT/.mops" "$TMP/.mops"
python3 - "$TMP/src/Splitter.mo" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
for old in ('(with migration = M.run)\n', 'import M "Migration";\n'):
    if s.count(old) != 1:
        sys.exit(f"expected exactly one {old!r} in Splitter.mo")
    s = s.replace(old, '')
open(p, 'w').write(s)
PY
rm "$TMP/src/Migration.mo"
cd "$TMP"
moc --stable-types -o "$OUT" $(cd "$ROOT" && mops sources) src/Splitter.mo
echo "$(sha256sum "$OUT" | cut -d' ' -f1)  $OUT"
