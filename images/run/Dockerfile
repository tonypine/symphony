# syntax=docker/dockerfile:1
#
# The run image: the container a Linux host runs a remote run in (the host agent's Docker driver,
# `host_agent/internal/sandbox/docker`). Debian slim with git, mise, Node and pnpm, Claude Code and
# the runner release, `symphony_runner` on the PATH, the libraries headless Chromium needs, and the
# Android SDK's emulator with one system image of the image's own architecture, for QA's Android
# UI adapter (adapters/android-appium). One image per runner tree, tagged
# ghcr.io/tonypine/symphony-run:<tree> (`SymphonyElixir.BuildInfo.run_image/0`) by the release
# workflow. A repository's own runtimes come from its manifest through mise at prepare.
#
# The build context holds the runner's tarballs, `scripts/build-runner.sh linux-<arch> images/run/runner`:
#
#   docker build --build-arg RUNNER_TREE=<tree> images/run
#
# The image's default user is `runner`, not root: the driver writes the run's spec as it.
FROM debian:bookworm-20261123-slim

ARG TARGETARCH
ARG RUNNER_TREE
ARG MISE_VERSION=2026.12.5
ARG MISE_SHA256_AMD64=144e9d71401f86e975375a1b466e8ee419f2e0c3f7a5d5d217e436545e1cc624
ARG MISE_SHA256_ARM64=6a229559d0f862ab0d336bea6878fe969b4833c3ee334506fb1c9b20c65365c6
ARG NODE_VERSION=24
ARG PNPM_VERSION=12.26.0
ARG CLAUDE_CODE_VERSION=2.1.337
ARG ANDROID_CMDLINE_TOOLS_VERSION=11076708
ARG ANDROID_CMDLINE_TOOLS_SHA256=2d2d50857e4eb553af5a6dc3ad507a17adf43d115264b1afc116f95c92e5e258
ARG ANDROID_API=35

ENV LANG=C.UTF-8 \
    MISE_DATA_DIR=/opt/mise \
    MISE_CONFIG_DIR=/opt/mise/config \
    MISE_GLOBAL_CONFIG_FILE=/opt/mise/config/config.toml \
    ANDROID_HOME=/opt/android-sdk \
    PATH=/opt/mise/shims:/opt/android-sdk/platform-tools:/opt/android-sdk/emulator:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

# ERTS's libraries (OpenSSL, ncurses, the C++ runtime), git and what mise unpacks runtimes with.
RUN apt-get update \
 && apt-get install -y --no-install-recommends \
      ca-certificates curl git libssl3 libncurses6 libstdc++6 zlib1g xz-utils bzip2 unzip procps \
 && rm -rf /var/lib/apt/lists/*

# The libraries headless Chromium links against, for QA's web UI adapter (adapters/web-playwright),
# which carries its own Chromium in its artifact: the libraries only, no browser.
RUN apt-get update \
 && apt-get install -y --no-install-recommends \
      libnss3 libnspr4 libatk1.0-0 libatk-bridge2.0-0 libcups2 libdrm2 libdbus-1-3 libxkbcommon0 \
      libxcomposite1 libxdamage1 libxfixes3 libxrandr2 libgbm1 libasound2 libpango-1.0-0 libcairo2 \
      libatspi2.0-0 libx11-6 libxcb1 libxext6 fonts-liberation \
 && rm -rf /var/lib/apt/lists/*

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

RUN useradd --create-home --uid 1000 --shell /bin/sh runner \
 && mkdir -p /opt/mise/config /work \
 && mise use --global "node@${NODE_VERSION}" "pnpm@${PNPM_VERSION}" \
 && npm install --global --prefix /usr/local "@anthropic-ai/claude-code@${CLAUDE_CODE_VERSION}" \
 && npm cache clean --force \
 && mise reshim \
 && chown -R runner:runner /opt/mise /work

# The runner release of this tree, the one `scripts/build-runner.sh` packed for this platform.
COPY runner/symphony-runner-${RUNNER_TREE}-linux-${TARGETARCH}.tar.gz /tmp/runner.tar.gz
RUN test -n "$RUNNER_TREE" \
 && mkdir -p /opt/symphony/runner \
 && tar -xzf /tmp/runner.tar.gz -C /opt/symphony/runner \
 && rm /tmp/runner.tar.gz \
 && ln -s /opt/symphony/runner/bin/symphony_runner /usr/local/bin/symphony_runner \
 && test "$(symphony_runner version)" = "$RUNNER_TREE"

LABEL org.opencontainers.image.source="https://github.com/tonypine/symphony" \
      org.opencontainers.image.description="Symphony's remote run sandbox" \
      dev.symphony.runner-tree="${RUNNER_TREE}"

USER runner
WORKDIR /work
