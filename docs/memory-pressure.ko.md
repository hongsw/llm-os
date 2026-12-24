# 메모리 압박 처리 계약 `llmos-pressure` (계약 초안, 2026-12-24)

메모리가 모자랄 때 llm-os 안의 자원 관리자(Manager)와 추론 엔진(Engine)이 주고받는 메시지 3종, 그리고 그 위에 거는 두 규칙(도구 턴에서는 압축하지 않는다, 압축하면 반드시 감사 기록을 남긴다)을 정한다. **계약만 정하고 구현은 하지 않는다.** 구현은 주인이 이 계약을 승인한 뒤 따로 한다(specs/README.md 3절). **초안이고 고정되지 않았다.** 주인이 고정하기 전까지는 필드가 바뀔 수 있다.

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
- **`critical`에서는 Manager가 새 세션도 받지 않는다**(구현 PR에서 응답 모양을 정한다. 지금 OpenAPI는 바꾸지 않는다).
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
