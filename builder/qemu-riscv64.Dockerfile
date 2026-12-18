# qemu-system-riscv64 (+ OpenSBI, QEMU's default -bios for `virt`) for hosts
# without one. scripts/run-riscv64.sh falls back to this image.
FROM debian:trixie-slim
RUN apt-get update && apt-get install -y --no-install-recommends qemu-system-misc opensbi \
    && rm -rf /var/lib/apt/lists/*
