#!/usr/bin/env bash
# Reproduce the fee splitter module and compare it with the one recorded in build/BUILD.md.
#
#   docker build -t mpv-fee-splitter-builder -f docker/Dockerfile .
#   docker run --rm -v "$PWD":/mpv-fee-splitter -w /mpv-fee-splitter mpv-fee-splitter-builder ./docker/build.sh
#
# It runs natively too, with moc 1.4.1 and mops on PATH.
#
# What the hash depends on, measured on this canister:
#   - the moc version and the dependency versions (mops.lock);
#   - NOT the checkout directory: with a relative entry source and the relative package
#     paths `mops sources` prints from the project root, a build in another directory is
#     byte-identical (see build/BUILD.md, "Measured").
# Passing the entry source as an ABSOLUTE path changes the motoko:stable-types section, so
# don't.
set -euo pipefail
EXPECTED_SHA256="$(sed -n 's/^module sha256: *`\([0-9a-f]\{64\}\)`.*/\1/p' build/BUILD.md | head -1)"
moc --version | grep -q "Motoko compiler 1.4.1" || { echo "moc 1.4.1 required, found: $(moc --version)"; exit 1; }
mops install
mkdir -p build
moc -o build/splitter.wasm $(mops sources) src/Splitter.mo
GOT="$(sha256sum build/splitter.wasm | cut -d' ' -f1)"
echo
echo "module sha256 : $GOT"
echo "size          : $(stat -c%s build/splitter.wasm) bytes"
echo "moc           : $(moc --version | head -1)"
if [ "$GOT" = "$EXPECTED_SHA256" ]; then
  echo "REPRODUCED: matches build/BUILD.md."
else
  echo "MISMATCH: build/BUILD.md records ${EXPECTED_SHA256:-nothing}."
  exit 1
fi
