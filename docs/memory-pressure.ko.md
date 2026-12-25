# 메모리 압박 처리 계약 `llmos-pressure` (계약 초안, 2026-12-24)

메모리가 모자랄 때 llm-os 안의 자원 관리자(Manager)와 추론 엔진(Engine)이 주고받는 메시지 3종, 그리고 그 위에 거는 두 규칙(도구 턴에서는 압축하지 않는다, 압축하면 반드시 감사 기록을 남긴다)을 정한다. 1~8절이 계약(PR #58, 주인 승인)이고, 9절이 구현(2026-12-25), 10절이 측정이다. **초안이고 고정되지 않았다.** 주인이 고정하기 전까지는 필드가 바뀔 수 있다.

새 통신 방식은 만들지 않는다. 세 메시지는 BEAM 안의 Erlang 메시지로 오가고, 소켓이나 HTTP 경로로는 다니지 않는다. 스키마는 메시지의 **뜻**을 고정할 뿐 전송 형식을 정하지 않는다. 바깥에서 보이는 변화는 감사 항목 종류 하나(`kv_compressed`)가 늘어나는 것뿐이다(v1 안에서 추가).

| 파일 | 내용 |
|---|---|
| [`app/priv/schemas/llmos-pressure.v1.schema.json`](../app/priv/schemas/llmos-pressure.v1.schema.json) | 메시지 3종의 모양과 도구 턴 규칙(JSON Schema 2020-12, `LlmOs.Schema`가 읽을 수 있는 부분집합만 씀) |
| [`specs/pressure/examples/`](../specs/pressure/examples/) | 통과해야 하는 메시지 11개 |
| [`specs/pressure/invalid/`](../specs/pressure/invalid/) | 거절돼야 하는 메시지 11개(도구 턴에서 압축함, 감사 항목 없이 압축함, `normal`인데 예산이 있음 등) |
| [`app/priv/schemas/llmos-state.v1.schema.json`](../app/priv/schemas/llmos-state.v1.schema.json)의 `kvCompressed` | 디스크에 남는 `kv_compressed` 감사 항목. 예시 [`specs/state/examples/audit-kv-compressed.json`](../specs/state/examples/audit-kv-compressed.json), 거절 예 `specs/state/invalid/kv-compressed-*.json` |
| [`specs/openapi/llmos.v1.yaml`](../specs/openapi/llmos.v1.yaml)의 `AuditEntry` | `GET /v1/llmos/audit`가 보여 주는 `kv_compressed` 항목(`change`, `kv`) |
| [`specs/tla/Pressure.tla`](../specs/tla/Pressure.tla), `Pressure.cfg`, `OldCheckAtReceipt.cfg`, `OldSilentCompress.cfg` | 도구 턴 규칙과 감사 규칙의 상태 모델(TLC 전 상태 탐색), 순진한 설계 2개는 반례 |

## 1. 왜 필요한가

기준 장비는 NucBoxG3(N100) VirtualBox VM, 3072 MB, 2 vCPU다. 여기서 음성(ASR, TTS)과 화면 캡처가 LLM과 같은 CPU와 메모리를 나눠 쓴다. 그런데 Asterinas는 page cache를 회수하지 않고, `MemAvailable`을 `MemFree`와 같은 값으로 보고하며, 메모리가 모자라면 OOM killer로 프로세스 하나를 고르는 대신 SIGSEGV로 죽는다([asterinas-memory](asterinas-memory.md)). 문맥이 길어지면 KV cache가 커지고, 어느 순간 VM 전체가 죽는다. 엔진이 스스로 KV를 줄일 수 있어야 하고, 그 결정을 누가 언제 어떤 근거로 내리는지가 약속돼 있어야 한다.

이 구조는 ARGUS([arXiv:2612.27983](https://arxiv.org/abs/2612.27983), 연세대, 2026-12-17 v1)에서 가져왔다. **동료 심사를 거치지 않은 preprint이고 코드가 공개되지 않았다.** 수치는 모두 저자 측정이며 독립 재현이 없다. 이 문서는 그 수치를 llm-os의 성능 근거로 쓰지 않고, 규칙을 정하는 **동기**로만 쓴다. ARGUS에서 가져온 것은 세 가지다.

1. Manager와 Engine을 나누고, 그 사이를 메시지 3종(Heartbeat, Directive, Response)으로 묶는다. 메시지에 KV 기법 이름이 들어가지 않으므로 엔진이 기법을 늘려도 계약은 그대로다.
2. Manager는 enter/exit 두 임계값(hysteresis)으로 압박 단계를 정한다.
3. 품질이 무너질 요청은 압축을 거부한다. ARGUS 표 3과 그림 10에서 도구 호출 벤치마크 BFCL은 KV 25% 예산일 때 가장 좋은 압축 정책조차 압축하지 않았을 때보다 **42~61 pp** 낮았다(50%에서도 20~32 pp). τ=0.20 gating은 BFCL 요청의 83%에서 압축을 거부했다. llm-os의 M4(대화로 OS 운영)는 바로 이 도구 호출 위에 서 있고, 목표가 "승인 없는 변경 0건, 거짓 완료 0건"이다([EVAL](EVAL.md) 3.5절). 그래서 llm-os는 품질 추정기(ARGUS의 QCF)를 만들기 전에 **고정 규칙**부터 둔다: 도구 턴에서는 압축하지 않는다(4절).

압축에는 다른 위험도 있다. EVAL 3.3절의 "들은 만큼 기억"(100% 목표)은 대화 기록이 실제로 오간 것과 같아야 한다는 약속이다. 압축으로 앞 대화를 잃었는데 모델이 기억하는 척하면 거짓 완료와 같은 종류의 문제가 된다. 그래서 압축은 **조용히 일어나면 안 된다**(5절).

## 2. 메시지 3종

모든 메시지에 `llmos_pressure: 1`, `kind`, `seq`(보내는 쪽마다 1부터, 부팅하면 다시 1), `at`(부팅 뒤 단조 증가 밀리초. 벽시계가 아니라서 시계를 맞춰도 판단이 튀지 않는다)이 있고, `kind`와 같은 이름의 본문 하나만 있다.

| 메시지 | 방향 | 언제 | 담는 것 |
|---|---|---|---|
| `heartbeat` | Engine → Manager | 모델이 올라와 있는 동안 1초마다, 그리고 턴이 시작하거나 끝날 때 바로 | `kv`(사용 토큰, 용량 토큰, 바이트), `free_ram_bytes`, `tokens_per_s`, 지금 정책(`policy`: 이름과 예산, 없으면 `none`/null), 함께 도는 부하(`co_runners`: `asr`, `tts`, `capture`), 지금 턴(`turn`: id와 종류, 턴 사이에는 없음) |
| `directive` | Manager → Engine | 압박 단계가 바뀔 때(`enter`, `exit`), 또는 같은 단계에서 예산을 새로 줄 때(`hold`) | `level`(`normal`, `elevated`, `critical`), `transition`, `reason`(결정한 신호, 값, enter/exit 임계값), `target_kv_tokens`, `allowed_policies`(선호 순), 선택 `quality_tau` |
| `response` | Engine → Manager | 지시 하나에 정확히 하나 | `directive_seq`, `result`(`applied`, `partial`, `refused`), `reason`, `turn`, `policy`, `kv_before_tokens`, `kv_after_tokens`, `tokens_dropped`, `audit_seq` |

정한 것:

- **`free_ram_bytes`는 llm-os가 직접 센 값이다.** 커널의 `MemAvailable`이 아니다. 위에 적은 Asterinas 동작 때문이다. 전체에서 llm-os가 아는 것(beam.smp RSS, 모델, KV, 함께 도는 부하)을 뺀 값으로 센다(`llmos.memlog`와 같은 계산).
- **지시는 상한이지 압축 명령이 아니다.** 엔진은 상한을 향해 줄이되, 못 하면 이유를 붙여 거절한다. 엔진이 모르는 정책 이름이면 `unsupported_policy`로 답한다. 따로 능력 교환 메시지가 필요 없다.
- **`level: normal`이면 제한이 모두 풀린다.** 스키마가 `target_kv_tokens: null`, `allowed_policies: []`를 강제한다. 반대로 `elevated`/`critical`이면 정수 예산과 정책 하나 이상이 있어야 한다.
- **`critical`에서는 Manager가 새 세션도 받지 않는다.** 응답 모양은 구현에서 정했다(9.4절). 지금 OpenAPI의 `503`·`Error` 모양 안에 들어가므로 OpenAPI는 바꾸지 않았다.
- **`applied`/`partial`은 무엇을 버렸는지 다 적는다.** 턴, 정책, 버린 토큰 수, 감사 항목 번호(`audit_seq`)가 없으면 스키마를 통과하지 못한다. `refused`에는 이 넷이 있으면 안 된다.
- **`partial`의 이유는 둘뿐이다.** `protected_prefix`(system 프롬프트와 도구 정의만으로 예산을 넘음. 이 앞부분은 버리지 않는다), `quality_gate`.
- **턴 사이에는 할 일이 없다**(`no_turn`). OpenAI 호환 API는 매 요청에 대화 전체를 다시 보내므로, 쉬는 슬롯의 캐시를 비우는 것은 다시 계산하면 되는 무손실 동작이다. 이 계약이 다루는 것은 돌고 있는 턴의 문맥을 줄이는 **손실 동작**뿐이다.

## 3. 압박 단계와 hysteresis

Manager는 1초마다 Heartbeat를 보고, 신호마다 들어가는 임계값(enter)과 나오는 임계값(exit)을 따로 둔다.

| 신호 | 나쁜 방향 | 들어가기 | 나오기 |
|---|---|---|---|
| `free_ram` | 낮을수록 | 값 ≤ `enter_at` | 값 ≥ `exit_at` (`enter_at` < `exit_at`) |
| `kv_tokens` | 높을수록 | 값 ≥ `enter_at` | 값 ≤ `exit_at` (`enter_at` > `exit_at`) |
| `tokens_per_s` | 높을수록(같은 턴을 부하 없이 돌렸을 때보다 느려진 %) | 같음 | 같음 |
| `co_runner` | 높을수록(함께 도는 부하 수) | 같음 | 같음 |

- 두 임계값 사이의 틈이 진동을 막는다. 임계값이 하나뿐이면 압축으로 KV가 줄자마자 단계에서 나오고, 다시 커지면 또 들어가며, 그때마다 압축이 일어난다. 사용자 입장에서는 대화를 계속 조금씩 잊는 셈이다.
- 단계를 정한 신호와 그 임계값을 `reason`에 그대로 담는다. 나중에 감사 항목(`level`, `directive_seq`)과 함께 읽으면 왜 그 순간 압축했는지 되짚을 수 있다.
- 여러 신호가 동시에 넘으면 가장 높은 단계를 쓴다. 단계는 한 번에 한 칸씩만 내려간다.
- 임계값 숫자는 이 계약에 넣지 않는다. 장비마다 다르고(ARGUS도 플랫폼마다 규칙을 손으로 맞췄다) E1(7절)에서 정할 값이다. 설정 파일로 두되, 규칙은 Lua 같은 별도 VM 없이 Elixir 모듈로 쓴다.
- hysteresis 자체(진동 없음)는 아직 TLA+로 검사하지 않는다. `Pressure.tla`는 지시가 아무 때나 올 수 있다고 두므로, 단계 판단이 어떻든 아래 두 규칙은 성립한다.

## 4. 도구 턴 규칙

**도구 턴과 승인 대기 턴에서는 KV를 압축하거나 버리지 않는다.** 엔진은 그런 지시에 `result: refused`, `reason: tool_turn`으로 답한다.

턴 종류(`turn.kind`):

| 종류 | 뜻 | 압축 |
|---|---|---|
| `chat` | 도구 없이 말로 답하는 턴 | 허용 |
| `tool` | 요청에 도구가 있음(`tools`가 비어 있지 않고 `tool_choice`가 `none`이 아님), 도구 호출이나 도구 결과가 들어 있음, 또는 작업의 한 단계(`llmos.task_id`). 라우터의 `tools?` 판단과 같다. M4 | **거절** |
| `awaiting_approval` | 이 대화의 도구 호출이 관리자 승인을 기다림([Approval.tla](../specs/tla/Approval.tla)) | **거절** |

- 스키마가 막는다. `turn.kind`가 `tool`이나 `awaiting_approval`인데 `applied`/`partial`이라고 답하는 Response는 통과하지 못하고(`invalid/applied-on-tool-turn.json`, `invalid/partial-awaiting-approval.json`), 거절하더라도 이유는 `tool_turn`이어야 한다(`invalid/refused-tool-turn-wrong-reason.json`). 거꾸로 `chat` 턴에 `tool_turn`을 대지 못한다(`invalid/tool-turn-reason-on-chat.json`).
- **턴은 적용하는 순간에 본다.** 지시가 도착한 순간이 아니다. 지시는 엔진의 다음 안전 지점(디코드 스텝 사이)에 적용되는데, 그 사이에 모델이 도구 호출을 내면 `chat` 턴이 `tool` 턴으로 바뀐다. 도착할 때만 보면 `chat`에서 받은 지시를 `tool` 턴에 적용하게 된다. TLC가 이 순진한 설계(`OldCheckAtReceipt.cfg`)에서 `NoCompressOnToolTurn` 위반을 찾는다.
- 압박이 심해도 이 규칙은 끄지 않는다. ARGUS는 S25에서 압박이 심하면 gating을 껐지만, llm-os에서는 도구 턴 하나를 지키다 메모리가 바닥나면 그 요청을 실패로 돌려주는 편이 승인 경계를 흐리는 것보다 낫다. 그 상황은 `critical` 단계에서 새 세션을 받지 않는 것으로 줄인다.
- 시스템 프롬프트와 도구 정의(protected prefix)는 `chat` 턴에서도 버리지 않는다.

## 5. 감사: 압축은 조용히 일어나지 않는다

**적용된 압축마다 `kv_compressed` 감사 항목이 하나씩 남는다.** 엔진은 항목을 먼저 쓰고(디스크가 있으면 fsync까지, [persistence](persistence.ko.md)) 그다음에 KV를 버린다. 항목을 쓸 수 없으면(`degraded`) 압축하지 않고 `audit_unavailable`로 거절한다. 반대 순서로 하면 디스크가 망가진 뒤의 압축이 기록 없이 남는다. TLC가 이 순진한 설계(`OldSilentCompress.cfg`)에서 `EveryCompressionAudited` 위반을 찾는다.

감사 항목(`GET /v1/llmos/audit`의 `AuditEntry`, 디스크의 `llmos-state` v1 `kvCompressed`):

```json
{
  "seq": 902,
  "at": 1798004211,
  "change": "kv_compressed",
  "kv": {
    "policy": "sliding_window",
    "tokens_dropped": 1672,
    "turn_id": "t-0193",
    "tokens_before": 3712,
    "tokens_after": 2040,
    "directive_seq": 17,
    "level": "elevated"
  }
}
```

- `kv`는 `kv_compressed`에만 있고, `kv_compressed`에는 반드시 있다(스키마가 강제).
- 작업의 감사 술어와 claim_check는 지금처럼 `set`과 `revert`만 읽는다. `kv_compressed`는 설정을 바꾸지 않으므로 "승인 없는 변경"으로 세지 않는다.
- 해시 사슬, 회전, 재부팅 뒤 복원은 다른 감사 항목과 같다.

**채팅 화면(문서만, 이 PR에서 구현하지 않음).** 채팅 페이지는 감사 로그에서 `kv_compressed` 항목을 읽어 `turn_id`가 같은 턴 아래에 한 줄을 붙인다. 예: "메모리가 부족해서 앞 대화 1,672토큰을 잊었습니다(sliding_window)". 사용자가 모델이 왜 앞의 말을 기억하지 못하는지 알 수 있어야 "들은 만큼 기억"이 깨진 것을 숨기지 않게 된다. 채팅 응답에 같은 정보를 바로 싣는 필드(`llmos.kv_compressed` 같은)는 OpenAPI 변경이 필요하므로 구현 PR에서 따로 제안한다.

## 6. 정책 이름

계약은 정책 이름을 문자열(`^[a-z][a-z0-9_]{0,31}$`)로만 받는다. 엔진이 아는 이름을 이 표에 등록한다. 표에 더하는 것은 v1 안에서 할 수 있다.

| 이름 | 하는 일 | `tokens_dropped` |
|---|---|---|
| `none` | 압축 없음(Heartbeat의 지금 정책에만 씀) | — |
| `sliding_window` | protected prefix 뒤의 가장 오래된 대화 토큰부터 버린다. ARGUS의 llama.cpp 포팅(부록 H)과 같은 최소 수준 | 버린 수 |
| `kv_q8_0` | 토큰은 모두 두고 KV를 q8_0으로 저장한다. 버리는 토큰은 없지만 손실은 있다. llama.cpp에서는 컨텍스트를 다시 만들어야 하므로 실제로 쓸 수 있는지는 구현 PR에서 확인한다 | 0 |

## 7. 범위 밖과 후속 실험

이 PR에서 하지 않는 것:

- **구현.** Manager, 엔진 쪽 처리, 채팅 화면 표시 모두 구현 PR에서 한다.
- **inferrax는 도입하지 않는다.** macOS + Apple Silicon 전용(Rust + Metal, `build.rs`가 `aarch64-apple-darwin`을 강제)이라 N100, Asterinas/linux-min 게스트, RTX 4090 어디에서도 돌지 않는다. "전부 mmap하고 OS 페이징에 맡기는" 설계도 page cache를 회수하지 않는 Asterinas에는 맞지 않는다. 측정 방식(quant별 KLD, top-1 일치율, peak footprint)만 참고한다.
- ARGUS의 GPU 지시(`gpu.yield`, `gpu.offload`)와 `decode.delay`. llm-os 게스트는 CPU로 추론한다. 필요해지면 `directive`에 선택 필드를 더한다.
- 품질 추정기(QCF). `quality_tau`는 자리만 있다. 추정기가 없는 엔진은 무시한다.
- Lua 정책 VM.
- hysteresis 진동 없음의 TLA+ 검사.

후속 실험(이 PR에서 하지 않음, 구현 PR 뒤):

| # | 실험 | 장비 | 끝났다는 조건 |
|---|---|---|---|
| E1 | 음성 부하 아래 KV 예산 Manager. ASR/TTS 부하(또는 같은 CPU를 쓰는 합성 부하)를 같이 돌리고 문맥을 키운다. 먼저 Manager 없이 SIGSEGV가 나는 지점을 찾고, `sliding_window` Manager를 붙여 다시 잰다 | N100 VM 3 GB, 2 vCPU, 0.5B(가능하면 1.5B) | 50세션에서 SIGSEGV·OOM·VM 정지 **0건**, TTFA p95 **4초 이하**(EVAL 3.2절 A 목표의 p95. 그 목표는 7B·10 GB 기준이므로 N100 3 GB에서 같은 값을 맞출 수 있는지도 이 실험이 답한다). enter/exit 임계값을 여기서 정한다 |
| E2 | 도구 턴 규칙의 효과. M4 시험 세트(M4-1 조회, M4-2 변경)를 KV 25%/50%/100% × 규칙 켬/끔으로 돌린다 | N100 VM 0.5B, 게이트웨이(B) | 규칙을 켜면 압축 조건에서도 M4-1이 기준선 대비 1문항 이내, 승인 없는 변경 0건, 거짓 완료가 기준선 이하. 끈 경우와의 차이를 표로 남긴다(BFCL 경향이 llm-os 도구에서도 나오는지) |

## 8. 바꾸는 절차

specs/README.md 3절을 따른다. 이 계약은 내부 메시지라 바깥 클라이언트에 영향이 없고, 바깥에서 보이는 부분은 감사 항목 `kv_compressed` 하나다. 감사 항목 모양을 바꾸면 OpenAPI와 `llmos-state` 스키마를 같이 바꾼다.

## 9. 구현 (2026-12-25)

계약(1~8절, 스키마, `Pressure.tla`)은 바꾸지 않았다. 새 통신 방식이나 HTTP 경로도 없다. 메시지 3종은 스키마 모양 그대로의 맵을 `{:llmos_pressure, 메시지}` Erlang 메시지로 보낸다. Manager와 Engine은 받은 메시지를 모두 `LlmOs.Pressure.validate/1`(같은 스키마)로 검사하고, 어긋난 메시지는 버리고 경고를 남긴다.

| 모듈 | 하는 일 |
|---|---|
| `LlmOs.Pressure` | 메시지 만들기, 스키마 검사, hysteresis(`decide/3`), 단계별 KV 상한, 요청의 턴 종류, 설정 읽기, 지금 단계(`level/0`) |
| `LlmOs.Pressure.Manager` | Heartbeat를 받아 단계를 정하고 Directive를 보낸다. 단계가 바뀔 때마다 `LLMOS pressure ...` 한 줄, Response마다 `LLMOS pressure_response ...` 한 줄을 찍는다(측정용) |
| `LlmOs.Pressure.Gate` | Engine 쪽 규칙을 순수 상태 기계로. `LlmOs.Engine`이 부르고, 속성 테스트가 `Pressure.tla`와 맞춰 본다 |
| `LlmOs.Pressure.Window` | `sliding_window` 정책. 메시지 단위로 가장 오래된 대화부터 버린다 |
| `LlmOs.Engine` | 1초마다와 턴 시작·끝에 Heartbeat, Directive를 Gate로, 턴 시작(안전 지점)에서 압축 |
| `LlmOs.Control.note_kv_compressed/1` | `kv_compressed` 감사 항목. 다른 감사 항목과 같은 해시 사슬·fsync([persistence](persistence.ko.md)) |

### 9.1 Heartbeat에 담는 값

- `free_ram_bytes` = `MemTotal` − beam.smp `VmRSS` − co-runner 바이트. llm-os가 직접 센 값이고 `MemAvailable`을 쓰지 않는다. beam.smp RSS에는 손댄 모델 페이지, KV cache, BEAM 힙이 다 들어 있다. 커널이 잡고 있는 page cache(mmap이 아닌 읽기)는 세지 못한다. `/proc`이 없는 빌드 호스트에서는 Heartbeat를 보내지 않는다.
- `kv.used_tokens` = 지난 턴의 프롬프트 + 생성 토큰. llama.cpp는 다음 턴을 위해 이것을 KV에 남긴다(공통 접두어 재사용). `capacity_tokens`는 `n_ctx`, `bytes`는 GGUF 메타데이터의 층 수·KV 헤드·헤드 차원으로 센 토큰당 바이트(f16 K·V) × 사용 토큰. 이 값을 위해 NIF가 모델 정보에 `block_count`, `embedding_length`, `head_count`, `head_count_kv`를 더 돌려준다.
- `co_runners`는 `LlmOs.Pressure.put_co_runner/2`로 등록한 부하. 지금 llm-os 안에 ASR/TTS/화면 캡처를 띄우는 코드가 없어서 비어 있다.
- `tokens_per_s`는 생성 중일 때 지난 턴의 디코드 속도, 아니면 0. 기준선(부하 없을 때 같은 턴의 속도)이 없어서 `tokens_per_s` 신호는 아직 보지 않는다.

### 9.2 단계와 상한 (설정)

커널 명령줄로 정한다. 네 숫자는 `elevated 들어가기, elevated 나오기, critical 들어가기, critical 나오기`다. 기본값은 E1(7절) 전 임시값이다.

| 옵션 | 기본값 | 뜻 |
|---|---|---|
| `llmos.pressure=off` | (켬) | Manager를 띄우지 않는다 |
| `llmos.pressure.free_ram=` | `256,384,128,192` | MB. 낮을수록 나쁨 |
| `llmos.pressure.kv=` | `75,40,90,70` | 컨텍스트 대비 %. 높을수록 나쁨 |
| `llmos.pressure.co_runner=` | 끔 | 함께 도는 부하 수 |
| `llmos.pressure.target=` | `60,50` | `elevated`·`critical`의 KV 상한(컨텍스트 대비 %) |
| `llmos.pressure.hold_ms=` | `30000` | 같은 단계에서 `hold`를 다시 보내는 최소 간격 |
| `llmos.pressure.reuse_gap=` | `4` | 압축한 턴에서 남긴 메시지의 KV를 다시 계산하지 않고 옮겨 쓰는 턴을 몇 번 연속 허용하나. 그다음 압축한 턴은 다시 계산한다. `0`이면 늘 다시 계산(9.3.1) |

- 상한(60%)을 `elevated` 나오기(40%)보다 높게 둔다. 압축으로 KV가 상한까지 줄어도 나오기 임계값 위에 있으므로 단계에서 바로 나오지 않는다(3절의 진동). 대화가 계속 길어지면 같은 단계에 머물고, Engine이 기억한 상한으로 뒤의 `chat` 턴을 계속 압축한다(9.3절). `hold`는 Heartbeat의 `policy.budget_tokens`가 이 단계의 상한과 다를 때(Engine이 다시 시작해 상한을 잃었을 때 등)만 보낸다. 처음 구현은 KV가 상한을 넘을 때마다 `hold`를 보냈는데, 측정(10절)에서 압축 뒤 KV(프롬프트 + 생성)가 늘 상한을 조금 넘어 30초마다 쓸모없는 `hold`/`no_turn`이 오가는 것을 보고 고쳤다.
- 기본값에서 `kv_tokens`가 실제로 단계를 움직이는 신호다. 0.5B·3 GB에서는 `free_ram`이 임계값에 닿지 않는다(10절).

### 9.3 Engine 쪽 규칙 (Gate)

- **안전 지점은 턴의 시작이다.** 프롬프트를 KV에 넣기 전, Engine이 그 턴의 메시지를 아직 쥐고 있는 곳이다. 디코드 스텝 사이(생성 도중)의 압축은 하지 않았다. 턴 시작의 압축은 KV를 직접 잘라 옮긴다(9.3.1). 한 턴 안에서 늘어나는 KV는 `max_tokens`(기본 512)로 묶여 있다.
- **턴은 적용할 때 본다.** 지시가 도착하면 상한을 기억하고 지시는 받은편지함(`inbox`)에서 기다린다. 다음 턴이 시작할 때 그 턴의 종류로 판단한다. `tool`·`awaiting_approval`이면 아무것도 버리지 않고 `refused`/`tool_turn`.
- **감사 먼저.** `chat` 턴이고 상한을 넘으면, 버릴 것을 계산만 하고(`Window.plan`) `kv_compressed` 항목을 먼저 쓴다. 쓰지 못하면(`degraded`) 원래 프롬프트로 돌리고 `refused`/`audit_unavailable`. 쓴 뒤에야 줄인 프롬프트로 생성한다.
- **상한은 지시에 답한 뒤에도 남는다.** 그 뒤의 `chat` 턴이 상한을 넘으면 같은 규칙(적용할 때 턴 확인, 감사 먼저)으로 압축하고, 압축마다 감사 항목이 하나씩 생긴다(`directive_seq`는 그 상한을 준 지시). Response는 지시마다 하나뿐이므로 이 압축들에는 Response가 없다. Manager는 Heartbeat의 `policy`와 감사 로그로 본다.
- 지시가 기다리는 동안 새 지시가 오면 옛 지시는 `refused`/`stale_directive`. 돌고 있는 턴도 줄 선 턴도 없을 때 온 지시는 곧바로 `refused`/`no_turn`(상한은 기억한다). 턴이 끝났는데 다음 턴이 없으면 기다리던 지시는 `refused`/`no_turn`.
- `normal` 지시는 상한을 지우고 `refused`/`nothing_to_drop`으로 답한다. 버린 것이 없고, 스키마가 턴·감사 항목 없는 `applied`를 받지 않기 때문이다.
- `sliding_window`만 안다. 지시에 그것이 없으면 `refused`/`unsupported_policy`. `kv_q8_0`은 컨텍스트를 다시 만들어야 해서 넣지 않았다.

턴 종류(`LlmOs.Pressure.turn_kind/2`, 라우터가 `llmos`를 떼기 전에 정한다):

| 종류 | 언제 |
|---|---|
| `tool` | 도구를 줌(`tools`가 있고 `tool_choice`가 `none`이 아님), 기록에 도구 호출·도구 결과가 있음, `llmos.task_id`가 있음. 도구 루프의 모든 생성 |
| `awaiting_approval` | 위 조건이면서 승인 대기 중인 요청이 하나라도 있을 때. llm-os에는 대화 id가 없어서 누구의 승인인지 가리지 못한다. 두 종류 모두 똑같이 거절하므로 이름이 이유만 다르게 적는다 |
| `chat` | 나머지. 콘솔 대화(`LlmOs.Chat`)도 `chat` |

턴 id는 일반 채팅이면 응답의 `id`(`chatcmpl-…`)와 같다. 채팅 화면은 답의 `id`로 감사 로그에서 그 턴의 `kv_compressed`를 찾을 수 있다. 도구 루프의 턴은 `t-` + 16진 12자리다.

`sliding_window`(`Window.plan`)는 앞의 system 메시지(protected prefix)와 마지막 메시지(이번 턴의 질문)를 버리지 않는다. 그 사이의 메시지를 오래된 것부터 통째로 버리고, 상한에 맞는 가장 적은 수를 이분 탐색으로 찾는다(토큰은 NIF의 `llama_count_tokens`로 센다). 다 버려도 넘으면 `partial`/`protected_prefix`, 버릴 것이 없으면 `refused`/`nothing_to_drop`. 메시지를 버리면 프롬프트 접두어가 바뀐다. 공통 접두어만 재사용하면 그 턴은 system 뒤부터 프롬프트를 모두 다시 계산한다(처음 구현, 10절에서 압축한 턴 20.9 s).

#### 9.3.1 압축한 턴의 KV 재사용

압축한 턴의 프롬프트는 지난 턴의 프롬프트(KV에 있는 것)에서 가운데 메시지 몇 개를 통째로 뺀 것이다. 남는 앞부분(system)과 남는 최근 턴의 KV는 이미 계산되어 있다. 그래서 Engine이 압축한 턴(감사 항목을 쓴 뒤)에 한해 NIF가 이렇게 한다(`native/llama_shim/llmos_llama.cpp`).

1. 공통 접두어 `keep`까지는 그대로 둔다.
2. 프롬프트의 나머지(`tokens[keep..]`)가 KV의 어디서 다시 이어지는지 찾는다(가장 길게 맞는 자리 `q`, 16토큰 이상일 때만).
3. 빠진 구간 `[keep, q)`를 `llama_memory_seq_rm`으로 KV에서 지우고, 그 뒤를 `llama_memory_seq_add`로 빠진 길이만큼 앞으로 옮긴다. llama.cpp가 RoPE를 그만큼 돌려 위치를 맞춘다(llama.cpp의 context shift와 같은 방법, `llama_memory_can_shift`일 때만).
4. 맞은 길이만큼은 계산하지 않고, 새 질문만 계산한다.

**근사다.** 옮긴 KV는 빠진 메시지가 앞에 있을 때 계산한 값이라, 처음부터 다시 계산한 것과 같지 않다. 압축이 턴마다 이어지면 이 차이가 쌓인다. 측정(10.1절)에서 매 턴 옮기기만 하자 8번쯤 연속한 뒤부터 답이 같은 틀("…is made up of several steps…")에 갇혔고, 마지막 세 턴에 준 암호 단어를 하나도 대지 못했다. 처음부터 다시 계산하면 셋 다 맞혔다. 그래서 옮기기는 `llmos.pressure.reuse_gap`번(기본 4) 연속까지만 하고, 그다음 압축한 턴은 system 뒤부터 다시 계산해 쌓인 차이를 지운다. 기본 4에서 암호 단어는 다시 셋 다 맞았다.

규칙은 그대로다. 옮기기는 Gate가 `chat` 턴을 압축하고 `kv_compressed` 감사 항목을 쓴 뒤 그 턴의 생성에만 켠다. `tool`·`awaiting_approval` 턴은 압축하지 않으므로 옮기기도 없다. 응답의 `llmos.shifted_tokens`가 옮겨 쓴 토큰 수다(`llmos.reused_tokens`에 들어 있음). 계약과 OpenAPI는 바뀌지 않는다(`llmos` 객체는 필드를 더 받는다).

### 9.4 `critical`에서 새 세션 거부: 응답 모양

`POST /v1/chat/completions`에서, 내장 엔진일 때, Manager가 `critical`이고 요청이 **새 대화**이면 거절한다. 새 대화 = 메시지에 `assistant`가 하나도 없고 `llmos.task_id`도 없는 요청. 이미 진행 중인 대화(assistant 답이 있는 요청)와 작업의 단계는 받는다. 그 대화의 `chat` 턴은 상한 아래로 압축된다.

```
HTTP/1.1 503 Service Unavailable
retry-after: 30
x-llmos-pressure: critical
content-type: application/json

{"error": {"message": "memory is low (pressure level critical): no new conversation until it recovers; conversations already going on are served",
           "type": "memory_pressure"}}
```

- 상태 코드와 본문은 OpenAPI의 `503`과 `Error` 모양(`message`, `type` 필수) 안에 있다. `type`은 자유 문자열이고 예시 목록에 없는 값이다. OpenAPI의 `503` 설명에 `memory_pressure`를 적는 것은 문서 변경이라 별도 계약 PR(#68)로 냈다.
- `429`(큐가 참)가 아니라 `503`을 쓴 이유: 요청 수가 아니라 기계 상태 때문이고, 같은 요청을 다른 기계로 보내도 되는 상황이다.
- 게이트웨이 모드에는 Engine이 없어 Manager가 `critical`이 되지 않는다. 콘솔은 거절하지 않는다(로컬 사용자 한 명).

### 9.5 검사

- `mix test`의 `LlmOs.PressureTest`: hysteresis(들어가기·나오기·틈 안에서 그대로·한 칸씩 내려감·`free_ram` 방향), 설정, Gate의 응답 경우마다 스키마 검사, `sliding_window`, Manager(heartbeat → directive → hold → exit), `critical`의 503, `kv_compressed` 항목이 `llmos-state` 스키마를 통과하는지.
- `LlmOs.PressurePropertyTest`: `Pressure.tla`의 행동(Move, DiskFails, Arrive, Apply, 턴 끝)을 무작위로 400번 × 최대 30단계 `Gate`에 걸고, 매 단계 `NoCompressOnToolTurn`, `EveryCompressionAudited`, `OneResponsePerDirective`와 모든 메시지의 스키마를 본다. 같은 검사기가 순진한 설계 두 개(`OldCheckAtReceipt`: 적용 때 턴을 보지 않음, `OldSilentCompress`: 버린 뒤 감사)에서는 반례를 찾아야 통과한다.
- 스키마 예시 11개 통과·거절 예시 11개 거절은 `LlmOs.PressureSchemaTest`(PR #58)와 CI `contracts`가 그대로 본다.

## 10. 측정 (2026-12-25)

### 조건

- linux-builder(Ryzen 5 7600, RAM 30 GB, 다른 사용자와 공유. RTX 4090은 게스트가 쓰지 않음), KVM, QEMU(`llmos-qemu` 컨테이너), **게스트 3072 MB, 2 vCPU**(NucBoxG3 VirtualBox VM과 같은 메모리·vCPU. CPU는 N100이 아니므로 속도는 N100 값이 아니다). Asterinas(커널은 linux-builder에 있던 2026-12-13 빌드를 두 이미지에 똑같이 다시 씀), Qwen2.5-0.5B-Instruct Q4_K_M, `llmos.load=mmap`(기본), 컨텍스트 4096, `llmos.console=off`, `llmos.memlog=2000`.
- 구현 전 = `main`(`d8539fb`, v0.3.0), 구현 후 = 이 브랜치. 같은 빌드 방식(`UI=none scripts/build.sh release initramfs`), 같은 모델 볼륨 사본.
- 부하: `scripts/pressure-test.py`. 대화 하나를 턴마다 키운다(매 요청에 기록 전체, OpenAI 클라이언트처럼). 질문마다 약 150단어 답을 요구하고 `max_tokens` 200, `temperature` 0. 40턴 또는 3턴 연속 실패까지. 턴마다 `/healthz`로 기계가 살아 있는지 본다.
- 처음 시도에서 생성이 0.5 tok/s였다. 원인은 linux-builder의 `/dev/kvm`에 사용자 쓰기 권한이 없어 `scripts/run.sh`가 TCG(에뮬레이션)를 고른 것이었다(2026-12-13 빌드도 똑같이 느렸다). 측정 때만 `scripts/qemu.sh`가 `/dev/kvm`을 컨테이너에 넘기게 고쳐 KVM으로 돌렸다(커밋하지 않음). 같은 시간에 다른 측정과 다른 사용자의 부하가 있어 속도는 ±수십 % 흔들린다. 메모리 수치는 흔들리지 않는다.

### 결과

| | 구현 전 (`main`) | 구현 후 |
|---|---|---|
| 성공한 턴 | **18/21**. 19턴째부터 `500 server_error` "prompt has 4130 tokens, context is 4096", 3턴 연속 실패로 중단 | **40/40** |
| 기계가 죽었나 | 아니오(끝까지 `/healthz` 200) | 아니오 |
| 가장 긴 프롬프트 | 4,007토큰 | 3,058토큰(압축 직전 턴) |
| 압박 단계 | — | 14턴 뒤 KV 3,258토큰(≥ 75%)에서 `elevated`/`enter` 한 번. 지시 1개, 답은 `refused`/`no_turn`(쉬는 중에 도착). 상한 2,457토큰 |
| 압축 | — | 15~40턴, 26번 모두 `chat` 턴. `kv_compressed` 감사 항목 26개, 각 항목의 `turn_id`가 그 답의 `id`. 압축 뒤 프롬프트 2,283~2,422토큰. 마지막 턴은 대화 9,107토큰 중 6,686토큰을 버리고 2,421토큰 |
| 턴 시간(평균) | 8.5 s(1~18턴) | 압축 전 5.4 s(1~14턴), 압축한 턴 20.9 s(최대 26.3 s). KV 재사용(9.3.1) 뒤에는 8.4~9.3 s(10.1절) |
| beam.smp `VmRSS` | 로드 뒤 587 MB, 최대 612 MB | 로드 뒤 587 MB, 최대 650 MB |
| `MemFree` 최저 | 2,342 MB | 2,305 MB |

- **구현 전에도 기계는 죽지 않았다.** 과제의 가정(구현 전엔 죽는다)은 이 구성에서 맞지 않았다. llama.cpp는 KV cache를 `n_ctx`만큼 로드 때 잡고, llm-os의 워밍업이 `llama_memory_clear(…, true)`로 그 버퍼를 0으로 채우므로 KV 페이지는 로드 때 이미 모두 상주한다. 대화가 길어져도 RSS는 거의 늘지 않는다(587 → 612 MB). 이 구성에서 긴 대화가 부딪히는 벽은 메모리가 아니라 **컨텍스트 크기**였고, 구현 전에는 그 벽에서 대화가 더 나아가지 못했다(이후 모든 요청이 500).
- **구현 후에는 같은 대화가 40턴까지 이어졌다.** 처음 구현에서는 압축한 턴이 system 뒤부터 프롬프트를 다시 계산해서(재사용 25~26토큰) 4배쯤 느렸다. 9.3.1절로 고친 뒤의 측정이 10.1절이다. 앞 대화를 잊은 것은 감사 로그에 턴마다 남는다.
- `free_ram` 신호는 기본 임계값(256 MB)에 닿지 않았다. 0.5B·3 GB에서 메모리 여유는 2.3 GB였다.
- 첫 구현은 KV가 상한을 넘을 때마다 `hold`를 보내서, 같은 조건의 앞선 40턴 실행에서 지시 17개가 오갔다(모두 `no_turn`, 압축 결과는 같음: 40/40, 26번). 9.2절대로 고친 뒤 지시는 1개다.

### 10.1 압축한 턴의 KV 재사용 (2026-12-25)

같은 조건(위의 게스트, 같은 대화, 40턴)에 이 브랜치의 9.3.1절 구현을 넣고 `llmos.pressure.reuse_gap`만 바꿔 쟀다. 정확도는 40턴 뒤 같은 기록에 질문을 하나씩 따로 붙여 본다: "What was the code word for turn N? Reply with the code word only."(N = 40, 39, 38, 1). 40·39·38턴의 암호 단어(`code280`, `code273`, `code266`)는 압축 뒤에도 컨텍스트에 남아 있고, 1턴의 것은 버려졌다. 같은 시간에 다른 사용자의 부하가 있어 속도는 실행마다 ±30%쯤 흔들린다. 압축 전 턴(1~14턴) 평균을 함께 적는다.

| `reuse_gap` | 실행 | 압축 전 턴 | 압축한 턴(15~40턴, 26번) 평균 | 그중 옮겨 쓴 턴 | 그중 다시 계산한 턴 | 마지막 세 턴 암호 단어 | 40턴 걸린 시간 |
|---|---|---|---|---|---|---|---|
| `0` (늘 다시 계산, 처음 구현과 같음) | 2번 | 4.5~4.7 s | **16.1~20.4 s** (프롬프트 계산 11.6~14.6 s) | — | 26번 | **3/3**, 3/3 | 495~609 s |
| 끝없이 옮김(이 커밋 앞의 구현) | 2번 | 4.4~4.6 s | 5.1~5.3 s (프롬프트 계산 0.44 s) | 26번, 2,196~2,359토큰 옮김 | — | **0/3**, 0/3 ("code word for turn 40 is code word for…") | 210~216 s |
| `4` (기본) | 2번 | 4.9 s, 7.3 s | **8.4 s, 9.3 s** (최대 24.3 s) | 21번, 5.9 s, 6.7 s (프롬프트 계산 0.6 s) | 5번, 19.0 s, 20.1 s | **3/3**, 3/3 | 290 s, 345 s |
| `2` | 1번 | 6.5 s | 10.6 s | 18번, 6.4 s | 8번, 20.0 s | 3/3 | 381 s |

- 끝없이 옮기면 압축한 턴은 압축 전 턴과 거의 같은 시간이 들지만, 답이 무너진다. 답의 앞부분을 보면 15~22턴(옮기기 1~8번째)은 다시 계산할 때와 비슷하다가, 23턴부터 모든 답이 "…is made up of several steps, including the development of…" 틀에 갇혔다. 처음 옮길 때가 아니라 옮기기가 쌓인 뒤에 무너졌으므로, 위치 계산의 버그보다는 근사가 쌓인 것으로 본다. 0.5B는 다시 계산할 때도 29턴쯤부터 비슷한 반복이 조금 보이므로, 답 글보다 암호 단어로 정확도를 본다.
- `reuse_gap=4`는 다섯 번째 압축 턴마다 한 번 다시 계산해서 압축한 턴 평균이 다시 계산할 때의 절반쯤(같은 실행의 압축 전 턴 대비 1.3~1.7배, 다시 계산은 3.6~4.3배)이고, 암호 단어는 늘 다시 계산할 때와 같이 셋 다 맞혔다. 1턴의 암호 단어는 모든 설정에서 대지 못했다(버려졌으므로 맞다).
- 감사: 모든 실행에서 40/40턴, 기계는 끝까지 살아 있었다. `kv_compressed` 항목은 압축한 대화 턴 26개 + 암호 단어 질문 4개 = 30개이고, 항목마다 `turn_id`가 이 클라이언트가 받은 답의 `id` 가운데 하나였다(`scripts/pressure-test.py`가 맞춰 본다). 옮기기를 켜도 감사 항목 수와 순서는 그대로다(옮기기는 감사 항목을 쓴 뒤의 생성에서만 일어난다).

### 다른 확인 (같은 게스트)

| 확인 | 설정 | 결과 |
|---|---|---|
| `critical`에서 새 대화 거부 | `llmos.pressure.free_ram=2900,2950,2800,2850`(MB, 일부러 높게) | 첫 Heartbeat에서 `critical`/`enter`(`free_ram` 2,597 MB ≤ 2,800 MB). 새 대화 → `503`, `type: memory_pressure`, `retry-after: 30`. assistant 답이 있는 대화 → `200` |
| 도구 턴은 압축하지 않음 | `llmos.pressure.kv=5,1,95,90`, `llmos.pressure.target=4,3`(상한 163토큰). 7턴 대화 뒤 상한이 걸린 상태에서 같은 기록으로 도구 턴(`tools: llmos_memory`) 하나, 채팅 턴 하나 | `kv_compressed` 항목 수: 도구 턴 전후 2 → 2, 채팅 턴 뒤 3. 늘어난 항목의 `turn_id`가 그 채팅 답의 `id`. KV 재사용(9.3.1, `reuse_gap=4`)을 넣은 빌드에서 다시 돌려도 2 → 2 → 3, 같은 결과 |

### 남은 것

- 메모리가 실제로 모자라는 조건(1.5B·3B, 함께 도는 ASR/TTS)에서 E1(7절). 이번 측정은 신호 경로와 압축 규칙이 이미지에서 돈다는 것까지다. KV가 로드 때 상주하는 한 KV 압축은 메모리를 돌려주지 않으므로, 메모리 압박을 줄이는 수단으로는 컨텍스트 크기(`llmos.ctx`)와 새 세션 거부가 남는다. 압축이 메모리를 돌려주려면 워밍업의 버퍼 지우기를 빼고(지연 할당) 다시 재야 한다.
- N100 실기 측정. 속도(압축한 턴 가운데 다시 계산하는 턴의 시간)는 N100에서 훨씬 길 것이다.
- `reuse_gap` 기본값 4는 0.5B 한 대화(40턴)에서 정했다. 1.5B·3B나 다른 대화에서 근사가 얼마나 빨리 쌓이는지는 재지 않았다. 옮길 때마다 남기는 앞쪽 KV(attention sink)를 늘리거나, 빠진 구간 바로 뒤 몇 토큰만 다시 계산하는 방법은 해 보지 않았다.
- 디코드 스텝 사이 압축(NIF), `kv_q8_0`, `tokens_per_s` 신호의 기준선, 채팅 화면 표시(5절).
