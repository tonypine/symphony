# The container of one GitHub job: GitHub's runner with a Docker of its own, and what GitHub's machines have that the
# workflows expect of the system. Languages come from the workflows' setup steps.
FROM ghcr.io/actions/actions-runner:2.339.1@sha256:c42d2486c3e48af611257202bf1616cceaa916d5b56d5a1c84a5a138d206e84f
USER root
RUN apt-get update \
  && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
    build-essential ca-certificates file git-lfs gnupg iptables openssh-client pkg-config python3 python3-venv rsync wget xz-utils zip zstd \
  && rm -rf /var/lib/apt/lists/*
COPY start.sh /opt/symphony/start.sh
ENTRYPOINT ["/bin/bash", "/opt/symphony/start.sh"]
