# llm-os on Nerves: host tools for `mix firmware` (docs/base-nerves.md).
# The Nerves system and toolchain are prebuilt artifacts that mix downloads;
# nothing here builds Buildroot. Erlang/OTP major must match the system's.
ARG ELIXIR_IMAGE=hexpm/elixir:1.20.5-erlang-29.1.3-ubuntu-noble-20261214
FROM ${ELIXIR_IMAGE}
RUN apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends \
      build-essential cmake git curl ca-certificates xz-utils squashfs-tools pkg-config \
      libmnl-dev e2fsprogs file >/dev/null && rm -rf /var/lib/apt/lists/*
ARG FWUP_VERSION=1.15.0
RUN curl -fsSL -o /tmp/fwup.deb https://github.com/fwup-home/fwup/releases/download/v${FWUP_VERSION}/fwup_${FWUP_VERSION}_amd64.deb && \
    apt-get install -y -qq /tmp/fwup.deb >/dev/null && rm /tmp/fwup.deb && fwup --version
ENV RUSTUP_HOME=/opt/rustup CARGO_HOME=/opt/cargo PATH=/opt/cargo/bin:$PATH
RUN curl -fsSL https://sh.rustup.rs | sh -s -- -y -q --profile minimal --target x86_64-unknown-linux-musl && rustc --version
RUN mix local.hex --force && mix local.rebar --force && mix archive.install --force hex nerves_bootstrap
ENV MIX_TARGET=x86_64 NERVES_HOME=/nerves-home
