# Uploaded speech and client-side RAG

These APIs never open a microphone or play audio. Keep the existing device
permission/indicator flow for a client that explicitly records or plays sound.
The example takes an already supplied PCM WAV and writes an output WAV.

Configure `llmos.providers_file=/path/providers.json` at boot. The file maps
public model aliases to fixed provider destinations, for example (replace ports
with operator-selected private services):

```json
{
  "speech-stt": {"kind":"stt", "url":"http://127.0.0.1:9001/stt"},
  "speech-tts": {"kind":"tts", "url":"http://127.0.0.1:9001/tts", "voices":["F1"]},
  "embedding": {"kind":"embed", "url":"http://127.0.0.1:9002/embed", "dimensions":1024},
  "reranking": {"kind":"rerank", "url":"http://127.0.0.1:9003/rerank"}
}
```

An optional `key_file` belongs to that configured provider only. It is never
returned or replaced by a client Authorization header. There is no provider
configuration endpoint or redirect/fallback. Providers sharing an origin share
one admission slot. The deadline is 120 seconds, upstream response limit 12 MB.
Transcription currently accepts uncompressed 16/24/32-bit PCM WAV, one or two
channels, 8–96 kHz, at most 30 seconds; other formats fail `unsupported_audio`.

Provider wire adapters: TEI `/embed` receives `inputs`; `/rerank` receives
`query,texts`. Speech receives `audio,lang` or `text,lang,voice` and returns
`text` or base64 `audio`. These adapters run outside the OS image. A malformed
response, dimension mismatch, unknown alias/voice or upstream error fails closed.
Disconnect closes only that request's upstream socket, discards its output, and
releases the origin slot. Provider-side CPU inference may still finish.

## Knowledge reads and authorized writes

PUT/DELETE require API authentication plus `knowledge.write` administrator authority.
A source-bound signed token only authorizes its matching ID. Persistent source
storage and disk audit must be enabled by the operator. See
[write, recovery and invalidation behavior](../../docs/knowledge-write.ko.md).

For read-only integration, an operator may provide an existing immutable synthetic
snapshot at boot via `llmos.knowledge_snapshot_file`. Format:

```json
{"sources":{"example":{"title":"Example", "text":"Original source",
"revision":"existing-version", "entities":[], "edges":[],
"wiki":{"source_revision":"existing-version", "markdown":"Generated summary [example@existing-version]", "model":"configured-llm-alias"}}}}
```

No source is fetched automatically. At most 32 sources and 8 MB are loaded.
Read APIs expose original text/revision, matching generated wiki, and typed paths
of up to four relations. If the snapshot file changes or disappears, reads fail
with `index_unavailable` rather than serving stale content. This fixture import
is not a source mutation API, production ingestion pipeline, or implementation
of the pending transactional write/audit contract. Writable operation uses a separately configured durable knowledge directory.

The CLI requires explicitly named source IDs: no new server list/search/RAG API
is introduced. It chunks source text, embeds batches, reranks candidates, reads
wiki and optional graph paths, and calls the existing chat endpoint. It re-reads
all used source versions before and after the answer and after speech synthesis;
if any changed or disappeared it does not write the WAV or print the answer.
Generated wiki pages are never independent factual authority. Low relevance and
no graph evidence use a fixed no-evidence answer without an LLM call.

```sh
python3 client.py --key-file /private/api-key --audio question.wav --output echo.wav --language en
python3 client.py --key-file /private/api-key --audio question.wav --output answer.wav --mode rag --source aurora --source hanbit --graph-start aurora
```

`--base` selects the llm-os API, not an upstream provider. A configured gateway
model may be used, or pass `--llm-model` with the operator-selected model name.
Ctrl-C abandons the current connection; it does not cancel another client's turn.
No physical microphone/speaker or human listening quality is covered by the
synthetic test fixtures. Rerank threshold 0.1 is a demonstration heuristic, not a
calibrated confidence estimate. Backend/API errors are reported without raw URLs.

Empty final content fails with `empty_answer`; a length-limited final answer fails
with `truncated_answer`. Neither is synthesized or replaced with provider reasoning,
and the client does not retry automatically. Error diagnostics contain only an
allowlisted finish reason and bounded prompt/completion token counts. The default
output budget is 1024; `--max-tokens 4096` is available only when that budget is
permitted by the operator. One coordinated English test needed 1270 completion
tokens and finished with `stop` at a 4096 budget. The preceding trial had no
usable final content, and its operator reported hitting the 1024-token limit;
that trial did not retain finish-reason/usage metadata. This is a per-request choice, not a provider configuration change.

Use `--history-file /private/conversation.json` to continue a conversation across CLI calls. Changed or deleted evidence invalidates its dependent turn and every later turn before context is reused.
