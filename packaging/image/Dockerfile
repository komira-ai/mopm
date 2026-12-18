# The public container image of a mopm release, ghcr.io/komira-ai/mopm:<version> (linux/amd64 and linux/arm64): mopm and the
# Mojo toolchain of mopm's default version, ready to use with no network (the interactive tutorial runs it with the internet off).
#
# release-image.yml (the `image` stage of release.yml) builds it once per architecture, natively, with this directory as the
# build context and the verified binary of the same release placed beside this file as `mopm` (taken from the verified
# linux tarball, never rebuilt). It then runs the smoke tests (tests/drivers/image_smoke.zig) with no network and keeps the
# image as an OCI archive; `image-push` pushes those bytes after the release is published. RELEASING.md, "The container image".
#
# Debian 12 slim (glibc): the Mojo toolchain is a glibc conda build, so musl and distroless bases cannot run it.
FROM debian:12-slim@sha256:e67eeead736ff7bbe258ef088bff683635c561b1fcfefad0806c1df4ab49ce0e

ARG VERSION
ARG REVISION
LABEL org.opencontainers.image.source="https://github.com/komira-ai/mopm" \
      org.opencontainers.image.version="${VERSION}" \
      org.opencontainers.image.revision="${REVISION}" \
      org.opencontainers.image.title="mopm" \
      org.opencontainers.image.description="mopm, the package manager for Mojo, with the Mojo toolchain preinstalled" \
      org.opencontainers.image.licenses="Apache-2.0"

# Only what debian-slim lacks and mopm or Mojo needs:
# - ca-certificates: mopm checks the TLS certificate of every download against the system's roots (the toolchain below, and
#   any package a user adds later); debian-slim has none.
# - gcc and libc6-dev: `mojo build` (and so `mopm build` and `mopm test`, which build each test file) links the program it
#   compiled with the system C compiler driver and the C runtime's start files; without them it stops with "unable to find
#   suitable c compiler for linking" (`mopm run` does not link and works without them). The smoke test builds every lesson.
RUN apt-get update \
 && apt-get install --yes --no-install-recommends ca-certificates gcc libc6-dev \
 && rm -r /var/lib/apt/lists/*

# The sandbox's user: E2B's default user and home, which the tutorial's commands run as.
RUN useradd --create-home --home-dir /home/user --uid 1000 --user-group --shell /bin/bash user

COPY --chmod=0755 mopm /usr/local/bin/mopm

# The Mojo toolchain's telemetry is off: with no network it can never be sent, and with it on every `mopm run` waits about
# 20 s after the program's output for the export to give up. ENV covers `docker run`; the profile script covers a login
# shell (E2B runs commands as `bash -l`), which may not inherit the image's environment.
ENV MODULAR_TELEMETRY_ENABLED=false
COPY --chmod=0644 mopm.sh /etc/profile.d/mopm.sh

USER user
WORKDIR /home/user

# The toolchain of mopm's default Mojo version, in the user's shared cache (~/.cache/mopm/pkgs), owned by `user`: a throwaway
# package made by `mopm new` (so its [toolchain] is mopm's default), locked (a package with no dependency locks offline) and
# synced with --locked (the smoke test checks that a new project pins the `default_mojo` of src/core/scaffold.zig and syncs from
# this cache with no download). The package and its environment are removed; the cache stays, so `mopm sync --locked` of any
# project on that Mojo version installs from it with no download.
RUN mopm new example/toolchain --bin \
 && cd toolchain \
 && mopm lock \
 && mopm sync --locked \
 && cd .. \
 && rm -r toolchain
