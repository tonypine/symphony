# The run image: the container a Linux host runs a remote run in (the host agent's Docker driver,
# `host_agent/internal/sandbox/docker`). Base tools only: Debian slim with git, mise, Node and pnpm,
# the libraries ERTS and headless Chromium need, and the Android SDK's emulator with one system
# image of the image's own architecture, for QA's Android UI adapter (adapters/android-appium).
# No runner and no Claude Code, so neither an upgrade of Symphony nor one of Claude Code rebuilds
# the image: the host agent fetches the runner release of the run's tree from Symphony
# (`GET /agent/runner/<tree>/<platform>`) and the Claude Code version Symphony pins
# (`SymphonyElixir.ClaudeCode.Release`) from Anthropic's native releases, checks each against the
# SHA-256 run.start carries, keeps both in its cache and mounts the cache read-only at
# /opt/symphony/runners; the driver puts <tree>/bin, then claude-code-<version>/bin, first on the
# PATH. The image is tagged by this folder's own git tree, ghcr.io/tonypine/symphony-run:<tree of
# images/run> (`SymphonyElixir.BuildInfo.run_image/0`), a private package: CI
# (.github/workflows/run-image.yml) builds it for linux/amd64 and linux/arm64 on a push of any
# branch only when that tag is not on ghcr yet, so a commit that leaves images/run alone builds no
# image, and a host pulls it from ghcr itself with the pull credential Symphony hands over for the
# run. A repository's own runtimes come from its manifest through mise at prepare.
#
# The agent has a Python of its own for the scripts it writes, in /opt/symphony/agent-tools and off
# the PATH below: on it, the repository's tests would find this one and hide that the repository
# declares none. Only the agent's shell has the folder (`SymphonyElixir.Runner.Runtimes`). A login shell
# it starts would lose that PATH, with the repository's runtimes: Debian's /etc/profile sets the PATH
# anew. The file in /etc/profile.d sets the agent's back from SYMPHONY_AGENT_PATH, which only the
# agent's shell has, so the login shells of Symphony's own commands stay without the folder.
#
#   docker build images/run
#
# BASE is Docker Hub's image; our own builds pass the copy of it on ghcr.io (scripts/base-image.sh),
# so building this image asks Docker Hub for nothing.
#
# The runner release links against Debian bookworm's libraries (scripts/build-runner.sh builds it
# on bookworm): the base stays bookworm and keeps ERTS's libraries below.
#
# The image's default user is `runner`, not root: the driver writes the run's spec as it.
ARG BASE=debian:bookworm-20261123-slim@sha256:e67eeead736ff7bbe258ef088bff683635c561b1fcfefad0806c1df4ab49ce0e
FROM ${BASE}

ARG TARGETARCH
ARG MISE_VERSION=2026.12.5
ARG MISE_SHA256_AMD64=144e9d71401f86e975375a1b466e8ee419f2e0c3f7a5d5d217e436545e1cc624
ARG MISE_SHA256_ARM64=6a229559d0f862ab0d336bea6878fe969b4833c3ee334506fb1c9b20c65365c6
# The latest stable CPython, from python-build-standalone's releases. A Mac's VMs get the same one
# (host_agent/internal/sandbox/macuser/vmsetup.go), and so do the sessions on Symphony's own machine
# (lib/symphony_elixir/agent_python.ex); tests hold the three together.
ARG PYTHON_VERSION=3.15.3
ARG PYTHON_RELEASE=20261215
ARG PYTHON_SHA256_AMD64=8b24d2ebd7326059c68fabc9101526523421fc54b3a56e89e77b113111677da5
ARG PYTHON_SHA256_ARM64=f3cc37a6c2bc9e6e7b1dbae6c4b831a9c40721e06030b8421d0dc1669057e46d
# Pillow for that Python, from its wheel on PyPI, in this image alone. A wheel is of one minor version of
# Python: PILLOW_PYTHON is PYTHON_VERSION's, or pip refuses it below.
ARG PILLOW_VERSION=13.0.0
ARG PILLOW_PYTHON=cp315
ARG PILLOW_SHA256_AMD64=8f36aa77f74b14a2103622b196402c71330e4e7cf4122ee45c854e9a01e0eecf
ARG PILLOW_SHA256_ARM64=4f8db54177035a2b5f717f94475b74907e12a96dc74f6d487f3966b0a4694071
ARG NODE_VERSION=24
ARG PNPM_VERSION=12.26.0
ARG ANDROID_CMDLINE_TOOLS_VERSION=11076708
ARG ANDROID_CMDLINE_TOOLS_SHA256=2d2d50857e4eb553af5a6dc3ad507a17adf43d115264b1afc116f95c92e5e258
ARG ANDROID_API=35

ENV LANG=C.UTF-8 \
    MISE_DATA_DIR=/opt/mise \
    MISE_CONFIG_DIR=/opt/mise/config \
    MISE_GLOBAL_CONFIG_FILE=/opt/mise/config/config.toml \
    ANDROID_HOME=/opt/android-sdk \
    PATH=/opt/mise/shims:/opt/android-sdk/platform-tools:/opt/android-sdk/emulator:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

# ERTS's libraries (OpenSSL, ncurses, the C++ runtime), git and what mise unpacks runtimes with;
# libatomic1 for runtimes from the host's runtime cache that link against it (aqua's pnpm); a C
# compiler and the C library's headers for what builds C code: cgo (`go test -race`) and the native
# parts of a package (an Elixir NIF, a Python extension); ssh and ssh-keygen, and jq, for what a
# repository's tests and scripts call; file and xxd, which agents call on what they download, and
# lzip, which tar calls for a .tar.lz. No python
# on the PATH: a repository declares its own, and a run installs one it lacks
# (`SymphonyElixir.Runner.MissingRuntimes`). The agent's own is below.
RUN apt-get update \
 && apt-get install -y --no-install-recommends \
      ca-certificates curl git libssl3 libncurses6 libstdc++6 libatomic1 zlib1g xz-utils bzip2 lzip unzip procps file xxd \
      gcc libc6-dev openssh-client jq \
 && rm -rf /var/lib/apt/lists/*

# The libraries headless Chromium links against, for QA's web UI adapter (adapters/web-playwright),
# which carries its own Chromium in its artifact: the libraries only, no browser.
RUN apt-get update \
 && apt-get install -y --no-install-recommends \
      libnss3 libnspr4 libatk1.0-0 libatk-bridge2.0-0 libcups2 libdrm2 libdbus-1-3 libxkbcommon0 \
      libxcomposite1 libxdamage1 libxfixes3 libxrandr2 libgbm1 libasound2 libpango-1.0-0 libcairo2 \
      libatspi2.0-0 libx11-6 libxcb1 libxext6 fonts-liberation \
 && rm -rf /var/lib/apt/lists/*

# ImageMagick, for the agent to put many pictures on one sheet: `montage`, `convert`, `identify` and
# the rest of version 6, which is bookworm's (`magick` is version 7's name). On the default PATH, like
# file and jq: it is no runtime a manifest could declare, so it hides nothing a repository lacks. Its
# default font, the one a `-label` is written in, is one no package here has: it is the Liberation
# Sans above, named to ImageMagick alone, since another font package would change what Chromium draws.
# The sheet made here proves both.
RUN set -eu; \
    apt-get update; \
    apt-get install -y --no-install-recommends imagemagick; \
    rm -rf /var/lib/apt/lists/*; \
    sed -i 's|</typemap>|<type name="helvetica" family="Helvetica" format="truetype" glyphs="/usr/share/fonts/truetype/liberation/LiberationSans-Regular.ttf"/></typemap>|' /etc/ImageMagick-6/type.xml; \
    convert -size 40x30 xc:red /tmp/picture.png; \
    montage -label '%f' /tmp/picture.png /tmp/picture.png -geometry +2+2 /tmp/sheet.png; \
    identify /tmp/sheet.png; \
    rm /tmp/picture.png /tmp/sheet.png

# The Android emulator, adb and one system image, for the Android adapter, which boots the
# emulator in the sandbox on the host's /dev/kvm (the Docker driver passes it in when the sandbox's
# user can open it) and finds the SDK from adb on the PATH. The JRE is UiAutomator2's (it signs its
# server's packages) and sdkmanager's. The emulator runs headless (-no-window), on swiftshader.
# amd64 gets the x86_64 image and fails the build without an installed emulator. On arm64,
# sdkmanager's linux-aarch64 emulator is not verified: the layer stays only when the install put an
# emulator and adb in place (the installed paths are checked, not sdkmanager's list), and is removed
# otherwise, never failing the image. The agent offers android-emulator only on amd64 (docker.ImageArchesWithEmulator), so an
# arm64 host (OrbStack) falls through to the next place in an Android run's order.
RUN apt-get update \
 && apt-get install -y --no-install-recommends \
      openjdk-17-jre-headless libpulse0 libgl1 libegl1 libxcursor1 libxi6 libxtst6 libxkbfile1 \
 && rm -rf /var/lib/apt/lists/*

RUN set -eu; \
    case "$TARGETARCH" in \
      amd64) abi=x86_64 ;; \
      arm64) abi=arm64-v8a ;; \
      *) echo "no Android system image for $TARGETARCH: the image has no emulator" >&2; exit 0 ;; \
    esac; \
    curl -fsSL -o /tmp/cmdline-tools.zip \
      "https://dl.google.com/android/repository/commandlinetools-linux-${ANDROID_CMDLINE_TOOLS_VERSION}_latest.zip"; \
    echo "$ANDROID_CMDLINE_TOOLS_SHA256  /tmp/cmdline-tools.zip" | sha256sum -c -; \
    mkdir -p "$ANDROID_HOME/cmdline-tools"; \
    unzip -q /tmp/cmdline-tools.zip -d "$ANDROID_HOME/cmdline-tools"; \
    mv "$ANDROID_HOME/cmdline-tools/cmdline-tools" "$ANDROID_HOME/cmdline-tools/latest"; \
    rm /tmp/cmdline-tools.zip; \
    sdkmanager="$ANDROID_HOME/cmdline-tools/latest/bin/sdkmanager"; \
    yes | "$sdkmanager" --licenses > /dev/null; \
    if "$sdkmanager" --install platform-tools emulator "system-images;android-${ANDROID_API};google_apis;${abi}" > /dev/null \
      && test -x "$ANDROID_HOME/emulator/emulator" && test -x "$ANDROID_HOME/platform-tools/adb"; then \
      rm -rf "$ANDROID_HOME/cmdline-tools" /root/.android; \
    elif [ "$TARGETARCH" = amd64 ]; then \
      echo "sdkmanager installed no emulator for linux-x86_64" >&2; exit 1; \
    else \
      echo "sdkmanager installed no emulator for linux-$TARGETARCH: the image has no Android emulator" >&2; \
      rm -rf "$ANDROID_HOME" /root/.android; \
    fi

RUN set -eu; \
    case "$TARGETARCH" in \
      amd64) mise_arch=x64; sum="$MISE_SHA256_AMD64" ;; \
      arm64) mise_arch=arm64; sum="$MISE_SHA256_ARM64" ;; \
      *) echo "no mise for $TARGETARCH" >&2; exit 1 ;; \
    esac; \
    curl -fsSL -o /usr/local/bin/mise "https://github.com/jdx/mise/releases/download/v${MISE_VERSION}/mise-v${MISE_VERSION}-linux-${mise_arch}"; \
    echo "$sum  /usr/local/bin/mise" | sha256sum -c -; \
    chmod 0755 /usr/local/bin/mise

# The agent's own Python (see the top) with Pillow, root's, which every sandbox reads and none writes.
RUN set -eu; \
    case "$TARGETARCH" in \
      amd64) python_arch=x86_64; sum="$PYTHON_SHA256_AMD64"; pillow_sum="$PILLOW_SHA256_AMD64" ;; \
      arm64) python_arch=aarch64; sum="$PYTHON_SHA256_ARM64"; pillow_sum="$PILLOW_SHA256_ARM64" ;; \
      *) echo "no Python for $TARGETARCH" >&2; exit 1 ;; \
    esac; \
    curl -fsSL -o /tmp/python.tar.gz \
      "https://github.com/astral-sh/python-build-standalone/releases/download/${PYTHON_RELEASE}/cpython-${PYTHON_VERSION}+${PYTHON_RELEASE}-${python_arch}-unknown-linux-gnu-install_only_stripped.tar.gz"; \
    echo "$sum  /tmp/python.tar.gz" | sha256sum -c -; \
    mkdir -p /opt/symphony/agent-tools; \
    tar -xzf /tmp/python.tar.gz -C /opt/symphony/agent-tools --no-same-owner; \
    rm /tmp/python.tar.gz; \
    pillow="pillow-${PILLOW_VERSION}-${PILLOW_PYTHON}-${PILLOW_PYTHON}-manylinux_2_27_${python_arch}.manylinux_2_28_${python_arch}.whl"; \
    curl -fsSL -o "/tmp/$pillow" "https://files.pythonhosted.org/packages/${PILLOW_PYTHON}/p/pillow/$pillow"; \
    echo "$pillow_sum  /tmp/$pillow" | sha256sum -c -; \
    /opt/symphony/agent-tools/python/bin/python3 -I -m pip --isolated install --no-index --no-deps --no-cache-dir --root-user-action=ignore "/tmp/$pillow"; \
    rm "/tmp/$pillow"; \
    /opt/symphony/agent-tools/python/bin/python3 -I -c 'import json, sqlite3, ssl; from PIL import Image'; \
    if command -v python3 python; then echo "a python is on the default PATH" >&2; exit 1; fi; \
    echo 'if [ -n "${SYMPHONY_AGENT_PATH-}" ]; then export PATH="$SYMPHONY_AGENT_PATH"; fi' >/etc/profile.d/symphony-agent-path.sh; \
    if sh -lc 'command -v python3'; then echo "a python is on a login shell's PATH" >&2; exit 1; fi; \
    SYMPHONY_AGENT_PATH="$PATH:/opt/symphony/agent-tools/python/bin" sh -lc 'command -v python3'

RUN useradd --create-home --uid 1000 --shell /bin/sh runner \
 && mkdir -p /opt/mise/config /work \
 && mise use --global "node@${NODE_VERSION}" "pnpm@${PNPM_VERSION}" \
 && mise reshim \
 && chown -R runner:runner /opt/mise /work

LABEL org.opencontainers.image.source="https://github.com/tonypine/symphony" \
      org.opencontainers.image.description="Symphony's remote run sandbox"

USER runner
WORKDIR /work
