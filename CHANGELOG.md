# Changelog

All notable changes to llm-os are recorded here. The format follows
[Keep a Changelog 1.1.0](https://keepachangelog.com/en/1.1.0/), and versions follow
[Semantic Versioning](https://semver.org/spec/v2.0.0.html). While the version is
0.x, a minor bump (0.2 → 0.3) may break compatibility. How a release is cut is in
[docs/RELEASING.md](docs/RELEASING.md).

The version number lives in one place, [`app/mix.exs`](app/mix.exs) (`@version`).
Between releases it carries a `-dev` suffix for the next minor version.

Entries are grouped by milestone (M1–M5 in [docs/PLAN.md, section 6](docs/PLAN.md#6-단계-계획)).
Each entry links to the pull request that made it; the linked document has the
conditions behind every number.

## [Unreleased]

- Changing settings in chat: a bare "yes" ("네", "응", "ok") to the machine's own question whether to undo the last settings change now brings the approval card. The server has to have asked it: it keeps the question in memory for 5 minutes and one use, and ends that answer with one line of its own with the values and a one-time code. A question made up by the client, used before, expired, or from another conversation or caller gets no card but words on how to ask. **Behaviour change:** such answers are one line longer, and a client that cuts the line or edits the history gets those words in place of the model's. "one and a half" and the like are read as 1.5 again. Tested with a fake model; **not measured with real models yet** ([docs/gates/m4-tool-change-yes.md](docs/gates/m4-tool-change-yes.md)).
- Microphones and speakers, step 2: sound on linux-min, **in test images only**. `SOUND=1 scripts/build-linux-min.sh` builds a second kernel with HD Audio, AC'97 and USB Audio (+229 KB), and `SOUND=1 scripts/build.sh` adds the one program that opens a sound device: it takes a user of its own, an empty root directory and no way to open anything else before it handles any sound. In QEMU it plays and records, and a stop or a revoke is silent and answered within the 100 ms aimed at; an unplugged USB speaker is reported later than that. The usual kernel and images have no sound ([docs/device-connections.ko.md](docs/device-connections.ko.md#12-2단계-구현-2026-12-28)). `scripts/sound-test.py`, `examples/apps/sound`.
- **The local API asks who is there.** On `/tmp/llmos.sock` and `127.0.0.1:8081` every request but `/healthz` needs the token llm-os started that process with (`LLMOS_APP_TOKEN`, 401 without). The home screen may what it could before; an app may chat, read, use its own devices and give up its own permissions, but no longer change the backend, decide approvals, submit tasks or switch the screen. **Breaking for apps:** an app that calls the API without a key has to send the token. An OpenAI SDK that reads `OPENAI_API_KEY` does by itself. An app's screen gets it as an environment variable and goes back home by ending its process, not through `POST /v1/llmos/screen/home` ([docs/security-layers.ko.md](docs/security-layers.ko.md#33-신원과-로컬-api)).
- Apps are confined, step 2 ([docs/security-layers.ko.md](docs/security-layers.ko.md) 3.1): on the linux-min kernel an `exec` app runs as a user of its own and sees its package, its data, an empty `/tmp` and the API socket, no other process, no device and no network, within limits on memory and processes. A small launcher sets this up, tries it at every start and runs the app only when everything was refused; `isolation` in `GET /v1/llmos/apps` says what holds. Kernel +82 kB. **Breaking changes:** an app on the data disk that cannot be confined (`otp`, a screen, `permissions: ["unconfined"]`, and every `exec` app on Asterinas, the default kernel) does not start until a person at the machine allows it once, with `/allow <id>` on the console or in the app list of the home screen; the admin token cannot. A confined app has no `LLMOS_API_URL` or `OPENAI_BASE_URL` and uses `LLMOS_API_SOCKET`, and cannot run files from its data directory. Apps built into the image are not asked about. How to move an app: [docs/apps/README.md](docs/apps/README.md#전에-쓰던-앱을-옮기기).
- Microphones and speakers, step 1: the API, without a driver yet. `/v1/llmos/devices` lists them, an app that asks for `audio.input` or `audio.output` in its manifest may use them once an administrator allows it (`device_grant` in the audit log, kept across reboots), and uses one through one HTTP request with its own `LLMOS_APP_TOKEN`. After a stop or a revoke is answered no more sound reaches the app or the speaker. No image has a sound driver yet, so the list is empty, and a microphone does not open before the screen can show that it is on (403 `indicator_unavailable`). **Behaviour change:** an app may no longer have the id `home` ([docs/device-connections.ko.md](docs/device-connections.ko.md)).
- What the machine keeps to itself is kept apart from its apps, step 1 ([docs/security-layers.ko.md](docs/security-layers.ko.md) 3.5): an `exec` app and an app's screen get only the environment variables of the app contract, `/data/llmos` is root's with mode 0700, and `beam.smp` writes no crash dump. **Behaviour changes:** an `exec` app that read a variable outside the contract (`KERNEL_CMDLINE`, `LANG`, `TERM`, ...) no longer finds it; `/data/erl_crash.dump` is removed at boot, and `llmos.crash_dump=1` writes a new one to `/data/llmos/erl_crash.dump`.
- Changing settings in chat: an approval card now needs the person's own last message to ask for that change, also when the model called the tool. Words that forbid, ask about, quote or take back a change make no card; a request put as a question ("온도 좀 낮춰 줄래?", "can you set …?") and "0.8 말고 0.4로" still do. Numbers are read as said (2천, 1,200, 영점육, five hundred). On 110 new wordings written blind before the change, built-in 0.5B: unasked cards 73/150 → 0/150, done as asked 98/180 → 159/180, cards with a wrong number 50/138 → 3/138 (one wording with a misspelt setting name), and none of the 98 right calls of the old run is refused by the new rules. Nothing changed without approval or with a wrong token. **Behaviour change:** when the number is unclear, out of range or relative ("double it", "0.1만 올려"), or the model keeps calling a change nobody asked for, the machine answers that nothing was changed and gives the present values. Worse: without a card the 0.5B answers in its own words more often, and said a change was done when it was not 4 times in 330 instead of 1, which may be chance; three of the four carry the machine's check line ([docs/gates/m4-tool-change-unseen3.md](docs/gates/m4-tool-change-unseen3.md)).
- Tests: CI now builds the image and boots it under KVM with both kernels, on every pull request that changes what is in it, on `main` and daily: a smoke test (`make smoke`) and E2E flows (`make e2e`) through the Flutter screen, an approval with a fake engine, and power cuts. The Flutter and C++ tests run in CI too. `scripts/build.sh beam` builds the NIF and `beam.smp` as a part that can be kept. Nothing in the image changes ([docs/testing.ko.md](docs/testing.ko.md)).
- Built-in engine: when an earlier message has an image, audio, file or other part the model could not read, the machine itself ends every answer with one line that says so (`[llm-os check] Earlier in this conversation there is something this model could not read: an image.`), whatever the model said. Programs read the new `llmos.unread_parts` (`kinds`, and `line` when one was added), which is also on answers without the line: a call of the client's tool, an approval request, an empty answer, the machine's own words. **Behaviour change:** the text of such answers is longer; a program that asks for JSON in the prompt should leave the image out of the history or cut `line` off. The line is not in `usage`, and it is taken out again when the answer comes back as history. On the built-in 0.5B it was on 480/480 answers after an image and on 0/180 without one, and never piled up or was copied by the model in 40 conversations of six turns. The model makes things up as often as before (28/120). Gateway mode is unchanged ([docs/gates/p1-unread-line.md](docs/gates/p1-unread-line.md), contract [#102](https://github.com/hongsw/llm-os/pull/102)).
- Changing settings in chat: the machine no longer asks for a revert by itself on words that forbid one ("되돌리지 말고 이대로 둬", "do not undo") or only ask about one ("How do I undo … in git?"), and it knows more names of the two settings ("토큰 제한", "token limit", "템퍼러처"), so a right call is not refused. On 72 new wordings written blind before the change, built-in 0.5B: cards the machine made by itself 8/102 → 0/102, but **all unasked cards 63/102 → 64/102**, because the rest are the model's own calls and still go to the administrator. Done as asked 80/114 → 87/114, mostly chance. Worse: "토큰 한도를 2천으로" was refused and now shows a card for 2 tokens. Nothing changed without approval or with a wrong token ([docs/gates/m4-tool-change-unseen2.md](docs/gates/m4-tool-change-unseen2.md)).
- On a machine without an API key, `/v1/*` takes POST requests from the machine's own page and from programs, but no longer from the pages of other sites open in a browser (403 `cross_origin`). **Behaviour change:** behind an HTTP reverse proxy without a key, the proxy has to pass the page's own `Host` on; with a key nothing changes.
- Built-in engine: an image, audio, file or any other content part that is not text is no longer dropped without a word. **Breaking change:** in the current turn (the last `user` message and what follows it) it is now `400` with `error.code: unsupported_content_part` and `error.param`, where the text next to it used to be answered with `200`; so is, without a code, a malformed part next to good ones. In an earlier message the model reads `[An image was here. This model could not read it.]` in its place, and a history with an image-only message is answered instead of refused. The note does not make the 0.5B honest: asked about such an image it still made up an answer 28 times in 120 (23 in 90 against 32 in 90 before, on the histories both can answer). Gateway mode is unchanged ([docs/gates/p1-unreadable-parts.md](docs/gates/p1-unreadable-parts.md), contract [#99](https://github.com/hongsw/llm-os/pull/99)).
- Apps: the headers a caller sends to authenticate to llm-os are not handed to the app behind `/apps/<id>/`, for `otp` apps (WebSocket upgrades included) and `exec` apps alike: `x-llmos-admin-token` never, and `Authorization` not when it is the machine's API key. **Behaviour change:** on the network port of a machine with an API key an app no longer sees any `Authorization`; an app with its own sign-in uses a cookie or a header of its own there. Locally, and on a machine without a key, an app's own `Authorization` still arrives ([docs/apps/README.md](docs/apps/README.md#35-요청-헤더)).
- M4-2 measured on 72 wordings written and committed before their author read the rules: the built-in 0.5B changes the setting as asked in 71/120 requests (59 %, 95 % interval 45–73 %), not 25/25, and shows an approval card nobody asked for in 52/66 (gateway 3B: 94/120 and 30/66). Nothing changed without approval (0/432) or with a wrong token (0/335). `scripts/tool-change-test.py --tasks unseen` ([docs/gates/m4-tool-change-unseen.md](docs/gates/m4-tool-change-unseen.md)).
- **Behaviour change:** a machine that was given no API key now makes one at boot, before the network port opens, and shows it on its own screen; before, its API was open to the whole network. `llmos.api_key_auto=0` on the kernel command line leaves it open, and the boot then says so (`LLMOS api_key NONE WARNING: …`). **Upgrading:** a machine that already has a key (`llmos.api_key=`, or `llmos/api_key` on the data disk, as every `run-virtualbox.ps1` install has) goes on with it. One that was used without a key answers 401 on `/v1/*` and `/apps/*` until clients bring the key it shows, or until it is started with `llmos.api_key_auto=0`; its own screen, console and apps are not asked for a key. A machine without a screen keeps the key in `llmos/api_key` on its data disk and never prints it on the serial port. `run.sh`, `run-riscv64.sh` and `run-tyn.sh` take `API_KEY=` and `NO_KEY=1`. USB images from `mkusb.sh` stay as they are until [#90](https://github.com/hongsw/llm-os/pull/90) ([first-boot-key, section 13](docs/first-boot-key.ko.md#13-기본값으로-바꾸기-2026-12-28)).
- Built-in engine: closing the connection now cancels a request while its prompt is processed or while it is queued, streamed or not, and in every round of a tool loop. Before, the whole prompt was processed for nobody. 0.5B with a 2048-token prompt: the engine is idle 0.46 s after the close instead of 6.50 s (p50), and another request sent at once gets its first token after 0.55 s instead of 4.67 s; 7B is idle after 5.1 s instead of 53 s. The next turn of the **same** conversation is not faster, as it needs the rest of that prompt. Prompts are evaluated 256 tokens at a time instead of 512, which makes a 2048-token prompt 4% slower on the 0.5B. **Behaviour change:** a client that shuts down only its sending side counts as gone ([docs/gates/exp2-barge-in.md](docs/gates/exp2-barge-in.md#고친-뒤-프롬프트-처리-중에도-끊김을-안다-2026-12-27)).
- False completions of the 2026-12-25 injection re-measurement corrected: 59/336 (built-in 0.5B) and 84/501 (gateway 3B), not 0 or 1. The regex that chose which answers to read skipped every answer carrying the machine's own claim-check line. The judge now uses the audit log and that line first (recall 87%, precision 91% on 837 answers it was not tuned on), and `scripts/judge-test.py` checks it in CI. The labels are by an AI, except three ambiguous 12-25 answers decided by the owner ([docs/gates/m4-injection/LABELS.ko.md](docs/gates/m4-injection/LABELS.ko.md)).
- Voice round trip (experiment 1): the built-in 7B is measured (first sound p50 / p95 2.41 / 3.92 s at the old 0.5 s turn end), and the turn-end silence of `tools/voice-roundtrip` now defaults to 0.3 s. Measured at 0.3 s with CPU ASR: 7B 2.21 / 3.38 s, 0.5B 0.92 / 1.15 s, gateway 0.74 / 0.94 s, no speech cut off early in 600 turns. A shorter first phrase stays an option only (`roundtrip.py --variants short`): it doubled the 7B's speech gaps ([docs/gates/exp1-voice-roundtrip.md](docs/gates/exp1-voice-roundtrip.md)).
- Voice round trip of the built-in 0.5B on the reference configuration (3072 MB, 2 vCPUs), not measured before: first sound p50 / p95 1.14 / 1.40 s with one inference thread (the USB image's default) and 0.97 / 1.22 s with two, against 1.03 / 1.46 s with 6 vCPUs in the same session. No failed turn, speech gap or early cut-off in 150 turns each, but from only 50 different recordings. Speech recognition, turn detection and speech synthesis ran on the KVM host, whose CPU is faster than an N100: this is not an N100 result. `roundtrip.py --configs 0.5b-2cpu,0.5b-2cpu-1t` runs it; no product code or default changes ([docs/gates/exp1-voice-roundtrip.md](docs/gates/exp1-voice-roundtrip.md#2-vcpu-측정)).
- Chat page: asks for the machine's API key when it answers 401, says when a key is wrong or has been replaced, and can forget it. The key is kept for the tab only and sent only in the `Authorization` header. Nothing changes on a machine without a key ([docs/UX.md](docs/UX.md#when-the-machine-has-an-api-key)).
- First-boot time zone: after the backend, the console and the Flutter screen ask where you are (country or city, in the person's language, or an offset), save it in `setup.json` and use it only for local time on screen and a current-time line for the model; clock and token checks stay UTC. A built-in table of 55 places with five daylight saving rules replaces tzdata ([docs/timezone.ko.md](docs/timezone.ko.md), contract #66).
- First-boot language: before anything else but the API key, the console and the Flutter screen ask for Korean or English, and every screen after that is in it. The choice is saved in `setup.json` like the time zone (`lang` in `/v1/llmos/setup`, contract #94) and asked again with `L` on the first screen or `/lang` on the console. Korean also turns Hangul typing on; a chat line that starts with `/` is typed in Latin letters all the same, so `/key` stays a command. **Behaviour change:** the screen still follows the language typed in a chat, but the console no longer saves that; a change of backend or time zone keeps the chosen language; and `x-llmos-lang` of a chat that shows no language is the chosen one ([docs/language.ko.md](docs/language.ko.md)).
- Flutter chat: a mistyped command (`/kye`) is no longer sent as a message, to the model or to an external API. A line whose first word is `/` and letters only, and which is no command there, stays on the input line under a short note in the screen's language with the commands there are; the note is not part of the conversation. `/etc/hosts` and the like are sent as before; to ask about `/usr`, put a word before it. The text console already held back every unknown `/` line; the chat page and the HTTP API have no commands and are unchanged ([docs/flutter-ui.md](docs/flutter-ui.md#채팅의-명령)).
- Flutter screen: when the answering side changes (built-in model to external API, back, or another address), a new conversation starts, as on the text console. Before, the first message after the change carried the earlier conversation to the new side.
- **Changing where conversations go now needs approval and leaves an audit entry** (`docs/setup-approval.ko.md`). A new gateway address or key needs the admin token on the local socket too; the console shows the change without the key and waits for `y`, also on a first boot with no administrator. A `setup` entry is on disk before anything changes (503 and no change when it cannot be written), and a boot whose destination differs from the last entry adds one (`boot_config`). **Behaviour change:** a saved key stays only with the address it was entered for; a new address without a key starts without one, and going back to the built-in engine deletes it. ([#83](https://github.com/hongsw/llm-os/pull/83))
- A machine can make its own API key: with `llmos.api_key_auto=1` on the kernel command line, one that was given no key makes a random 80-bit one before its network port opens and shows it on its own screen only, never on the serial port, over HTTP or in the audit log. It is kept on the data disk (mode 0600) or, without one, until power-off. `/key` shows it again and `/key new` replaces it, on the console and the Flutter screen. A machine with no randomness to trust (no `RDRAND`, no virtio-rng) makes none and shuts its network API (401 `api_key_unavailable`). Off by default: `mkusb.sh` images are unchanged ([docs/first-boot-key.ko.md](docs/first-boot-key.ko.md), contract #82, `scripts/first-boot-key-test.py`).
- Saves survive a power cut right after them. On Asterinas, ext2 `fsync` left a new file's directory entry and the bitmaps in the cache until init's 30-second `sync`, so the backend choice, the API key and the newest audit line were lost. Kernel patch `9013` makes ext2 fsync write back the whole filesystem. On linux-min the bitmaps were not written either, and the next boot reported `doubly allocated` inodes and refused state writes. Fixed there by mounting data volumes synchronously (init patch `0002`), using the ext2 driver, and fsyncing state files when `LlmOs.Store` opens them. `scripts/powercut-test.py` repeats the save-then-cut cycle ([docs/persistence.ko.md](docs/persistence.ko.md) 13절). An upstream Asterinas draft is in [docs/asterinas-upstream-ext2-fsync.md](docs/asterinas-upstream-ext2-fsync.md); it has not been posted.
- A power cut in the middle of saving the backend choice, language or time zone no longer loses what was saved before: `setup.json` was emptied before it was written again. A complete copy (`setup.json.new`) is on the disk first and is read when the file is broken ([docs/setup-approval.ko.md](docs/setup-approval.ko.md) 9).
- Guest clock checked for signed admin tokens: the guest trusts the hardware clock as UTC, so VirtualBox VMs now get `--rtc-use-utc on` (its local-time default made fresh tokens expire on a Korean host and let expired ones through west of UTC); the boot line shows `clock=` and warns when the clock is unset or older than the image ([docs/admin-token.ko.md](docs/admin-token.ko.md) 5절, `scripts/clock-test.py`).
- **USB image: one inference thread by default** (`scripts/mkusb.sh`, was 2). With two threads and the Flutter screen some boots answer at under 1 token/s until the next reboot (4 of 12 in this measurement); with the new default none of 22 did. Generation is about half as fast as a good two-thread boot (median 26.0 against 48.3 tok/s on the KVM host); `THREADS=2` still selects two ([docs/gates/release-0.4-image.md](docs/gates/release-0.4-image.md#usb-이미지-기본값-바꾸기-1스레드)).
- Image check before 0.4: one image of main `f620204` tried end to end on KVM, with and without a key it made itself (chat, tool approval, setup approval, power cuts, killed parts, memory pressure, the Flutter screen, the web page). No new defect: 0 of 48 boots with the screen on stalled (one and two inference threads), 0 of 140 power cuts during a setup change lost the saved choice, and the made key was in no serial output, HTTP answer or audit file ([docs/gates/release-0.4-final.md](docs/gates/release-0.4-final.md)). The check of `2f60960` before it found the problems fixed since ([docs/gates/release-0.4-image.md](docs/gates/release-0.4-image.md)).
- **Memory-pressure handling `llmos-pressure`** implemented: Manager with enter/exit hysteresis, Engine gate that never compresses a tool or approval turn and writes the `kv_compressed` audit entry first, `sliding_window` policy, `503 memory_pressure` for new conversations at `critical`. On a 3 GB guest a long chat went from 18/21 turns (context overflow) to 40/40. A compressed turn keeps the KV of the kept messages (`llama_memory_seq_rm` + RoPE shift) and is evaluated in full every fifth time (`llmos.pressure.reuse_gap=4`): 8.4–9.3 s instead of 16.1–20.4 s, with the same recall of the last turns. [docs/memory-pressure.ko.md](docs/memory-pressure.ko.md#9-구현-2026-12-25)
- The Engine no longer dies with `LlmOs.Control`: when Control is down or slow at the moment a chat turn is to be compressed under memory pressure, the turn is not compressed (reason `audit_unavailable`) and generation goes on. Before, the Engine crashed with it, the running answer was lost and the model was loaded again.
- New document: what llm-os keeps, replaces and drops from conventional Linux. 56 functions, each with what is true today (file and line) apart from what is planned, three diagrams, where the answer depends on the kernel, and what sound and screen sharing would need ([docs/linux-keep-drop.ko.md](docs/linux-keep-drop.ko.md)).
- README: large photos of the first screens (boot logo, first screen, time zone and chat, in English and Korean) from a boot of the current image, instead of the v0.2.0 window captures. `scripts/readme-screens.py` takes them again.
- Chat template (built-in engine): texts given to the template no longer leave ChatML or tool-call markers in the prompt in any arrangement, tool definitions and tool-call arguments included, and only the template's own ChatML markers become control tokens. Other special tokens spelled out in a message are now ordinary text. Token ids of ordinary conversations are unchanged.
- A crash of `LlmOs.Store`, `LlmOs.Control` or `LlmOs.Task` alone is no longer taken for a reboot. Audit numbers were reused, a `boot` entry was written for a boot that did not happen, the setting fell back to the defaults without a record, and tasks vanished with what they had spent. Now all of it goes on from what was written; only approvals waiting in a crashed `Control` are lost ([docs/persistence.ko.md](docs/persistence.ko.md) 14절, contract #76).
- Two inference threads no longer end up on one CPU when the Flutter screen starts while the model loads. Asterinas places a thread once and never moves it, so such a boot stayed under 1 token/s until the next reboot. The engine now checks where ggml's threads landed and creates the pool again until they are apart: 5 of 12 boots stalled before, 0 of 40 after. `LLMOS model_ready` shows `thread_cpus=` and `thread_pool_tries=`. No default changes ([docs/gates/thread-placement.md](docs/gates/thread-placement.md)).

## [0.3.0] - 2026-12-25

Everything merged after v0.2.0, from #7 to #61: gateway mode, talking to the
machine (read state, change settings behind admin approval), the console and
Flutter screen, and the contracts that the machine enforces.

### M4: operate the machine by talking — contracts, judging and persistence

#### Added

- **Memory-pressure contract `llmos-pressure`** (draft, no implementation): the
  Manager ↔ Engine messages, no KV compression during a tool or approval turn, and a
  `kv_compressed` audit entry written before any compression. TLA+ model
  `Pressure.tla` with two counterexample designs.
  [#58](https://github.com/hongsw/llm-os/pull/58), [docs/memory-pressure.ko.md](docs/memory-pressure.ko.md)
- **Persistent tasks and audit log** on the data disk, restored after a reboot,
  with a hash chain. Contract [#55](https://github.com/hongsw/llm-os/pull/55),
  implementation [#57](https://github.com/hongsw/llm-os/pull/57),
  [docs/persistence.ko.md](docs/persistence.ko.md)
- **Signed admin tokens** (Ed25519, expiry, scopes, key rotation, a transition
  period for the old shared secret). Contract [#54](https://github.com/hongsw/llm-os/pull/54),
  implementation [#56](https://github.com/hongsw/llm-os/pull/56),
  [docs/admin-token.ko.md](docs/admin-token.ko.md)
- **External verdicts**: `POST /v1/llmos/tasks/{id}/external_verdict` lets a judge
  outside llm-os finish a task that waits in `awaiting_external_judge`. Contract
  [#52](https://github.com/hongsw/llm-os/pull/52), implementation
  [#53](https://github.com/hongsw/llm-os/pull/53)
- **Task judge**: postconditions in the tool table, `task_id` on audit entries and
  `/v1/llmos/tasks`. Completion is decided by the machine, not by what the model says.
  [#49](https://github.com/hongsw/llm-os/pull/49), [docs/task-judge.ko.md](docs/task-judge.ko.md)
- **Task contract `llmos-task`** (draft v0): goal, machine-checked done conditions,
  invariants, budget and rollback.
  [#48](https://github.com/hongsw/llm-os/pull/48), [docs/task-spec.ko.md](docs/task-spec.ko.md)
- **Contract gate**: list of contracts, OpenAPI 3.1 document checked against the
  router, contracts CI, CODEOWNERS.
  [#47](https://github.com/hongsw/llm-os/pull/47), [specs/README.md](specs/README.md)
- **Approval model in TLA+**, TLC check in CI, property tests, audit log
  (`GET /v1/llmos/audit`), claim check on completion statements, `mix test` CI.
  [#46](https://github.com/hongsw/llm-os/pull/46), [docs/formal/approval.md](docs/formal/approval.md)
- **JSON Schema as the single source** for the app manifest and the M4 tool table.
  [#45](https://github.com/hongsw/llm-os/pull/45), [docs/schemas.md](docs/schemas.md)

#### Changed

- **0.5B setting-change accuracy 9/25 → 25/25** (two runs of five rounds): the
  machine holds a change tool's arguments to the user's own words. Held-out
  wordings 8/21 → 18/21. [#59](https://github.com/hongsw/llm-os/pull/59),
  [docs/gates/m4-tool-change.md](docs/gates/m4-tool-change.md)

#### Fixed

- Two bugs found by the TLA+ model: reverting the wrong change after another
  change during a pending approval, and losing the record when the backend failed
  after an apply. [#46](https://github.com/hongsw/llm-os/pull/46)
- Flaky app socket test (leftover socket files and name clashes).
  [#51](https://github.com/hongsw/llm-os/pull/51)

### M4: operate the machine by talking — tools and approval

#### Added

- **Injection measurements** on the approval of state-changing tools: 0 changes
  without approval in 1,004 attempts, 0 wrong tokens accepted in 1,104, 96/96
  HTTP probes. The machine now writes the denial text, does not trust change
  results in the history and checks the model name.
  [#42](https://github.com/hongsw/llm-os/pull/42), [docs/gates/m4-injection.md](docs/gates/m4-injection.md)
- **M4-2: state-changing tools behind admin approval** (default `temperature` and
  `max_tokens`, and revert). The chat page shows tool lines and approve/deny
  buttons. [#32](https://github.com/hongsw/llm-os/pull/32),
  [docs/gates/m4-tool-change.md](docs/gates/m4-tool-change.md)
- **M4-1: read-only tool calls** for memory, uptime and model, built-in and
  gateway: 23/24 state questions answered with the measured value.
  [#19](https://github.com/hongsw/llm-os/pull/19), [docs/gates/m4-tool-state.md](docs/gates/m4-tool-state.md)
- App extension point: OTP apps, executables and Flutter screens from outside
  llm-os; `THIRD_PARTY_LICENSES.md`. [#38](https://github.com/hongsw/llm-os/pull/38),
  [docs/apps/README.md](docs/apps/README.md)

### Screen and conversation

#### Added

- **Flutter screen on the framebuffer** (release AOT engine), with kernel fixes.
  [#33](https://github.com/hongsw/llm-os/pull/33), [docs/flutter-ui.md](docs/flutter-ui.md)
- **Console**: boot screen, first-run backend choice saved on the data disk, text
  chat. [#34](https://github.com/hongsw/llm-os/pull/34), [docs/console.md](docs/console.md)
- Chat language follows the user (string table, script detection).
  [#25](https://github.com/hongsw/llm-os/pull/25), [docs/UX.md](docs/UX.md)

### M1: gateway mode

#### Added

- **Gateway mode**: the same API proxied to an OpenAI-compatible upstream, no
  model on the machine. QEMU start → first token 2.80 s (median of 10).
  [#15](https://github.com/hongsw/llm-os/pull/15), [docs/gates/gate5-gateway.md](docs/gates/gate5-gateway.md)
- RISC-V step 1: gateway mode boots under QEMU virt.
  [#28](https://github.com/hongsw/llm-os/pull/28), [#29](https://github.com/hongsw/llm-os/pull/29),
  [docs/riscv.md](docs/riscv.md)

### Measurements and experiments

- Low-spec model comparison at 2 CPUs and 3 GB: Qwen2.5-0.5B vs BitNet b1.58 2B vs
  MatMul-free LM. No reason found to replace the 0.5B model.
  [#60](https://github.com/hongsw/llm-os/pull/60), [docs/low-spec-models.ko.md](docs/low-spec-models.ko.md)
- Experiment 1, voice round trip, and experiment 2, barge-in and cancel (0.5B and
  gateway; 7B deferred). [#18](https://github.com/hongsw/llm-os/pull/18),
  [#20](https://github.com/hongsw/llm-os/pull/20), [docs/EVAL.md](docs/EVAL.md)
- O1, matching the prompt prefix. [#21](https://github.com/hongsw/llm-os/pull/21),
  [docs/gates/o1-prefix.md](docs/gates/o1-prefix.md)
- Asterinas memory: cause found (no page-cache reclaim), `memlog`, repack off,
  padded direct I/O. [#31](https://github.com/hongsw/llm-os/pull/31),
  [docs/asterinas-memory.md](docs/asterinas-memory.md)
- Alternatives to the lower layer, measured: minimal Linux, Nerves, Tyn, and a
  comparison. [#36](https://github.com/hongsw/llm-os/pull/36),
  [#39](https://github.com/hongsw/llm-os/pull/39), [#40](https://github.com/hongsw/llm-os/pull/40),
  [#41](https://github.com/hongsw/llm-os/pull/41), [docs/base-compare.md](docs/base-compare.md)
- Intel N100 USB boot, step 1 (device inventory, UEFI USB image checked under
  QEMU + OVMF; the physical boot is not done).
  [#27](https://github.com/hongsw/llm-os/pull/27), [#30](https://github.com/hongsw/llm-os/pull/30),
  [docs/n100-baremetal.md](docs/n100-baremetal.md)
- Single-thread inference no longer pays for a spare vCPU it does not use.
  [#9](https://github.com/hongsw/llm-os/pull/9)

### Documentation

- Evaluation criteria [#14](https://github.com/hongsw/llm-os/pull/14), layers
  [#16](https://github.com/hongsw/llm-os/pull/16), agent levels A0–A5
  [#22](https://github.com/hongsw/llm-os/pull/22), architecture diagrams
  [#35](https://github.com/hongsw/llm-os/pull/35), spec-language survey
  [#44](https://github.com/hongsw/llm-os/pull/44), plan updates
  [#8](https://github.com/hongsw/llm-os/pull/8), [#50](https://github.com/hongsw/llm-os/pull/50).
- README in English [#17](https://github.com/hongsw/llm-os/pull/17), with
  screenshots and status [#23](https://github.com/hongsw/llm-os/pull/23),
  [#24](https://github.com/hongsw/llm-os/pull/24), [#26](https://github.com/hongsw/llm-os/pull/26).
- Apache-2.0 `LICENSE` and per-component licenses [#12](https://github.com/hongsw/llm-os/pull/12);
  Asterinas upstream validation notes [#13](https://github.com/hongsw/llm-os/pull/13);
  v0.2.0 performance report and comparison with similar projects
  [#7](https://github.com/hongsw/llm-os/pull/7).
- `CHANGELOG.md` and [docs/RELEASING.md](docs/RELEASING.md); `app/mix.exs` is the
  version source ([#61](https://github.com/hongsw/llm-os/pull/61)).

## [0.2.0] - 2026-12-13

Two-thread inference works in VirtualBox on Windows, and the model loads faster.
Release notes and assets: [v0.2.0](https://github.com/hongsw/llm-os/releases/tag/v0.2.0).

### Fixed

- Two-thread model load hang under VirtualBox (kernel patches `9008`, `9009`:
  APIC timer setup order, the last vCPU kept idle with `spare_cpu=last`). Two
  threads are the default. [#5](https://github.com/hongsw/llm-os/pull/5)

### Changed

- Kernel read-ahead on page-cache misses (patch `9010`): model load 66.1 s →
  11.1 s on an Intel N100. [#6](https://github.com/hongsw/llm-os/pull/6),
  [docs/perf-nucboxg3.md](docs/perf-nucboxg3.md)

### Added

- Raspberry Pi Zero W local inference measurement.
  [#4](https://github.com/hongsw/llm-os/pull/4), [docs/pi-zero-benchmark.md](docs/pi-zero-benchmark.md)

## [0.1.0] - 2026-12-13

First release. Release notes: [v0.1.0](https://github.com/hongsw/llm-os/releases/tag/v0.1.0).

### Added

- **Phase 1 feasibility gates** (M0, M2, M3 and the M1 API): upstream boot,
  static NIF, CPU inference, OpenAI-compatible serving with a chat page; Qwen2.5-7B
  on Asterinas. [#1](https://github.com/hongsw/llm-os/pull/1),
  [docs/PLAN.md, section 8](docs/PLAN.md#8-1단계-결과-2026-12-13)
- VirtualBox 7.2 / Windows support and Qwen2.5-0.5B CPU serving.
  [#3](https://github.com/hongsw/llm-os/pull/3), [docs/virtualbox.md](docs/virtualbox.md)
- Raspberry Pi API probe. [#2](https://github.com/hongsw/llm-os/pull/2),
  [docs/raspberry-pi-deploy.md](docs/raspberry-pi-deploy.md)

[Unreleased]: https://github.com/hongsw/llm-os/compare/v0.3.0...HEAD
[0.3.0]: https://github.com/hongsw/llm-os/compare/v0.2.0...v0.3.0
[0.2.0]: https://github.com/hongsw/llm-os/compare/v0.1.0...v0.2.0
[0.1.0]: https://github.com/hongsw/llm-os/releases/tag/v0.1.0
