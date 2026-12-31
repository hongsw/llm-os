# Knowledge write authority and audit contract addendum

Status: proposal, not an implemented permission. Complements the approved
`llmos-knowledge.draft.yaml` contract. No new HTTP endpoint is proposed.

The approved contract requires scoped administrator approval and audit records
for source mutations. Existing signed administrator tokens allow only `approve`,
`setup`, `tasks.submit`, `tasks.verdict`, and `devices`; none authorizes document
writes. Existing audit schemas likewise have no knowledge mutation entry.
Reusing device or setup authority would broaden those permissions silently.

## Authority

Add `knowledge.write` to the administrator-token scope enum. Require this scope
for PUT and DELETE `/v1/llmos/knowledge/sources/{id}`, including local home-screen
requests. Existing API authentication remains necessary. A signed token with
`sub` may restrict this scope to that source ID; without `sub`, it permits writes
to any valid source ID. Existing shared administrator-secret compatibility keeps
its existing all-scope meaning. Merely holding an application token grants no
write authority. Read routes keep existing authenticated read access.

No endpoint grants this scope or changes providers. Administrators issue signed
tokens with the established tooling. Provider destinations remain boot settings.

## Audit

Add audit change `knowledge_source` with a `knowledge_source` object containing:

- `operation`: `put` or `delete`.
- `id`: the validated source ID.
- `previous_revision`: previous active revision, or null for creation.
- `revision`: newly committed revision, or null for deletion.

Use the existing audit envelope and administrator token metadata. Do not record
source title/body, entities, vectors, generated wiki text, audio, credentials or
provider addresses. A refused authorization or stale compare-and-swap must not
produce a successful-mutation record. Failure to durably record a mutation must
prevent acknowledging it or exposing it as active. Recovery must not expose a
new revision without its audit record; implementation tests must inject crashes
between journal, source-state and acknowledgement boundaries.

## Required implementation checks

Reject API-key-only writes, unrelated scopes and source-bound tokens targeting a
different source. Accept matching authority. Preserve current device/setup
permissions. Check audit redaction and persistence failure handling, concurrent
compare-and-swap, source deletion, and restart recovery. No microphone or speaker
is activated by these permissions.
