# Releasing llm-os

How a version is numbered, where the number lives, and how a release is cut.
Nothing here is automatic: every tag and GitHub release is made by the owner
(@hongsw) or on the owner's explicit approval.

## 1. Version scheme

- **[Semantic Versioning](https://semver.org/spec/v2.0.0.html), 0.x while pre-1.0.**
  Tags are `vMAJOR.MINOR.PATCH` (`v0.1.0`, `v0.2.0`, …).
- **Minor (0.2 → 0.3)**: new capability, or any change to a contract in
  [specs/README.md](../specs/README.md) that is not backward compatible. In 0.x a
  minor release may break things; the CHANGELOG says what.
- **Patch (0.3.0 → 0.3.1)**: fixes only, with no contract change and no new
  capability.
- **Milestones are not versions.** M1–M5 in [PLAN.md, section 6](PLAN.md#6-단계-계획)
  describe *what* is being built; versions describe *what was shipped*. A release
  can span several milestones, and the CHANGELOG groups its entries by milestone.
- **Contract versions are separate.** Each contract has its own version
  (`"llmos_tools": 1`, `/v1` in the API path, `llmos1.` admin tokens, …) and its
  own rules in [specs/README.md, section 1](../specs/README.md#1-계약). A contract
  going from v1 to v2 forces at least a minor release of llm-os, not the other
  way around.
- **1.0** is for when the owner decides the v1 contracts are stable enough to
  promise compatibility. There is no date for it.

## 2. One source of truth

| What | Where | Rule |
|---|---|---|
| The version number | [`app/mix.exs`](../app/mix.exs), `@version` | The only place the number is written by hand |
| Elixir release / initramfs | read from the release at build time (`releases/start_erl.data`, see `builder/Dockerfile`, `scripts/build-tyn.sh`) | Follows `app/mix.exs`; nothing to edit |
| Git tag | `v` + `@version` at the tagged commit | Must match `app/mix.exs` exactly |
| Release assets | `llmos-vX.Y.Z-boot.iso`, `-asterinas-kernel.elf`, `-initramfs.cpio.gz`, `SHA256SUMS.txt`, `NOTICE.txt` (the v0.2.0 set) | Named after the tag |
| CHANGELOG | [`CHANGELOG.md`](../CHANGELOG.md) | One section per tag, `[Unreleased]` on top |

Between releases `@version` carries `-dev` for the next minor version (for
example `0.3.0-dev`), so a build from `main` never claims to be a released
version. The release PR removes the suffix; the first PR after the tag adds the
next one.

Not covered by this scheme: `nerves/llmos_fw` (an experiment with its own
`@version`, not released), example apps under `examples/apps/` and the app
manifest's own `version` field (that is the app's version, not llm-os's).

**Not shown at runtime yet.** Neither `/v1/llmos/status`, the console nor the
Flutter screen shows the llm-os version today. Adding it is a change to the
OpenAPI contract (a new `version` field in the status response, v1-compatible),
so it goes through a contract PR first (section 4), then an implementation PR
that reads `Application.spec(:llmos, :vsn)` and shows it on the boot screen.

## 3. What a release contains

- A tag on a commit of `main` whose `app/mix.exs` says the same version.
- A GitHub release with notes in the style of
  [v0.2.0](https://github.com/hongsw/llm-os/releases/tag/v0.2.0): what changed,
  the measured numbers with links to the documents behind them, the assets,
  sources and licenses, and known limitations.
- Assets built from the tagged source, with `SHA256SUMS.txt`. **No model files**
  (they are downloaded and checked against `models/SHA256SUMS`).
- Licence obligations: `NOTICE.txt`, and the GRUB source and recipe links when
  the boot ISO is attached ([THIRD_PARTY_LICENSES.md](../THIRD_PARTY_LICENSES.md)).

## 4. Order of work: contracts first

The same rule as everyday changes ([specs/README.md, section 3](../specs/README.md#3-바꾸는-절차)):

1. **Contract PRs first.** Anything that changes a contract (schemas in
   `app/priv/schemas/`, `specs/`, the OpenAPI file, TLA+ models) is merged as a
   contract PR approved by the owner.
2. **Implementation PRs next**, against the merged contract. CI (`test`,
   `contracts`, `tla`) must pass.
3. **Then the release PR**, which only touches release bookkeeping (section 5).

A release never carries a contract change that has not gone through steps 1–2.

## 5. Cutting a release

1. **Pick the commit and the number.** Read `[Unreleased]` in the CHANGELOG and
   decide minor or patch (section 1). Ask the owner; nothing below happens
   without a yes.
2. **Open a release PR** (branch `release/vX.Y.Z`) that:
   - sets `@version` in `app/mix.exs` to `X.Y.Z` (drops `-dev`);
   - moves `[Unreleased]` entries into `## [X.Y.Z] - YYYY-MM-DD` and updates
     the compare links at the bottom;
   - updates the README's "latest release" line if it names a version.
   CI must pass.
3. **Verify from the release PR's source**: `scripts/build.sh all` (or
   `make all`), boot it (`make run` or the VirtualBox reference VM in
   [virtualbox.md](virtualbox.md#기준-구성-reference-configuration)), see
   `LLMOS model_ready` and one chat answer. `make smoke` and `make e2e` do this
   and more for both kernels ([testing.ko.md](testing.ko.md)); what only a person
   can see is still looked at. Record anything that deviates in the release notes.
4. **Owner merges** the release PR.
5. **Owner tags the merge commit** (annotated): `git tag -a vX.Y.Z -m "llm-os vX.Y.Z" <merge-commit>`
   and pushes the tag. Agents and contributors do not create or push tags.
6. **Owner creates the GitHub release** from the tag and attaches the assets
   and `SHA256SUMS.txt`.
7. **Next PR** sets `@version` to the next `-dev` (e.g. `X.(Y+1).0-dev`) and
   opens a fresh `[Unreleased]` section.

## 6. History

| Tag | Commit | Notes |
|---|---|---|
| `v0.1.0` | `61a5458` (merge of #3) | Tagged before this document; `app/mix.exs` said `0.1.0` |
| `v0.2.0` | `e9bb0f7` (merge of #6) | Tagged before this document; `app/mix.exs` still said `0.1.0` (the mismatch this scheme removes) |

Existing tags are not moved or rewritten.
