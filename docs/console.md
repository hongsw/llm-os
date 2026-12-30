# The console: boot screen, first screen, chat

[한국어 요약](#한국어-요약) below.

On a machine with a screen and a keyboard, llm-os no longer stops at log lines. It shows a logo and short, aligned stage lines, then asks once how to answer, saves the answer on the data disk, and from then on boots straight into a text chat on the console. The HTTP API (`/v1/*`) and the chat page at `/` are unchanged and run at the same time.

Since PR #33 the GUI is the Flutter screen ([flutter-ui.md](flutter-ui.md)) whenever the image has `/opt/flutter` and a framebuffer. This console is then the fallback: it is the screen with `llmos.ui=console`, without a framebuffer, or when Flutter fails to start, and it keeps running on the serial port in every case. The boot screen below stays visible until Flutter's first frame.

Where the console sits among the other parts: [architecture.md](architecture.md) (diagrams, Korean).

| Boot | First screen | Local model | API | Next boot |
|---|---|---|---|---|
| ![](images/console-qemu-boot.png) | ![](images/console-qemu-first-screen.png) | ![](images/console-qemu-chat-local.png) | ![](images/console-qemu-chat-api.png) | ![](images/console-qemu-second-boot.png) |

QEMU (`scripts/console-test.py`), 800x600 framebuffer. VirtualBox results: [virtualbox.md](virtualbox.md#console-keyboard-and-first-screen-2026-12-19).

## Boot screen

The screen is 800x600 with an 8x8 font: **100 columns, 75 rows**. Every line is kept inside 100 columns.

```text
     ##  ##
     ##  ##   ## ####  ####              ########     #########
     ...
     boot straight into an LLM                                 v0.1.0

[init] init     elixir_unikernel /init, uptime 0.978 s
[init] net      eth0 10.0.2.15/24 gw 10.0.2.2 dns 100.100.100.100 (kernel dhcp)
[init] data     /dev/nvme0n1 mounted on /data (ext2, rw, sync, label llmos-models)
[init] exec     /rel/erts-17.1/bin/beam.smp  mode=app  on_exit=reboot


LLMOS starting     uptime=3.62  otp=29  elixir=1.20.4
LLMOS nif          loaded  add(40,2)=42  echo=ok  llama=true  avx2=true  threads=2
LLMOS backend      builtin
LLMOS keyboard     /dev/tty1  raw  echo=console
LLMOS listening    port=8080  uptime=3.83
LLMOS model_ready  uptime=13.52  load_ms=9828  name=qwen2.5-0.5b-instruct
```

- The logo and the `[init]` layout come from `builder/init-patches/0001-boot-screen.patch`, applied to the upstream `/init` at image build time (the submodule is not changed). It clears the screen first, so the logo is at the top even after the kernel's VT switch. `llmos.banner=off` skips the logo.
- `LLMOS <key> <fields>`: the key is padded to 12 columns, fields are `key=value` separated by two spaces, and a line longer than 100 columns continues on the next line under the fields (`LlmOs.System.boot_line/2`). Scripts that read these lines should allow more than one space (`LLMOS listening\s+port=`).
- Detail that used to be printed in full (the NIF info map, model paths, `meminfo`, llama.cpp warnings such as "control-looking token") is now debug output. `llmos.verbose=1` shows it again.

## First screen and the saved choice

The first question of a machine is the language ([language](language.ko.md)):

```text
Language / 언어

  1  한국어 (Korean)
  2  English

1, 2 + Enter
```

A greeting in either language does too; an empty line asks again. The choice is saved, and every question after it is in that language. `/lang` in the chat asks again. What is typed in the chat still switches the prompts, for this boot only. Nothing but the console waits for the answer: HTTP and the engine are up.

When no backend is given on the kernel command line and nothing is saved, the console then says `hi.` and asks:

```text
  1  Connect to an AI API      (OpenAI-compatible: URL, model, API key)
  2  Run a model on this machine (from the data disk)
```

- **1** asks for the base URL, then the API key (shown as `*`), shows where conversations will go, without the key (`built-in engine → http://10.0.2.2:11434/v1, key set`), and waits for `y`. Only then is it written to the audit log and saved, and the server asked for its models (`GET /models`, 15 s timeout; Enter takes the first). At the console that confirmation is the approval, also on a machine with no administrator yet ([setup-approval](setup-approval.ko.md)). Going from an API back to **2** asks the same way.
- **2** uses the `.gguf` on the data disk. With several it asks which; with none it says where to get one (`make model model-volume`: Qwen2.5-0.5B, about 400 MB, or 7B, about 4.7 GB) and goes back to the menu.
- Typing anything else is taken as a greeting: the console follows the person's language (Hangul → Korean, per [UX.md](UX.md)) and asks again in it.

The choice is written to `<data>/llmos/setup.json` (backend, URL, model, language). The key goes to `<data>/llmos/upstream_api_key`, mode 0600, never into `setup.json`, the screen or the log. A key stays only with the address it was entered for: a new address without a key starts without one. Both are fsynced: a hard power-off right after the choice keeps it (on Asterinas since kernel patch 9013; before it, the new file's directory entry waited for init's 30-second `sync`. Checked with `scripts/powercut-test.py`, [persistence.ko.md](persistence.ko.md) 13절). The next boot says `hi again.` and goes straight to the chat.

After the backend the console asks where you are (a country, a city or an offset) once and saves the time zone in the same file; `/tz` asks again. It is only for showing local time and telling the model the current time; the clock stays UTC ([timezone](timezone.ko.md)).

To choose again: `/setup` in the chat, or boot once with `llmos.setup=1` (from the language on). The command line still wins: with `llmos.backend=` or `llmos.upstream=` the saved choice is ignored, `/setup` says so and `llmos.setup=1` does nothing.

## Chat

```text
Answering with: built-in  qwen2.5-0.5b-instruct
Type and press Enter.  /new new chat  /setup change  /lang language  /tz time zone  Ctrl-C stop
```

Answers stream as they are generated, followed by `(N tokens, X tok/s)` (built-in) or `(N pieces in X s)` (API). `Ctrl-C` stops an answer. The conversation is kept until `/new`. A line that starts with `/` is always a command and is never sent; an unknown one shows the help line. To ask about a path, put a word before it (`what is /etc/hosts`). The built-in path uses the same engine and chat template as `/v1/chat/completions`; the API path posts `stream: true` to `<url>/chat/completions` and reads the SSE stream.

## The machine's API key

Unless `llmos.api_key_auto=0` ([first-boot-key](first-boot-key.ko.md)): a machine that was given no key for its network API makes one, and the boot that made it starts with a page that shows the key and the address to open, until Enter.

- `/key` shows it again. `/key new` asks, then makes another; the old one is refused at once.
- The key is drawn on the machine's own screen (`/dev/tty1`, `LlmOs.KeyScreen`) and never written to stdout, so it is not on the serial line or in its log. `/key` typed on the serial line also shows it on the screen only. Without a framebuffer it is shown nowhere.
- The kernel's copy of the serial console (patch `9006`) draws on the same framebuffer from its own text buffer and would wipe the page when it scrolls, so the page is drawn again four times a second until it is closed.

## Apps that need a permission

`/apps` lists the apps, what each one is doing, and whether it is confined. One that cannot be confined does not run until a person here allows it ([docs/apps/README.md](apps/README.md#허락하고-거두기)): `/allow <id>` says what that means and asks for `y`; `/disallow <id>` takes it back. Both work on the serial line and on the keyboard, and the choice is kept on the data disk.

## Input: keyboard and serial

Two inputs are read at the same time, and either can be used at any point:

- **Keyboard** (PS/2 i8042, virtio-input). The kernel delivers keys to the active virtual terminal, `/dev/tty1`, not to `/dev/console`. The app opens `/dev/tty1` itself, sets it to non-canonical mode with no echo (a small NIF, `native/llmos_nif/src/tty.rs`), and echoes what it accepts to the console. Checked in QEMU (`sendkey`) and VirtualBox 7.2 (`keyboardputstring`); the serial log shows `LLMOS keyboard /dev/tty1 raw echo=console`.
- **Serial** (`ttyS0`, beam's stdin). Also switched to non-canonical, no echo. Asterinas's canonical line discipline drops every byte ≥ 0x80 (it accepts 0x20–0x7e only), so in canonical mode UTF-8 input such as `안녕하세요` or `café` arrived empty or cut. Line editing is done in Elixir instead (`LlmOs.Console.LineEditor`: Backspace by character, two columns for Hangul, Ctrl-U, Ctrl-C, escape sequences ignored, the key prompt echoes `*`).

`llmos.console=off` turns the console off (the image then behaves as before: logs, HTTP only). The console starts only in `uniapp.mode=app`.

## Hangul on the screen (plan, not in this change)

The framebuffer console has an 8x8 ASCII font. Korean replies are correct on the serial line and in the API, but show as blanks on the screen (see the Korean turn in [console-qemu-chat-korean.png](images/console-qemu-chat-korean.png); also [n100-baremetal.md](n100-baremetal.md)). The plan:

1. Draw wide characters in two cells. The kernel console (patch `9006`) already tracks cells; a glyph lookup that returns a 16x16 bitmap for U+AC00–U+D7A3 and draws it over two 8x16 cells needs the font to move to 8x16 (800x600 → 100 x 37 rows).
2. Build the 11,172 syllables from Johab-style jamo pieces (as in classic 8x16 Korean console fonts) rather than embedding a full bitmap font: a few KB instead of ~360 KB.
3. Keep the serial line as UTF-8; only the framebuffer renderer changes. `LineEditor` already counts Hangul as two columns for Backspace.

## Testing

- `cd app && mix test` covers the line editor (UTF-8 split across reads, Backspace on Hangul, the key prompt, type-ahead), the boot line layout, the console strings and the SSE parsing.
- `scripts/console-test.py` (Linux with KVM and Docker): builds a data-disk ISO with `mkusb.sh`, boots QEMU with a PS/2 keyboard, a framebuffer and a serial line, and drives both. Boot 1: first screen → `2` on the keyboard → a question on the keyboard → `안녕하세요` on the serial line → `/setup` → `1` → URL and key of a second llm-os that serves the built-in 0.5B with a throwaway key → `y` → a question to the API; hard kill. Boot 2: straight to the chat, another question. It checks that the key is not echoed and not in the log, and saves screenshots to `build/console-test/`. `UPSTREAM=stub` uses `scripts/stub-upstream.py` instead.

Last run (linux-builder, KVM, 2 vCPU, 3 GB): first screen 6.8 s after QEMU start; local answer 35 tokens at 45.4 tok/s; `안녕하세요` → `안녕하세요! 어떻게 도와드릴까요?`; API answer `The capital of France is Paris.`; boot 2 straight to the chat; key not echoed, not in the log. PASS.

## Flags

| Kernel command line | Effect |
|---|---|
| `llmos.console=off` | No console UI (logs and HTTP only) |
| `llmos.ui=console` | The console is the screen even when the Flutter GUI is in the image |
| `llmos.setup=1` | Show the first screen even if a choice is saved (not when the command line names a backend) |
| `llmos.api_key_auto=0` | Do not make an API key when none is given: the network API is open to everyone who reaches the machine, and the boot says so. Without it the machine makes one, shows it on the screen, and has `/key` and `/key new` |
| `llmos.api_key_show=1` | Also show a key that was read from the data disk |
| `llmos.banner=off` | No logo from `/init` |
| `llmos.verbose=1` | Debug logs and all llama.cpp messages |
| `llmos.backend=`, `llmos.upstream=`, `llmos.model=` | Override the saved choice (unchanged meaning) |

---

## 한국어 요약

화면과 키보드가 있는 머신에서 llm-os는 이제 로그로 끝나지 않는다. 로고와 정렬된 단계별 줄을 보여 준 뒤, 처음 한 번 "외부 AI API에 붙을지, 이 머신의 모델을 쓸지"를 묻고, 그 답을 데이터 디스크에 저장한다. 다음 부팅부터는 곧바로 콘솔 채팅으로 들어간다. HTTP API와 `/` 채팅 페이지는 그대로 함께 돈다.

- **화면 폭**: 800x600, 8x8 글꼴 → 100열 75행. 모든 줄을 100열 안에 맞춘다. 긴 줄은 값 열 아래로 이어 쓰고, 자세한 내용은 debug로 내렸다(`llmos.verbose=1`로 다시 볼 수 있다).
- **첫 화면**: `hi.` → 1(API: URL, 키는 `*`로 가림, 바뀔 곳을 보고 `y`로 확인, 모델 목록에서 선택) 또는 2(데이터 디스크의 모델, 없으면 받는 방법 안내). 다른 말을 치면 인사로 보고 그 사람의 언어로 다시 묻는다(한글이면 한국어).
- **저장**: `<data>/llmos/setup.json`, 키는 `<data>/llmos/upstream_api_key`(0600)에 따로. 둘 다 fsync하므로 바로 전원을 끊어도 남는다(Asterinas는 커널 패치 9013부터. `scripts/powercut-test.py`, [persistence.ko.md](persistence.ko.md) 13절). 다시 고르려면 채팅에서 `/setup`, 또는 `llmos.setup=1`로 한 번 부팅. 커널 명령줄 설정이 있으면 그것이 우선한다.
- **입력**: 키보드(PS/2 i8042)는 커널이 `/dev/tty1`로 보내므로 앱이 그것을 직접 열어 읽는다. QEMU와 VirtualBox 7.2에서 확인했다. 시리얼도 같이 받는다. Asterinas의 canonical 모드는 0x80 이상 바이트를 버려서 한글이 사라졌기 때문에, 시리얼도 non-canonical로 바꾸고 줄 편집은 Elixir에서 한다.
- **한글 화면 출력**: 지금 글꼴에는 한글이 없어 화면에는 빈칸으로 나온다(시리얼과 API는 정상). 계획은 위의 "Hangul on the screen" 절: 8x16 글꼴로 옮기고, 한글은 두 칸에 조합형 자모 조각으로 그린다.
