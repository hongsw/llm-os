#!/bin/sh
# run-m4-harness.sh MODEL [REPEAT]
# The harness side of the M4 run, in an elixir:1.18 container on the other two
# CPUs, the repository mounted at /repo: llm-os in gateway mode on the host
# (m4-gateway-host.py) with the model side (run-m4-model.sh, container
# "lowspec-model" on the same docker network) as its upstream.
set -eu
apt-get update -qq >/dev/null && apt-get install -y -qq python3 procps >/dev/null
cd /repo/app
export MIX_ENV=prod
mix local.hex --force >/dev/null && mix local.rebar --force >/dev/null
mix deps.get >/dev/null && mix compile >/dev/null
cd /repo
python3 bench/low-spec/m4-gateway-host.py --upstream http://lowspec-model:8390 --model "$1" \
  --repeat "${2:-4}" --label "$1" --boot-timeout 300 --out /out/m4-$1.jsonl
