# llm-os kernel patches

Applied to Asterinas after upstream's `upstream/elixir_unikernel/builder/asterinas-patches/*.patch`
(numbers from 9001 so they sort last). Same licence as Asterinas (MPL-2.0).

| Patch | Why |
|---|---|
| `9001-pin-unwinding-0.2.10.patch` | `cargo osdk` resolves dependencies afresh for its generated base crate and ignores the workspace `Cargo.lock`. `unwinding` 0.2.11 (published 2026-11-06) does not compile with the nightly Asterinas `ec5bb9e` pins (`nightly-2026-07-21`), so an unmodified upstream build fails since that date. Pinning `=0.2.10`, the version in Asterinas's own lock file, restores it. |
