# 작업과 감사 로그의 영구 저장 (계약, 2026-12-23 초안, 2026-12-24 승인)

지금 작업(`/v1/llmos/tasks`)과 감사 로그(`/v1/llmos/audit`)는 메모리에만 있다. 재부팅하면 모두 사라지고, 작업은 최대 256개까지만 남는다(docs/PLAN.md 8절 "남은 것"). 이 문서는 둘을 데이터 디스크에 남기는 **약속(계약)**을 정한다. 구현은 주인이 이 계약을 승인한 뒤 따로 한다(specs/README.md 3절).

새 통신 방식은 만들지 않는다. 바깥에서 보이는 것은 기존 HTTP 응답에 필드 몇 개가 더해지는 것뿐이고(v1 안), 나머지는 디스크 위 파일 형식이다.

## 1. 한눈에

| 항목 | 정한 것 |
|---|---|
| 어디에 | 데이터 디스크의 `<data>/llmos/state/`(`<data>`는 `/init`이 마운트한 `/data`, `UNIAPP_DATA`). 기준 구성에서는 NVMe 데이터 디스크(ext2, 쓰기 가능)다 |
| 어떤 파일 | `audit.jsonl`(감사 로그, 지금 조각), `audit.1.jsonl`(바로 앞 조각), `tasks.jsonl`(작업) |
| 형식 | JSON Lines. 한 줄에 객체 하나. 줄마다 앞 줄의 SHA-256(`prev`)을 넣어 사슬로 잇는다. 모양은 [`llmos-state.v1.schema.json`](../app/priv/schemas/llmos-state.v1.schema.json) |
| 언제 쓰나 | 기록할 일이 생길 때마다 한 줄 덧붙이고 fsync한 **뒤에** 그 일이 효력을 갖거나 응답이 나간다 |
| 재부팅 뒤 | 감사 로그는 그대로 이어진다(`seq`도 이어짐). 작업은 있던 자리로 돌아온다. **승인 대기만 사라진다**(아래 4절) |
| 한도 | 감사 로그: 조각 1 MiB × 2개, API는 최근 1,000줄. 작업: 256개(지금과 같음), 파일이 4 MiB를 넘으면 다시 써서 줄인다 |
| 디스크 없음 | 지금처럼 메모리에만 둔다(`persistence.mode: "memory"`) |
| 쓰기 실패 | 그 부팅이 끝날 때까지 기록해야 하는 일을 모두 거절한다(`degraded`, 503). 읽기와 작업 없는 채팅은 그대로 |
| 손상 | 부팅 때 사슬을 검사해 `integrity`로 알린다. 고치지 않고 파일은 그대로 둔다. 손상된 작업은 `failed`로 돌아온다 |
| 변조 감지 | 사슬이 손상과 부주의한 손편집을 잡는다. 디스크를 통째로 다시 쓰는 사람은 못 잡는다. 그래서 `head`(사슬 끝 해시)를 API로 보여 주고, 바깥에서 적어 두었다가 비교할 수 있게 한다 |

## 2. 어디에 두나

| 구성 | 데이터 디스크 | 저장 |
|---|---|---|
| VirtualBox 기준 구성(광 디스크 부팅 + NVMe 데이터 디스크), `scripts/run.sh` 기본(QEMU + NVMe) | `/dev/nvme0n1`을 `/data`에 ext2 쓰기 가능으로 마운트(docs/console.md) | `disk` |
| QEMU `-kernel`로 모델 볼륨 없이 부팅(게이트웨이 시험 등) | 없음 | `memory` |
| N100 USB 이미지 | 없음(모델이 initramfs의 `/models`) | `memory` |

`/data/llmos/`에는 이미 `setup.json`, `upstream_api_key`, `admin_token`, `api_key`가 있다. 상태 파일은 그 아래 `state/`에 따로 둬서, 첫 화면 설정을 지우는 일(`setup.json` 삭제)과 섞이지 않게 한다.

명령줄 `llmos.persist=off`이면 디스크가 있어도 `memory`로 둔다(측정이나 시험용).

이미지는 그대로 불변이다(docs/PLAN.md 5절). 바뀌는 것은 데이터 디스크의 파일뿐이다.

## 3. 형식

### 3.1 줄 하나

```json
{"llmos_state":1,"kind":"audit","prev":"<앞 줄의 sha256>","entry":{"seq":7,"at":1798000000,"change":"set", ...}}
{"llmos_state":1,"kind":"task","prev":"<앞 줄의 sha256>","task":{"id":"chat.2026-12-21.temp-down", "machine":{...}, ...}}
```

- `entry`는 `GET /v1/llmos/audit`가 보여 주는 항목 그대로다(OpenAPI의 `AuditEntry`).
- `task`는 작업을 있던 자리로 되돌리는 데 필요한 것 전부다: 봉인한 지시 원문(`instruction`)과 그 해시(`contract_sha256`), 봉인 시각(`started_at`, 유닉스 초), 쓴 시간(`wall_s`), 기준값(`baseline`), 봉인 때의 감사 번호(`audit_start`), 상태 기계(`machine`, `LlmOs.Task.Machine`의 필드 그대로), 술어 결과, 외부 판정 대기 목록, 승인 id들, 쓴 토큰, 이 작업이 마지막으로 센 변경의 감사 번호(`last_change_seq`).
- 예시는 [`specs/state/examples/`](../specs/state/examples/), 거절돼야 하는 줄은 [`specs/state/invalid/`](../specs/state/invalid/). CI `contracts`가 검사한다.

### 3.2 해시 사슬

- `prev`는 **앞 줄의 바이트 그대로**(끝의 줄바꿈 제외)의 SHA-256, 소문자 16진수 64자다.
- 감사 로그의 맨 처음 줄과 `tasks.jsonl`의 첫 줄은 0 64개.
- 감사 로그 조각을 바꿀 때(5절) 새 조각의 첫 줄은 앞 조각 마지막 줄의 해시를 갖는다. 사슬이 조각을 건너 이어진다.
- `tasks.jsonl`은 다시 쓸 때(5절) 사슬이 새로 시작한다. 다시 쓰는 것은 llm-os 자신의 일이고, 작업 기록은 "마지막 줄이 이긴다"라서 옛 줄이 필요 없다.

### 3.3 왜 이 형식인가

- **덧붙이기만 한다.** 전원이 갑자기 꺼져도(종료 명령이 없다. `LlmOs.Setup`과 같은 이유) 잃는 것은 쓰던 마지막 한 줄뿐이다. 그 줄은 fsync 전이라 응답이 나가지 않았고, 그래서 그 일은 효력이 없었다(4.1절).
- **JSON Lines.** 새 의존성이 없다(Elixir 내장 `JSON`). 사람이 `cat`, `jq`로 읽을 수 있다. DETS·SQLite는 이미지에 넣을 것이 늘고, Asterinas에서 검증한 적이 없다.
- **사슬.** 줄 하나를 고치거나 지우면 다음 줄에서 어긋난다. 비용은 줄마다 SHA-256 한 번이다.

## 4. 쓰는 순서와 재부팅 뒤 복원

### 4.1 쓰는 순서

| 일 | 순서 |
|---|---|
| 설정 변경(`set`, `revert`) | 감사 줄을 쓰고 fsync → 그다음 메모리의 설정을 바꿈 → 응답. 쓰기가 실패하면 설정은 바뀌지 않고 도구 결과는 오류 |
| 외부 판정(`external_verdict`, PR #52) | 감사 줄 fsync → 작업 줄 fsync → 응답 |
| 작업 한 단계(발행, 채팅 시작, 읽기 도구, 승인 요청, 승인, 변경, 넘김, 판정) | 새 상태를 계산 → 작업 줄 fsync → 그다음 메모리에 반영 → 응답 |
| 승인된 변경이 있는 단계 | 작업 줄(승인 받음) fsync → 감사 줄 fsync, 설정 바꿈 → 작업 줄(변경 셈) fsync |
| 부팅 | 아래 4.3의 복원을 끝내고 `boot` 감사 줄을 쓴 뒤에 HTTP를 받는다 |

원칙은 하나다: **기계가 한 일은 디스크에 있는 기록보다 앞서지 않는다.** 그래서 재부팅 뒤 복원한 상태는 마지막으로 실제 있었던 상태이거나, 응답이 나가지 않은 한 걸음 전이다.

### 4.2 무엇이 남고 무엇이 사라지나

| 것 | 재부팅 뒤 |
|---|---|
| 감사 로그 | 남는다. `seq`는 이어서 매긴다(되풀이 없음). 부팅마다 `change: "boot"` 줄이 하나 생긴다 |
| 작업 | 남는다. 단계, 시도 수, 쓴 단계·토큰·시간, 술어 결과, 외부 판정 대기가 그대로다 |
| 설정(`temperature`, `max_tokens`의 덮어쓴 값)과 되돌리기 스택 | **지금처럼 사라진다**(기본값으로 시작, PLAN 5절). `boot` 줄의 `before`가 마지막 값, `after`가 기본값이라 기록에는 남는다 |
| 대기 중인 승인(`POST /v1/llmos/approvals/{id}`) | **사라진다.** 승인 카드 뒤에는 멈춰 있는 대화(도구 루프)가 살아 있는 프로세스로 있다. 그것은 디스크에 담을 수 없다. 옛 id로 승인하면 404 |

### 4.3 작업은 어디로 돌아오나

| 재부팅 때 작업이 있던 곳 | 돌아온 곳 | `restore` 표시 |
|---|---|---|
| `plan`, `run` | 그대로 | 없음 |
| `await`(관리자 승인 대기) | `run`. 승인 요청은 사라졌고, 에이전트가 다시 청할 수 있다. 거절(`denied`)로 치지 않는다. 관리자가 거절한 것이 아니기 때문이다 | `approval_lost` |
| `run`인데 승인을 받고 아직 쓰지 않음 | `run`, 승인은 버린다(`approved: false`). 그 승인은 재부팅 전 상태를 보고 내린 것이다 | `approval_lost` |
| 승인한 변경의 감사 줄은 있는데 작업 줄은 아직 셈하지 않음(두 줄 사이에 꺼짐) | 감사 로그를 믿고 그 변경을 한 단계로 센다(쓴 단계 +1, 변경 +1). 변경 직후 불변식은 다시 평가하지 않는다. 그 변경의 효과는 재부팅이 이미 기본값으로 지웠다 | `change_reconciled` |
| `check`(판정기가 평가하던 중) | 부팅 뒤 바로 다시 평가한다. 설정이 기본값으로 돌아갔으니 `setting` 술어는 거짓이 될 수 있고, 그러면 다음 라운드나 `failed`다. 그것이 지금 기계의 사실이다 | `rechecked` |
| `awaiting_external_judge` | 그대로. 외부 판정기는 재부팅 뒤에도 판정을 보낼 수 있다(봉인과 `contract_sha256`이 디스크에 있으므로 같다). 받으면 PR #52 규칙대로 llm-os 술어를 다시 평가하므로, 재부팅으로 바뀐 설정이 반영된다 | 없음 |
| `done`, `failed` | 그대로 | 없음 |
| 기록이 검사에 걸림(사슬 어긋남, 지시 해시 불일치) | `failed`. 판정이 있었어도 믿지 않는다 | `corrupt_record` |

시간 예산(`budget.wall_s`)은 봉인 시각(`started_at`)부터 **기계 시계로** 센다. 꺼져 있던 시간도 들어간다. 시계가 뒤로 갔으면 디스크에 마지막으로 적은 `wall_s`보다 작게 세지 않는다. 지금 코드는 부팅마다 0이 되는 단조 시계(`started_ms`)를 쓰므로 구현에서 바꾼다.

단계·시도·토큰 예산은 디스크에 있으므로 재부팅으로 돌려받지 못한다. 재부팅을 되풀이해 예산을 늘리는 길을 막는 것이 핵심이다(TLA+ `OldNoPersist` 반례, 7절).

### 4.4 되돌리기 제안과 재부팅

`failed` 작업의 `rollback_required`는 남는다. 다만 재부팅이 설정을 이미 기본값으로 돌려놓았으므로, 제안된 되돌리기 도구는 "되돌릴 것 없음"으로 끝날 수 있다. 되돌리기는 여전히 관리자 승인이 필요한 변경이다.

## 5. 용량 한도와 회전

| 파일 | 한도 | 넘으면 |
|---|---|---|
| `audit.jsonl` | 1 MiB | 줄을 쓴 뒤 1 MiB 이상이면 `audit.jsonl`을 `audit.1.jsonl`로 이름을 바꾸고(옛 `.1`은 지워짐) 새 `audit.jsonl`을 연다. 새 조각 첫 줄의 `prev`는 앞 조각 마지막 줄의 해시 |
| `audit.1.jsonl` | 1 MiB | 다음 회전 때 지워진다 |
| `tasks.jsonl` | 4 MiB | 지금 남아 있는 작업마다 마지막 줄 하나씩만 새 파일(`tasks.jsonl.tmp`)에 쓰고 fsync, 이름을 바꿔 덮고, 디렉터리를 fsync |
| 작업 수 | 256 | 지금 규칙 그대로: 가장 오래된 끝난 작업부터, 모두 살아 있으면 가장 오래된 것. 부팅 때 복원하면서도 같은 규칙으로 256개로 맞춘다 |
| API의 감사 항목 | 1,000 | 지금 그대로. `dropped`는 "가장 새 `seq` − 보여 준 수" |

감사 항목은 한 줄 300바이트 안팎이라 1 MiB에 3,000줄쯤, 두 조각이면 6,000줄쯤이 디스크에 남는다. 합쳐 디스크를 많아야 약 10 MiB(회전·다시 쓰기 중 잠깐 두 배) 쓴다. 데이터 디스크는 모델 파일이 들어가는 GB 단위라 문제가 되지 않는다.

이름 바꾸기(rename)와 fsync가 Asterinas ext2에서 제대로 되는지는 구현 PR에서 확인한다. 안 되면 이름 바꾸기 대신 두 파일을 번갈아 쓰는 방식으로 바꾸고, 계약(이 절과 스키마 설명)을 고치는 PR을 먼저 연다.

## 6. 손상, 디스크 없음, 쓰기 실패

| 상황 | 동작 | 보이는 곳 |
|---|---|---|
| 데이터 디스크가 없음, 또는 `llmos.persist=off` | 메모리에만 둔다(지금과 같음). 변경·작업 모두 정상 | `persistence.mode: "memory"` |
| 디스크는 있는데 부팅 때 `state/`를 만들거나 쓸 수 없음(읽기 전용 마운트 등) | `degraded` | `mode: "degraded"`, `reason` |
| 실행 중 쓰기 실패(가득 참, I/O 오류) | 그 순간부터 그 부팅이 끝날 때까지 `degraded` | 같음 |
| `degraded`일 때 | 기록해야 하는 일을 모두 거절: 새 작업, 작업의 단계(작업을 지정한 채팅, 넘김, 외부 판정)는 503 `persistence_degraded`, 바꾸는 도구는 설정을 바꾸지 않고 오류를 돌려준다. 읽기(상태, 감사, 작업 조회)와 작업 없는 채팅은 그대로 | 503 응답, 도구 결과 |
| 마지막 줄이 잘림(줄바꿈 없음이나 해석 불가, 그리고 파일의 마지막 줄) | 전원이 꺼진 흔적으로 보고 그 줄을 버린다(파일을 마지막 온전한 줄까지 자름). 응답이 나간 적 없는 줄이다 | `boot` 줄의 `restored.truncated_tail` |
| 중간 줄이 해석 불가, 형식 번호를 모름, 사슬 어긋남 | 그 파일을 `broken`으로 알린다. 고치지 않고 파일은 그대로 둔다. 감사: 어긋난 뒤의 항목도 읽어 보여 준다. 작업: 어긋난 줄이나 그 뒤에 줄이 있는 작업은 `failed`(`corrupt_record`). 새 줄은 디스크의 마지막 줄에 이어 쓴다 | `integrity`(상태, 감사 응답, `boot` 줄), `audit_broken_at` |
| 감사 로그의 끝이 사라짐(어떤 작업의 `last_change_seq`나 `audit_start`가 감사 로그의 가장 큰 `seq`보다 큼) | 감사 `broken`. `seq`는 본 것 중 가장 큰 값 다음부터 매겨 되풀이하지 않는다 | `integrity.audit` |
| 파일이 아예 없음 | 처음 부팅으로 본다(빈 기록) | — |

쓰기 실패 때 거절하는 이유: 영구 저장의 약속은 "한 일은 모두 기록이 남는다"이다. 기록을 못 남기는 상태에서 일을 계속하면 재부팅 뒤 복원한 상태가 실제보다 뒤처지고, 그 틈으로 예산을 돌려받거나 기록 없는 변경이 생긴다. 기계가 하는 변경은 생성 기본값뿐이라 거절해도 잃는 것이 작다.

손상 때 부팅을 막지 않는 이유: 기록 하나가 상했다고 기계가 서지 않으면 고치러 들어갈 길도 막힌다. 대신 손상을 숨기지 않고 응답마다 보인다.

## 7. 감사 로그 변조 감지

| 무엇을 하면 | 잡나 |
|---|---|
| 줄 하나의 값을 고침, 줄 하나를 지움, 줄 순서를 바꿈 | 잡는다(다음 줄의 `prev`가 어긋남) |
| 끝의 줄 몇 개를 지움 | 감사 로그만 보고는 못 잡는다. 작업 기록이 더 큰 감사 번호를 알고 있으면 잡는다(6절). 바깥에 적어 둔 `head`와 비교하면 잡는다 |
| 사슬을 다시 계산해 파일을 통째로 다시 씀 | 못 잡는다. 바깥에 적어 둔 `head`와 비교해야 잡는다 |

`GET /v1/llmos/audit`의 `head`는 감사 파일 마지막 줄의 SHA-256이다. 코디네이터나 사람이 `head`와 가장 새 `seq`를 기계 밖에 적어 두면, 나중에 디스크의 파일이 그 줄을 거쳐 이어지는지 확인할 수 있다. 서명(키)은 넣지 않았다. 디스크에 키를 두면 디스크를 쓸 수 있는 사람이 키도 읽고, 명령줄의 관리 토큰을 키로 쓰면 토큰을 바꿀 때 옛 기록을 검증할 수 없게 된다. 서명된 관리 토큰(PR #54)이 들어오면 그 공개키 체계로 `head`에 서명하는 것은 다음 단계로 둔다.

## 8. 계약 변경 목록과 호환

| 파일 | 바뀐 것 | 호환 |
|---|---|---|
| `app/priv/schemas/llmos-state.v1.schema.json` (새 파일) | 디스크 위 줄의 형식 | 새 계약 |
| `specs/state/examples/`, `specs/state/invalid/` (새 디렉터리) | 예시 3개, 거절될 줄 6개 | — |
| `.github/workflows/contracts.yml` | 위 둘 검사 | — |
| `specs/openapi/llmos.v1.yaml` | `Status.persistence`, 감사 응답의 `head`·`integrity`·`persistence`, `AuditEntry.change`에 `boot`(`restored`), `seq` 설명(재부팅을 건너 이어짐), `Task.restore`, `spent.wall_s` 설명, 503 `persistence_degraded`(작업 발행·넘김·외부 판정·작업 지정 채팅), 승인 404 설명 | v1 안. 응답에 필드가 늘고, `change`에 값이 하나 는다. `set`/`revert`(그리고 #52의 `external_verdict`)만 가정한 클라이언트는 `boot`를 건너뛰어야 한다. llm-os 안에서는 ClaimCheck, 감사 술어가 이미 `set`·`revert`만 읽도록 정해져 있다(#52) |
| `specs/tla/Approval.tla`와 cfg | 재부팅(`Reboot`), 감사 로그를 디스크에 두는지(`PersistAudit`), 새 불변식 `AuditKeepsEverything`, 반례 `OldMemoryAudit` | — |
| `specs/tla/Task.tla`와 cfg | 재부팅, 단계마다 기록하는지(`PersistSteps`), 새 불변식 `BudgetAcrossReboots`, 반례 `OldNoPersist` | — |
| `specs/README.md`, `docs/formal/approval.md`, `docs/task-judge.ko.md` | 계약 목록, 모델이 다루는 범위, 작업 보관 설명 | — |

## 9. TLA+ 모델

**승인 모델(`Approval.tla`).** `Reboot`을 더했다: 설정과 되돌리기 스택은 기본값으로, 진행 중인 대화(대기, 승인됨, 적용 직후)는 끊김(`cut`)으로, 감사 로그(`log`)는 `PersistAudit`이면 그대로다. 유령 변수 `ran`이 지금까지 실제로 실행된 변경을 잊지 않고 담는다.

- `AuditKeepsEverything`: 감사 로그의 성공 항목은 실행된 변경 전부와 같다. 재부팅을 건너서도.
- `LogMatchesState`는 "이번 부팅의 항목을 기본값부터 다시 돌리면 지금 설정"으로 고쳤다.
- 끊긴 대화는 다시 실행되지 않으므로, 재부팅 전 승인이 재부팅 뒤 쓰이는 일이 없다(`OneApprovalOneRun`이 그대로 성립).

**작업 모델(`Task.tla`).** `Reboot(w, i)`을 더했다: `await` → `run`, 쓰지 않은 승인은 버림, 바깥 세계와 불변식은 아무 값이나 될 수 있음(설정이 기본값으로 돌아감). 유령 변수 `used`, `rounds`가 재부팅을 건너 쓴 단계와 시작한 라운드를 센다.

- `BudgetAcrossReboots`: 재부팅을 건너서도 단계 예산과 시도 예산을 넘지 않는다.
- 나머지 불변식(`NoFalseDone`, `NoChangeWithoutApproval`, `FailedOffersRollback` 등)도 재부팅이 있는 채로 검사한다.

| 설정 | 기대 | 결과(로컬, TLC 1.8.0) |
|---|---|---|
| `Approval.cfg`(대화 2, 주입 5종, 재부팅 1) | 위반 없음 | 9,732,096 상태, 위반 없음 |
| `Approval3.cfg`(대화 3, 주입 1종, 재부팅 1) | 위반 없음 | 13,335,552 상태, 위반 없음 |
| `OldMemoryAudit.cfg`(감사 로그가 메모리에만, 지금 코드) | `AuditKeepsEverything` 위반 | 위반(변경 하나 적용 → 재부팅) |
| `Task.cfg`(재부팅 1) | 위반 없음 | 162,280 상태, 위반 없음 |
| `OldNoPersist.cfg`(작업을 발행 때만 기록) | `BudgetAcrossReboots` 위반 | 위반(단계를 쓰고 재부팅하면 예산을 돌려받음) |
| 나머지 `Old*.cfg` | 전과 같은 반례 | 같음(재부팅 0으로 둠) |

`ApprovalFull.cfg`(`--full`)는 재부팅 0으로 두었다(재부팅을 넣으면 수 배로 늘어 CI 밖에서도 오래 걸린다).

모델이 다루지 않는 것: 두 줄 사이에서 꺼지는 경우(4.3의 `change_reconciled`)는 모델에서 변경이 한 걸음이라 나타나지 않는다. 복원 규칙이 그 경우를 한 걸음으로 맞추고, 구현 PR의 시험이 본다.

## 10. 구현 PR에서 할 것

- `LlmOs.Store`(새 모듈): 줄 쓰기(fsync), 사슬, 회전, 다시 쓰기, 부팅 때 읽기·검사. `LlmOs.Control`과 `LlmOs.Task`가 이것을 거쳐 쓴다. 감독 트리에서 둘보다 먼저 시작한다.
- `LlmOs.Task.Machine`에 `lose_approval/1`(`await` → `run`, 승인 버림). `task_property_test`가 모델의 `Reboot`과 대조한다.
- 시간 예산을 `started_at`(기계 시계) 기준으로.
- 시험(`mix test`):
  - 재부팅 흉내: `Store`·`Control`·`Task`를 멈췄다가 같은 디렉터리로 다시 시작한 뒤, 감사 항목과 `seq`, 작업의 단계·예산·결과가 그대로인지. 승인 대기 작업은 `run`과 `approval_lost`, 옛 승인 id는 404.
  - 마지막 줄 잘림, 중간 줄 변조, 지시 해시 불일치, 감사 끝 삭제.
  - 쓰기 실패(읽기 전용 디렉터리): 503, 바꾸는 도구 오류, 설정 그대로.
  - 회전·다시 쓰기 뒤에도 사슬과 복원이 맞는지.
  - 디스크 없음: 지금 시험이 모두 그대로 통과.
- 실기 확인(linux-builder, KVM): Asterinas와 linux-min 둘 다에서 NVMe 데이터 디스크에 쓰고 QEMU를 끄고(전원 차단) 다시 켠 뒤 기록이 남는지. rename·fsync 동작, fsync 한 번에 걸리는 시간.
- CI `test`, `tla`, `contracts` 통과.

## 11. 주인 결정 (2026-12-24 확정)

주인이 이 계약을 승인했다. 계약 PR에서 물은 5개는 모두 제안대로다.

1. 쓰기 실패 때 거절한다(503 `persistence_degraded`, 바꾸는 도구는 오류).
2. 시간 예산에 꺼져 있던 시간도 넣는다.
3. 설정(덮어쓴 값)은 재부팅하면 기본값이다(PLAN 5절 그대로).
4. 승인 대기 작업은 `run`으로 돌린다(`approval_lost`).
5. 한도: 감사 1 MiB × 2 조각, 작업 파일 4 MiB, 작업 256개.

## 12. 구현 (2026-12-24)

- `LlmOs.Store`가 파일을 쓰고 읽는다. 감독 트리에서 `LlmOs.Control`, `LlmOs.Task`보다 먼저 시작하고, 둘은 `init`에서 읽어 온 것을 받는다. `LlmOs.Task.Machine.reboot/1`(모델의 `Reboot`)과 `corrupt/1`이 더해졌고, `task_property_test`가 `reboot/1`을 모델과 대조한다.
- 시험은 `app/test/persistence_test.exs`(재부팅 흉내 14개: 감사 로그와 번호, 작업 복원, 승인 대기 소실, `change_reconciled`, `rechecked`, 잘린 마지막 줄, 감사 줄 변조, 작업 기록 손상, 지시 해시 불일치, 쓰기 불가 디렉터리, 회전·다시 쓰기, 디스크 위 줄의 스키마, 디스크 없음).
- 사슬이 어긋난 작업 줄은 그 줄과 **바로 앞 줄** 모두 믿지 않는다. 어긋남은 앞 줄이 바뀌어도 생기기 때문이다.
- 계약과 다른 점 하나: Erlang의 파일 API로는 디렉터리를 fsync할 수 없어서, 회전과 다시 쓰기 뒤 디렉터리는 fsync하지 않는다. 이름 바꾸기 직후 전원이 꺼지면 바뀌기 전이나 뒤의 파일이 남는다(둘 다 읽을 수 있다). 디렉터리 항목은 13절의 고침으로 디스크에 닿는다. Asterinas는 다음 fsync 때 파일 시스템 전체를 쓰고, Linux는 동기 마운트라 이름 바꾸기가 바로 쓰인다.
- Asterinas ext2의 fsync 확인: 13절(2026-12-25). 고치기 전에는 저장 직후 전원을 끊으면 잃었다.

## 13. 전원 차단 실기 확인과 고침 (2026-12-25)

설정·API 키·상태 기록을 저장한 직후 전원을 끊어도 다음 부팅에 남는지 실기에서 확인했다. 남지 않아서 고쳤다. 계약은 바꾸지 않았다.

### 13.1 시험

`scripts/powercut-test.py`(linux-builder, QEMU/KVM, 새 데이터 볼륨 `mkconfig-volume.sh`). 한 회차는 같은 볼륨으로 세 번 부팅하고, 할 일이 끝난 순간마다 QEMU를 바로 죽인다(종료가 아니라 전원 차단).

| 부팅 | 하는 일 | 다음 부팅에서 확인 |
|---|---|---|
| 1 | `POST /v1/llmos/setup`(gateway, 호스트의 상류, API 키 a). 200이 오면 바로 차단 | 설정·`has_api_key`, 채팅이 키 a로 상류에 닿음, 감사 로그에 부팅 기록 2개 |
| 2 | 키 b로 다시 저장(새 파일이 아니라 덮어쓰기). 바로 차단 | 키 b, 부팅 기록 3개 |

부팅 기록은 HTTP가 응답하기 전에 fsync되므로, 부팅 k 직후에 차단해도 k개가 남아야 한다. 직렬 콘솔에 ext2/ext4 오류가 있거나 상태가 `degraded`이면 실패로 센다.

### 13.2 원인

| 커널 | 증상(고치기 전) | 원인 |
|---|---|---|
| Asterinas `ec5bb9e` | 3회차 중 0회차가 남음. 부팅 2·3마다 설정·키가 없고(첫 화면이 다시 나옴), 앞 부팅의 감사 줄도 없음. 30초 넘게 켜 두면 남음 | ext2 파일 fsync가 그 파일의 데이터·간접 블록·inode 표만 쓴다. 새 파일의 디렉터리 항목과 블록·inode 비트맵·그룹 서술자·슈퍼블록은 캐시에 남아, init이 30초마다 부르는 `sync(2)`(`uniapp.sync_s`) 때에야 디스크에 닿는다 |
| linux-min 6.18(ext4 드라이버가 ext2를 맡음) | 5회차 중 0회차가 남음(두 번 돌림). 설정·키는 남지만 부팅 2에서 `EXT4-fs error ... failed to insert inode 13: doubly allocated?`, `block bitmap corrupt`, 이어서 상태 쓰기가 `:eio`로 `degraded`(재부팅까지 쓰기 거절) | Linux도 파일 fsync에 비트맵을 쓰지 않는다. 파일과 inode는 디스크에 있는데 비트맵에는 비어 있다고 남아, 다음 부팅이 같은 inode·블록을 또 준다 |

Erlang의 파일 API로는 디렉터리를 fsync할 수도, `sync(2)`/`syncfs(2)`를 부를 수도 없다. 그래서 Asterinas 쪽은 llm-os 안에서 우회할 수 없다.

### 13.3 고침

- **Asterinas 패치 9013**(`builder/asterinas-patches/9013-ext2-fsync-syncs-filesystem.patch`): ext2 파일의 `fsync`/`fdatasync`가 `syncfs`처럼 파일 시스템 전체를 쓴다. 캐시의 모든 inode(디렉터리 포함), 비트맵, 그룹 서술자, 슈퍼블록을 쓰고 장치를 flush한다. 업스트림 초안: [asterinas-upstream-ext2-fsync.md](asterinas-upstream-ext2-fsync.md)(게시하지 않음, 주인 승인 뒤).
- **linux-min**: 세 가지가 함께 필요했다. 하나씩 더해 가며 시험했다.
  1. init이 데이터 볼륨을 `MS_SYNCHRONOUS`로 마운트한다(`builder/init-patches/0002`). ext4 드라이버만으로는 여전히 5회차 중 0회차였다. ext4는 no-journal에서 새 inode의 비트맵을 동기 마운트에서도 바로 쓰지 않는다.
  2. linux-min이 ext2를 ext4 드라이버 대신 ext2 드라이버(`CONFIG_EXT2_FS`)로 읽는다. 이 드라이버는 동기 마운트면 비트맵과 디렉터리 항목을 바로 쓴다. 그래도 5회차 중 0회차였다. 설정·키는 남았지만 `EXT2-fs error: ext2_lookup: deleted inode referenced: 15`가 났다. 부팅 때 만들고 아직 쓰지 않은 `tasks.jsonl`의 디렉터리 항목은 디스크에 있는데, inode는 fsync 전이라 비어 있었다.
  3. `LlmOs.Store`가 상태 파일을 열자마자 fsync한다(`open_append/1`). 부팅마다 fsync가 두 번 는다.
  ext2 드라이버는 업스트림에서 deprecated(2038년 이후 시각 미지원)다. 그때까지 바꿀 대안은 저널 있는 볼륨이다. 다만 Asterinas가 ext2만 읽으므로 볼륨 형식을 바꾸는 일이 되고, 계약 밖이다.

### 13.4 결과

| 커널·구성 | 회차 | 남음 | 저장 응답 시간(첫 저장 / 덮어쓰기) |
|---|---|---|---|
| Asterinas, 고치기 전 | 3 | 0 | 1.0 s / 0.12 s |
| Asterinas + 9013 | 5 | 5 | 1.0 s / 0.07–0.12 s |
| Asterinas + 9013 + init 0002 + Store | 15 | 15 | 1.0 s / 0.1 s |
| linux-min, 고치기 전(ext4 드라이버) | 10 | 0 | 0.3 s / 0.08 s |
| linux-min + 동기 마운트(ext4 드라이버) | 5 | 0 | |
| linux-min + 동기 마운트 + ext2 드라이버 | 5 | 0 | |
| linux-min + 동기 마운트 + ext2 드라이버 + Store | 15 | 15 | 0.3 s / 0.07–0.12 s |

저장 응답 시간은 `POST /v1/llmos/setup` 전체(백엔드 바꾸기 포함)다. Asterinas의 첫 저장 1 s는 고치기 전에도 같았다. `LLMOS listening`까지의 부팅 시간은 Asterinas 4.3–5.2 s에서 4.4–6.1 s, linux-min 4.7–5.4 s다.

시험한 이미지의 앱은 PR #69 브랜치(시간대) 기준이다. 이 PR이 바꾸는 앱 코드는 `LlmOs.Store`뿐이고, 저장 경로(`LlmOs.Setup`, `LlmOs.Store`)는 main과 같다.

남은 것:

- 감사 회전과 작업 파일 다시 쓰기(이름 바꾸기) 직후의 차단은 시험하지 않았다. 한도(1 MiB, 4 MiB)를 명령줄로 줄일 수 없다. 이름 바꾸기는 Asterinas에서는 다음 fsync 때, Linux에서는 바로 디스크에 닿는다.
- QEMU의 NVMe/virtio 쓰기 캐시는 기본값(writeback)이다. QEMU를 죽이면 호스트 페이지 캐시에 있던 것은 남는다. 그래서 이 시험은 게스트가 장치에 보내지 않은 것을 잡지만, 장치의 쓰기 캐시를 잃는 경우는 잡지 않는다. flush는 두 커널 모두 fsync 때 보낸다.
