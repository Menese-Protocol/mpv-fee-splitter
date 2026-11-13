# Fee splitter: hermetic, reproducible builder.
#
# Pinned: dfx 0.32.0, which ships the stock moc 1.4.1 used here, mops 1.6.0, and the
# dependencies in mops.lock (core 2.4.0, sha2 0.1.9, with file hashes).
#
# The build directory is not part of the module hash, as measured (see docker/build.sh).
# The entry source and the `mops sources` package paths are both relative, and moc records
# the paths of the files that define stable types exactly as it is given them. So the
# module comes out byte-identical from any checkout directory. WORKDIR is set anyway.
#
# BUILD THE IMAGE
#   docker build -t mpv-fee-splitter-builder -f docker/Dockerfile .
# REPRODUCE THE MODULE
#   docker run --rm -v "$PWD":/mpv-fee-splitter -w /mpv-fee-splitter mpv-fee-splitter-builder ./docker/build.sh
FROM debian:bookworm-20250630-slim

ARG DFX_VERSION=0.32.0
ARG MOPS_VERSION=1.6.0
ARG NODE_MAJOR=20

ENV DEBIAN_FRONTEND=noninteractive \
    HOME=/root \
    PATH=/root/.local/share/dfx/bin:/usr/local/bin:/usr/bin:/bin \
    DFX_WARNING=-mainnet_plaintext_identity \
    SOURCE_DATE_EPOCH=0

RUN apt-get update && apt-get install -y --no-install-recommends ca-certificates curl git python3 xz-utils \
 && rm -rf /var/lib/apt/lists/*
RUN curl -fsSL "https://deb.nodesource.com/setup_${NODE_MAJOR}.x" | bash - \
 && apt-get install -y --no-install-recommends nodejs && rm -rf /var/lib/apt/lists/*
RUN DFXVM_INIT_YES=true sh -ci "$(curl -fsSL https://internetcomputer.org/install.sh)" \
 && dfxvm install "${DFX_VERSION}" && dfxvm default "${DFX_VERSION}"
# The moc that dfx 0.32.0 ships, on PATH as `moc`; the build refuses any other version.
RUN ln -s "$(dfx cache show)/moc" /usr/local/bin/moc && moc --version | grep -q "Motoko compiler 1.4.1"
RUN npm install -g "ic-mops@${MOPS_VERSION}"

WORKDIR /mpv-fee-splitter
