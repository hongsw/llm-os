# UX: the conversation speaks the person's language

[한국어](#한국어) below.

## Principle (UXUI-AI)

llm-os is the chat at the OS level. The HTML page at `/` is one client, the text console on the machine's own screen is another ([console.md](console.md)), voice comes later, and any OpenAI-compatible client talks to the same `/v1/chat/completions`. So the language of the conversation is decided by the machine, from **what the person says**:

- not from the browser locale (a voice client has none; a borrowed laptop has the wrong one),
- not from a menu (the person should not have to configure a computer to be understood). The machine's own screen does ask for Korean or English once, on the first boot, because its first screens come before anybody has said anything. That choice is where the screens start, not the language of a conversation ([language.ko.md](language.ko.md)).

Concretely:

1. **A neutral start.** The page opens with "👋 Hi" and English labels. Nothing is assumed yet.
2. **Follow the person.** When the person writes "안녕하세요", the reply is in Korean, and the page's labels (New chat → 새 대화, Send → 보내기, Stop → 중지, the input placeholder, the status line, the token line) switch to Korean with it.
3. **Per conversation, and it can change.** If the person switches to English, the conversation follows. A message that says nothing about language ("ok", "👋", "42") keeps the current one. "New chat" starts a conversation whose language is decided anew by its first message; the labels stay as they are until then.
4. **English by default**, and English labels for any language that has no table yet. The reply follows the detected language even then.

The machine's own screens, the console and the Flutter screen, start in the chosen language and then follow the same rules: they switch when the person writes the other one (`LlmOs.Console`, same `en`/`ko` keys). The switch is not saved; the next boot starts in the chosen language again. A conversation that has shown no language yet has the chosen one in `x-llmos-lang`, or `en`.

## How it works

`app/lib/llmos/lang.ex` (`LlmOs.Lang`) is the one place that decides.

- **Detection by script**, no model: Hangul → `ko`, kana → `ja`, Han without kana → `zh`, Cyrillic → `ru`, and Greek, Hebrew, Arabic, Devanagari, Thai. Any of these wins over Latin letters, so Korean full of English technical terms is Korean. Latin script counts as English (telling English from French would need more than a script check). Fewer than 2 letters of a script, or fewer than 6 Latin letters, decide nothing.
- **The conversation's language** is the latest user message that decides one. The server computes it from the messages the client sends, so it is per conversation without any server state, and the same for every client. It returns it in the `x-llmos-lang` response header; the page switches its labels from that header.
- **The UI string table** (`en`, `ko`) is `LlmOs.Lang.strings/0`. The router puts it into the page at compile time (`__LLMOS_STRINGS__` in `app/priv/index.html`). Adding a language is adding one map with the same keys (a test checks the keys match).
- **The reply-language hint.** The user turn where the conversation's language first appears (if not English) or changes gets `(Reply in Korean.)` appended, and only that turn. A request that offers tools gets the hint as a system message instead (the default system prompt plus `Reply in Korean.`; in gateway mode `Reply in Korean.` alone): in the user turn it kept Qwen2.5-0.5B and -3B from calling the tools ([gates/m4-tool-change.md](gates/m4-tool-change.md#언어-힌트가-도구-호출을-막았다)). Requests that bring their own `system` message are left alone: that client has decided how the model behaves. API errors stay English; they are part of the API contract, not of the conversation.

## When the machine has an API key

A machine with an API key (`llmos.api_key`, or `/data/llmos/api_key`) answers 401 on the network port until a request brings it; a machine that was given none makes its own. The page then shows a key box in place of the message box. A machine without a key (`llmos.api_key_auto=0`) never shows it, and the page works as before.

| Asks for the key | Wrong or replaced key |
|---|---|
| ![key box](images/web-key-ask.png) | ![wrong key](images/web-key-wrong.png) |

- **When.** On any 401: when the page opens, when a message is sent (the message goes back into the box), or when the status poll finds that the machine has a new key. The old key is dropped at once.
- **Language.** Nobody can say anything before the key is in, so the note is shown in every language of the string table until the first answer.
- **Where it is kept.** In `sessionStorage`: this tab only, gone when the tab closes, and only after the machine has accepted it. Not in `localStorage`: the address of a machine is often a DHCP one that belongs to another machine later, and a saved key would be sent there; a shared computer would keep it; and a machine that makes its own key at boot would make the saved one useless. The cost is typing it again in a new tab.
- **Forget key** in the header removes it. It is there only while the page has a key.
- **Where it goes.** Only into the `Authorization` header. The input has no `name`, so no form can put it into a URL, and the page logs nothing.

Pages of apps at `/apps/<id>/` are not covered: opening one in a browser cannot send the header, so with a key they still answer 401. The connection is plain HTTP; anyone who can read the network can read the key ([gate 4](gates/gate4-serving-chat.md)).

### Why the hint is not in the system prompt (KV cache)

The built-in engine reuses the longest common prefix of the previous prompt ([LAYERS.md §5.1 O1](LAYERS.md), [gates/o1-prefix.md](gates/o1-prefix.md)). Two obvious places for a language hint break that:

| Placement | What happens to the cache |
|---|---|
| In the system prompt | The system prompt is the start of every prompt. Changing it when the language changes invalidates **everything**, and two conversations in different languages could never share the prefix. |
| On the latest user turn only | Next turn, that hint is gone from the previous user turn, so the prompt diverges just before the last answer, which is recomputed every turn. |
| **On the turn where the language appears or changes (this)** | The hint is a pure function of the history, so every re-render produces the same text. The system prompt stays the fixed default. Each turn is still a prefix extension of the previous turn plus its answer. |

How this was checked:

- `app/test/lang_test.exs`, "prompts stay prefix extensions across language switches": a conversation `👋 → 안녕하세요 → ok → English → Thanks` is rendered turn by turn through `LlmOs.ChatTemplate`; every prompt starts with the same default system turn, and prompt *k+1* starts with prompt *k* + answer *k*, across both switches.
- In the booted image (below): every turn reused the whole previous prompt plus its answer, including across the switch, and a Korean conversation started after an English one reused the shared system turn.

## Checked in the booted image (2026-12-18)

linux-builder, KVM, Asterinas, built-in engine with Qwen2.5-0.5B-Instruct Q4_K_M, 2 GB guest, 2 vCPU. The page was driven by Playwright with the browser locale set to `de-DE`, which the page ignored, as it should.

| Turn | `x-llmos-lang` | Labels | Prompt tokens | Reused | = previous prompt + answer |
|---|---|---|---:|---:|---|
| "Hello! What can you do?" | en | English | 36 | 0 | (first turn after boot) |
| "Give me one tip for writing clear emails." | en | English | 102 | 83 | 36 + 47 ✓ |
| *New chat* → "안녕하세요" | ko | Korean | 38 | 24 | the default system turn, shared with the English conversation |
| "이메일을 명확하게 쓰는 팁 하나만 알려 주세요." | ko | Korean | 78 | 49 | 38 + 11 ✓ |
| "Thanks! Now please answer in English: what is 2+2?" | en | English | 239 | 209 | 78 + 131 ✓ |

The replies followed: English answers to English, "안녕하세요! 어떻게 도와드릴까요?" to "안녕하세요", a Korean list for the Korean question, "2+2 equals 4." after the switch.

| Start | English | Korean | Switch back |
|---|---|---|---|
| ![start](images/lang-0-start.png) | ![English](images/lang-1-english.png) | ![Korean](images/lang-2-korean.png) | ![switch](images/lang-3-switch.png) |

Not checked: whether the 0.5B model would answer in Korean without the hint (it usually does for Korean input; the hint is for the cases it does not, and for larger or gateway models whose system prompts lean English); the gateway path against a real upstream (covered by a unit test only); VirtualBox; languages other than English and Korean in the booted image (detection is unit-tested for ja, zh, ru).

---

## 한국어

## 원칙 (UXUI-AI)

llm-os는 OS 수준에서 대화를 제공한다. `/`의 HTML 페이지와 머신 화면의 텍스트 콘솔([console.md](console.md))이 각각 클라이언트 하나이고, 음성은 나중에 붙으며, OpenAI 호환 클라이언트도 모두 같은 `/v1/chat/completions`로 말한다. 그래서 대화 언어는 머신이 **사람이 하는 말**로 정한다.

- 브라우저 로캘로 정하지 않는다(음성 클라이언트에는 로캘이 없고, 빌린 노트북은 로캘이 틀린다).
- 메뉴로 정하지 않는다(알아듣게 하려고 컴퓨터를 설정하게 해서는 안 된다). 다만 머신 자신의 화면은 첫 부팅에 한국어와 영어 중 하나를 한 번 묻는다. 아무도 말하기 전에 첫 화면이 나오기 때문이다. 이것은 화면이 시작하는 언어일 뿐 대화의 언어가 아니다([language.ko.md](language.ko.md)).

구체적으로:

1. **중립적으로 시작한다.** 페이지는 "👋 Hi"와 영어 라벨로 열린다. 아직 아무것도 가정하지 않는다.
2. **사람을 따라간다.** "안녕하세요"라고 쓰면 답이 한국어로 오고, 페이지 라벨(New chat → 새 대화, Send → 보내기, Stop → 중지, 입력창 안내 문구, 상태 줄, 토큰 줄)도 함께 한국어로 바뀐다.
3. **대화마다 정하고, 바뀔 수 있다.** 영어로 바꿔 말하면 대화도 따라간다. 언어를 말해 주지 않는 메시지("ok", "👋", "42")는 지금 언어를 유지한다. "새 대화"는 첫 메시지로 언어를 다시 정한다. 그때까지 라벨은 그대로 둔다.
4. **기본은 영어.** 표가 아직 없는 언어는 라벨이 영어다. 답은 그래도 감지한 언어를 따른다.

머신 자신의 화면(콘솔과 Flutter)은 고른 언어로 시작하고, 그 뒤에는 같은 규칙을 따라 사람이 다른 언어로 쓰면 바뀐다(`LlmOs.Console`, 같은 `en`/`ko` 키). 바뀐 언어는 저장하지 않으므로 다음 부팅은 다시 고른 언어로 시작한다. 아직 언어가 드러나지 않은 대화의 `x-llmos-lang`은 고른 언어이고, 고르지 않았으면 `en`이다.

## 동작 방식

결정은 `app/lib/llmos/lang.ex`(`LlmOs.Lang`) 한 곳에서 한다.

- **문자 체계로 감지**한다(모델 없이). 한글 → `ko`, 가나 → `ja`, 가나 없는 한자 → `zh`, 키릴 → `ru`, 그리고 그리스·히브리·아랍·데바나가리·타이 문자. 이들은 라틴 문자보다 우선하므로 영어 기술 용어가 섞인 한국어는 한국어다. 라틴 문자는 영어로 본다(영어와 프랑스어를 가르려면 문자 체계 이상이 필요하다). 한 문자 체계가 2자 미만이거나 라틴 문자가 6자 미만이면 아무것도 정하지 않는다.
- **대화 언어**는 언어를 정해 주는 가장 최근 사용자 메시지의 언어다. 서버가 클라이언트가 보낸 메시지로 계산하므로 서버 상태 없이 대화마다 정해지고, 모든 클라이언트에서 같다. 결과는 `x-llmos-lang` 응답 헤더로 돌려주고, 페이지는 이 헤더를 보고 라벨을 바꾼다.
- **UI 문자열 표**(`en`, `ko`)는 `LlmOs.Lang.strings/0`이다. 라우터가 컴파일할 때 페이지에 넣는다(`app/priv/index.html`의 `__LLMOS_STRINGS__`). 언어를 늘리려면 같은 키를 가진 맵 하나를 더하면 된다(키가 맞는지 테스트가 확인한다).
- **답 언어 힌트.** 대화 언어가 처음 나타난(영어가 아니면) 또는 바뀐 사용자 턴에만 `(Reply in Korean.)`를 덧붙인다. 도구를 제시하는 요청은 대신 system 메시지로 넣는다(기본 시스템 프롬프트 + `Reply in Korean.`, 게이트웨이 모드는 `Reply in Korean.`만). 사용자 턴의 힌트가 Qwen2.5-0.5B와 3B의 도구 호출을 막았다([gates/m4-tool-change.md](gates/m4-tool-change.md#언어-힌트가-도구-호출을-막았다)). 자기 `system` 메시지를 보내는 요청은 건드리지 않는다. 모델의 행동은 그 클라이언트가 정한 것이다. API 오류 메시지는 영어로 둔다. 대화가 아니라 API 계약의 일부다.

## 기계에 API 키가 있을 때

API 키가 있는 기계(`llmos.api_key` 또는 `/data/llmos/api_key`)는 키가 없는 네트워크 요청에 401로 답한다. 그러면 페이지는 메시지 칸 자리에 키 입력 칸을 보여 준다([위의 화면](#when-the-machine-has-an-api-key)). 키를 받지 못한 기계는 스스로 만든다. 키가 없는 기계(`llmos.api_key_auto=0`)에서는 이 칸이 나오지 않고 예전과 똑같이 바로 채팅한다.

- **묻는 때.** 401을 받을 때마다 묻는다. 페이지를 열 때, 메시지를 보낼 때(쓴 글은 입력칸에 돌려준다), 상태를 확인하다가 기계의 키가 바뀐 것을 알았을 때다. 옛 키는 바로 버린다.
- **언어.** 키를 넣기 전에는 말을 할 수 없으므로, 첫 답이 오기 전까지 안내를 문자열 표의 모든 언어로 보여 준다.
- **저장 위치.** `sessionStorage`다. 이 탭에만 있고 탭을 닫으면 없어지며, 기계가 받아 준 키만 저장한다. `localStorage`에 남기지 않는 이유는 셋이다. 기계 주소는 DHCP라서 나중에 다른 기계의 것이 될 수 있고, 그러면 저장된 키가 그 기계로 간다. 함께 쓰는 컴퓨터에 키가 남는다. 부팅할 때 키를 새로 만드는 기계라면 저장해 둔 키는 쓸모가 없다. 대신 새 탭에서는 다시 입력해야 한다.
- **키 지우기.** 머리줄의 단추가 키를 지운다. 키가 있을 때만 보인다.
- **보내는 곳.** `Authorization` 헤더뿐이다. 입력 칸에 `name`이 없어서 어떤 폼도 키를 URL에 넣지 못하고, 페이지는 로그를 남기지 않는다.

앱 페이지(`/apps/<id>/`)는 여기에 들지 않는다. 브라우저로 직접 열면 헤더를 보낼 수 없으므로 키가 있는 기계에서는 지금처럼 401이다. 연결은 암호화하지 않은 HTTP라서 네트워크를 엿볼 수 있는 사람은 키도 볼 수 있다([게이트 4](gates/gate4-serving-chat.md)).

### 힌트를 시스템 프롬프트에 넣지 않는 이유 (KV 캐시)

내장 엔진은 이전 프롬프트와의 가장 긴 공통 접두를 재사용한다([LAYERS.md 5.1절 O1](LAYERS.md), [gates/o1-prefix.md](gates/o1-prefix.md)). 언어 힌트를 넣을 만한 뻔한 자리 두 곳은 이를 깨뜨린다.

| 위치 | 캐시에 일어나는 일 |
|---|---|
| 시스템 프롬프트 | 모든 프롬프트의 맨 앞이다. 언어가 바뀔 때 고치면 **전부** 무효가 되고, 언어가 다른 두 대화는 앞부분을 영영 나눠 쓰지 못한다. |
| 가장 최근 사용자 턴에만 | 다음 턴에는 앞 사용자 턴에서 힌트가 빠지므로 마지막 답 바로 앞에서 프롬프트가 갈라져, 그 답을 턴마다 다시 계산한다. |
| **언어가 나타나거나 바뀐 턴(이 방식)** | 힌트가 이력만으로 정해지므로 다시 렌더링해도 같은 글이 나온다. 시스템 프롬프트는 고정된 기본값 그대로다. 각 턴은 여전히 이전 턴 + 그 답의 접두 확장이다. |

확인 방법:

- `app/test/lang_test.exs`의 "prompts stay prefix extensions across language switches": `👋 → 안녕하세요 → ok → English → Thanks` 대화를 턴마다 `LlmOs.ChatTemplate`으로 렌더링한다. 모든 프롬프트가 같은 기본 시스템 턴으로 시작하고, 두 번 언어가 바뀌어도 프롬프트 *k+1*이 프롬프트 *k* + 답 *k*로 시작한다.
- 부팅한 이미지에서([위의 표](#checked-in-the-booted-image-2026-12-18)): 모든 턴이 이전 프롬프트와 답 전체를 재사용했고, 언어를 바꾼 턴도 마찬가지였다. 영어 대화 다음에 시작한 한국어 대화는 공통 시스템 턴(24토큰)을 재사용했다.

확인하지 못한 것: 힌트가 없을 때 0.5B가 한국어로 답하는지(한국어 입력에는 대개 한국어로 답한다. 힌트는 그렇지 않은 경우와, 시스템 프롬프트가 영어 쪽으로 기우는 더 큰 모델·게이트웨이 모델을 위한 것), 실제 업스트림에 붙인 게이트웨이 경로(단위 테스트만), VirtualBox, 부팅한 이미지에서 영어·한국어 외의 언어(감지는 ja, zh, ru 단위 테스트).
