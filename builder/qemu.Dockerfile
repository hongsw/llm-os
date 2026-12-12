# QEMU for hosts that have Docker and /dev/kvm but no qemu-system-x86_64
# (scripts/qemu.sh falls back to this image).
FROM debian:trixie-slim
RUN apt-get update && apt-get install -y --no-install-recommends qemu-system-x86 ovmf \
    && rm -rf /var/lib/apt/lists/*
