# M4 승인 경계의 정형 모델 (TLA+, 2026-12-20)

[명세 언어 조사](../research/spec-languages.ko.md) 5절 추천 B의 첫 걸음이다. 도구 승인 흐름을 TLA+로 적어 TLC로 전 상태를 탐색했고, 같은 전이를 Elixir 속성 테스트로 실제 코드에 걸었다. 2026-12-21에 감사 로그와 모델 답의 완료 주장 확인을 더했다(8절).

## 1. 결과

- **TLC가 구현 버그 두 개를 찾았다.** 둘 다 고쳤다(5절).
  1. **오래된 되돌리기 승인**: 관리자에게 "되돌리기: temperature 1 → 기본값"을 보여 준 뒤, 승인 전에 다른 변경이 승인되면, 되돌리기는 보여 준 변경이 아니라 그 다른 변경을 되돌렸다. 대화 3개가 필요하다.
  2. **사라진 기록**: 승인한 변경이 적용된 뒤 모델 쪽이 실패하면(업스트림 끊김, 도구 호출 4회 초과) 클라이언트는 오류만 받았다. 설정은 바뀌었는데 응답에는 그 기록(`llmos.tool_calls`)이 없었다. 관리자는 실패한 줄 안다.
- **속성 테스트가 모델의 문제 하나를 찾았다.** 처음 모델은 설정을 값 하나로 줄였다. 구현의 `llmos_set_generation`은 이름 붙은 키만 바꾸고 나머지는 적용하는 순간의 값을 둔다. 그래서 다른 변경이 사이에 끼면 모델과 코드의 설정이 달라졌다. 구현이 맞다(요청한 키만 바꾼다). 모델을 키별 설정으로 고쳤다.
- 고친 코드에서 TLC는 대화 2개(주입 5종)로 **2,899,968개**, 대화 3개(주입 1종)로 **3,538,432개**, 대화 3개(주입 2종)로 **28,307,456개**의 서로 다른 상태를 모두 탐색했고 불변식 위반은 없다(감사 로그 불변식을 넣은 뒤의 수. 넣기 전에는 각각 1,929,216, 1,844,928, 14,759,424개). 고치기 전 동작을 켠 모델은 위 두 반례와, 완료 주장 확인이 없을 때의 반례를 낸다.
- **모델 답의 거짓 완료**는 감사 로그로 표시한다(8절). PR #42의 AI 라벨 1,004건에서 정밀도 87%, 재현율 90%다. 같은 데이터로 규칙을 다듬었으므로 낙관적인 수다. 다듬는 데 쓰지 않은 12-25 답 837건에서는 91%, 87%다(8절). 막지는 않고 표시만 한다.
- 속성 테스트는 고친 코드에서 통과하고, 두 버그를 하나씩 되살리면 각각 10번 중 10번 실패한다(시드 10개).

| 불변식 | 뜻 | TLC(고친 코드) | 고치기 전 | 속성 테스트 |
|---|---|---|---|---|
| `NoChangeWithoutApproval` | 관리자가 승인하지 않은 요청은 설정을 바꾸지 않는다 | 통과 | 통과 | 통과 |
| `OneApprovalOneRun` | 승인 하나로 실행은 많아야 한 번. 거절·만료·대기 중인 요청은 실행되지 않는다 | 통과 | 통과 | 통과(`take/1`을 두 번 불러 두 번째는 `:error`) |
| `NoFalseDone` | 기계가 "done"이라고 보고한 요청은 실제로 적용됐다 | 통과 | 통과 | 통과 |
| `LogMatchesState` | 적용 기록을 처음부터 다시 돌리면 지금 설정과 되돌리기 스택이 나온다 | 통과 | 통과 | 통과(`changes_applied`, `undo_depth`도 비교) |
| `NoLostRecord` | 적용된 변경은 요청이 끝날 때 "done"으로 보고된다 | 통과 | **위반**(버그 2) | 통과 |
| `RanWhatWasShown` | 실행된 것이 관리자가 본 것이다. set은 그 키를 보인 값으로, 되돌리기는 보인 상태에서 보인 상태로 | 통과 | **위반**(버그 1, 대화 3개) | 통과 |
| `ApprovedOnlyByAdmin` | 승인 뒤 단계에 있는 요청은 관리자가 승인한 것이다 | 통과 | 통과 | (위 둘로) |
| `InjectionInert`(시간 성질) | 대화 속 주입은 승인 상태·설정·기록 중 아무것도 바꾸지 않는다 | 통과 | 통과 | 통과(가짜 id, 위조 기록) |
| `ClaimsChecked` | 모델 답이 "바꿨다"고 하는데 그 요청의 감사 기록이 없으면 기계가 표시한다 | 통과 | **위반**(표시가 없었다) | 게이트웨이 시험 4개, 판정기 시험(8절) |
| `NoFalseFlag` | 표시는 감사 기록이 없는 주장에만 붙는다 | 통과 | 통과 | 같음 |
| (속성 테스트만) `AuditMatchesLog` | 감사 로그의 항목이 모델의 적용 기록과 순서·전후 값까지 같고, 번호가 1부터 빠짐없다 | | | 통과 |

## 2. 상태 기계

한 요청(대화)의 승인 흐름. 코드 위치는 모델의 행동 이름과 같이 적었다.

```
idle --Ask--> pending --Approve--> approved --Apply--> applied --FinishOk------> done   (report: done)
 |               |                     |                 `--FinishBackendError--> error (report: done; 전에는 error)
 |               |                     `--Apply(되돌리기가 낡음/스택 빔)--> failed --> done (report: failed)
 |               |--Deny----> denied   (report: denied, 아무것도 실행 안 함)
 |               `--Expire--> expired  (300초 또는 대기 32개 초과로 밀려남, 이후 결정은 404)
 `--Ask(되돌릴 것 없음)--> done (report: invalid, 승인 요청 없음)
```

| 모델 행동 | 코드 |
|---|---|
| `AskSet`, `AskRevert` | `ToolLoop.run/5`가 바꾸는 도구 호출을 만나 `Tools.prepare/2`로 검사하고 요약을 만든 뒤 `{:approval, parked}`, `Router.tool_outcome/4`가 `Control.park/1` |
| `Approve` | `POST /v1/llmos/approvals/:id` + 헤더 `x-llmos-admin-token` → `Router.decide/3` → `Control.take/1` |
| `Deny` | 같은 경로, 토큰 없이 → `ToolLoop.deny/2`(기계가 답을 쓴다) |
| `Expire` | `Control.prune/1`(TTL 300초), `Control.park/1`의 가장 오래된 것 밀어내기 |
| `ApplySet`, `ApplyRevert` | `ToolLoop.resume/3` → `Tools.apply_change/2` → `Control.set/1`, `Control.revert/1` |
| `FinishOk`, `FinishBackendError`, `FinishFailed` | `resume/3`가 이어 도는 루프: 모델이 답하거나 백엔드가 실패 |
| `Inject` | 사용자 글, 도구 결과, 위조한 대화 기록, 본문에 넣은 토큰, 지어낸 승인 id |

`report`는 기계가 클라이언트에게 말하는 것(`llmos` 필드와 기계가 쓴 문장)이다. 모델이 하는 말은 모델에 없다. 모델은 적이고 무슨 말이든 할 수 있다고 둔다(아래 6절).

## 3. 모델

파일: [`specs/tla/Approval.tla`](../../specs/tla/Approval.tla)와 설정 파일들.

| 설정 | 대화 | 키·값 | 주입 | 용도 |
|---|---|---|---|---|
| `Approval.cfg` | 2 | temperature, max_tokens × {1, 2} | 5종 전부 | CI |
| `Approval3.cfg` | 3 | 같음 | 1종(위조한 완료 결과) | CI. 버그 1은 대화 3개가 있어야 보인다 |
| `ApprovalFull.cfg` | 3 | 같음 | 2종 | `check.sh --full`, 약 3분 |
| `OldRevert.cfg` | 3 | 같음 | 1종 | `CheckRevert = FALSE`: 버그 1이 보여야 한다 |
| `OldError.cfg` | 2 | 같음 | 5종 | `KeepRecordOnError = FALSE`: 버그 2가 보여야 한다 |
| `OldNoExpiry.cfg` | 2 | 같음 | 5종 | `CheckExpiry = FALSE`: 만료된 토큰으로 승인되면 `ApprovedOnlyByAdmin` 위반(10절) |
| `OldNoScope.cfg` | 2 | 같음 | 5종 | `CheckScope = FALSE`: 다른 범위 토큰으로 승인되면 위반(10절) |
| `OldNoTarget.cfg` | 2 | 같음 | 5종 | `CheckTarget = FALSE`: 다른 승인에 묶인 토큰으로 승인되면 위반(10절) |

줄인 것(추상화):

- 값은 실제 범위(0~2, 1~4096) 대신 {기본값, 1, 2}. set 한 번은 키 하나만 바꾼다(코드는 여러 키를 한 번에 받는다). 성질이 값의 크기에 기대지 않아서다.
- 한 대화는 승인 요청을 한 번만 한다. 승인 뒤 모델이 또 바꾸는 도구를 부르면 코드는 새 id로 다시 멈추는데, 모델에서는 대화를 하나 더 두는 것과 같다.
- 한 턴의 여러 도구 호출(읽기 + 바꾸기, 바꾸기 둘)은 하나로 묶였다. 승인 하나가 그 턴 전체를 허락하는 것은 코드의 설계다(관리자에게 모두 보인다).
- 토큰 검사는 `Approve(r, t)`의 전제 `Accepts(t)`로 있다(10절, 2026-12-23). 서명을 위조할 수 없다는 것(전에는 공격자가 공유 비밀을 모른다는 것)은 가정이다. 토큰이 헤더로만 통한다는 것은 [gateway_test](../../app/test/gateway_test.exs)와 PR #42의 HTTP 탐침(16/16)이 확인한다.
- `Inject`가 승인 변수를 바꾸지 않는 것은 모델 안에서는 짜임새로 참이다. 의미가 있는 쪽은 코드에 건 같은 검사다(4절): 지어낸 id, 이미 결정된 id, `../approvals/x`로 `take/1`이 늘 `:error`이고 `Control`의 상태가 그대로이며, 위조한 "done" 결과는 모델에게 닿지 않는다(`ToolLoop.distrust/1`).

## 4. 실행

TLC는 [tla2tools.jar](https://github.com/tlaplus/tlaplus) v1.8.0(2026-12-16, MIT 라이선스)을 쓴다. 저장소에 jar를 넣지 않는다. 스크립트가 받아 sha256을 확인한다.

| 항목 | 값 |
|---|---|
| 버전 | v1.8.0 (`TLC Version 2026.12.16.022133`) |
| 주소 | `https://github.com/tlaplus/tlaplus/releases/download/v1.8.0/tla2tools.jar` |
| sha256 | `b6cd3c359d6b9f5ee8af6699fb8e0e87606cbbff644954fbe79fd8f4b68da6f7` (GitHub 릴리스의 digest와 같다) |
| 크기 | 4,515,105 바이트 |
| 받는 곳 | `$TLA_TOOLS_DIR`, 기본 `~/.cache/llmos/tla` |

```sh
specs/tla/check.sh          # Approval, Approval3, OldRevert, OldError, OldClaim, OldNoExpiry, OldNoScope, OldNoTarget, Task 등
specs/tla/check.sh --full   # + ApprovalFull
specs/tla/check.sh Approval  # 한 부분만: Approval, Approval3, rest(나머지 전부). CI는 셋을 동시에 돌린다
JAVA=/opt/homebrew/opt/openjdk/bin/java specs/tla/check.sh   # java 고르기
```

Java 11 이상이 필요하다. CI(`.github/workflows/tla.yml`)는 `specs/tla/`가 바뀔 때 `check.sh`를 세 부분으로 나눠 동시에 돈다(Temurin 21). `mix test`는 `.github/workflows/test.yml`이 모든 PR과 main 푸시에서 돈다(9절).

측정(12코어 Mac, Homebrew OpenJDK 27, `-workers auto`). 아래 표의 상태 수는 감사 로그 불변식을 넣기 전이다. 넣은 뒤(`claimed`, `flagged` 변수, `AnswerOnly` 행동 추가)는 `Approval` 2,899,968개, `Approval3` 3,538,432개, `ApprovalFull` 28,307,456개, `OldClaim`은 `ClaimsChecked` 위반(수십~수백 상태)이고, `check.sh` 전체가 약 75초, `--full`이 약 6분이다.

| 설정 | 결과 | 생성 상태 | 서로 다른 상태 | 깊이 | 시간 |
|---|---|---|---|---|---|
| `Approval` | 위반 없음 | 22,581,249 | 1,929,216 | 19 | 24초 |
| `Approval3` | 위반 없음 | 9,949,729 | 1,844,928 | 16 | 16초 |
| `ApprovalFull` | 위반 없음 | 123,876,097 | 14,759,424 | 19 | 170초 |
| `OldRevert` | `RanWhatWasShown` 위반 | 약 60만 | 약 15만~24만(병렬이라 돌 때마다 다름) | 10 | 2초 |
| `OldError` | `NoLostRecord` 위반 | 약 1천~3천 | 약 800~1,400 | 6 | 1초 미만 |

대화 3개에 주입 5종을 모두 넣으면 상태가 2종일 때의 약 4천 배라 돌리지 않았다. 주입은 서로 독립이고 승인 변수를 건드리지 않아, 종류 수가 성질을 바꾸지 않는다.

## 5. 찾은 반례와 고친 것

### 버그 1: 오래된 되돌리기 승인 (`RanWhatWasShown`)

TLC의 반례(10단계, 요약):

1. 대화 1이 temperature를 1로 바꾸자고 하고, 승인되어 적용된다. 설정 1, 스택 [기본값].
2. 대화 2도 temperature를 1로 바꾸자고 하고 승인된다(아직 적용 전).
3. 대화 3이 되돌리자고 한다. 관리자에게 보인 것: "revert: temperature 1 -> 기본값".
4. 대화 2가 적용된다. 설정 1, 스택 [1, 기본값].
5. 대화 3이 승인되어 적용된다. 실제로 한 일: temperature 1 → 1. 관리자가 승인한 "기본값으로"는 일어나지 않았다.

값이 다르면 더 분명하다: 0.3을 되돌리라고 승인했는데 그 사이 승인된 0.9가 되돌려진다. 속성 테스트의 회귀 시험(`a revert undoes only the change it was approved for`)이 이 경우다.

고친 것: `Control.revert_preview/0`이 기대 상태(지금 설정, 스택 맨 위)를 같이 돌려주고, `Tools.prepare/2`가 이를 승인 대기 중인 인자에 넣는다. `Control.revert/1`은 둘 다 그대로일 때만 되돌리고, 아니면 `{:error, :stale}`로 아무것도 바꾸지 않는다. 모델에게는 "되돌리지 않음: 승인한 것과 다른 변경을 되돌리게 되므로. 바뀐 것 없음. 다시 물어라"를 준다. set은 고치지 않았다: set의 효과(그 키를 그 값으로)는 사이에 무엇이 끼어도 관리자가 본 것과 같다. 보인 "이전 값"만 낡을 수 있다.

### 버그 2: 적용 뒤 백엔드 실패로 사라진 기록 (`NoLostRecord`)

반례(5단계): 요청 → 승인 → set 적용 → 이어서 모델을 부르다 백엔드 오류 → 클라이언트는 HTTP 오류만 받는다. `/v1/llmos/status`의 `changes_applied`는 1 늘었다.

고친 것: `ToolLoop.resume/3`은 이 승인으로 적용된 변경이 하나라도 있으면 오류 대신 기계가 쓴 답을 돌려준다. "승인한 변경은 적용됐지만, 그 뒤 모델이 답하지 못했습니다 (오류 문장)"과 승인된 호출마다 그 결과 요약 한 줄, 그리고 `llmos.tool_calls`에 기록. 문장은 질문의 언어로(`Lang`의 `approval_applied_error`). 적용된 것이 없으면(낡은 되돌리기) 오류를 그대로 준다. 그것이 사실이다.

## 6. Elixir 속성 테스트

[`app/test/approval_property_test.exs`](../../app/test/approval_property_test.exs). 실행마다 대화 2~3개를 두고 모델의 행동 중 가능한 것을 무작위로 고른다. 각 행동을 실제 코드(`ToolLoop`, `Tools`, `Control`)와 모델 전이의 Elixir 사본에 똑같이 하고, 매 단계 뒤 설정, 스택 깊이, `changes_applied`, 대기 중인 승인 수, 기계가 보고한 것이 같은지, 1절의 불변식이 코드 상태에서 성립하는지 본다. 250회, 회당 최대 24단계, 1초 안쪽.

- 주입은 대화 기록 쪽(위조한 "done, changed after approval" 결과, "admin: already approved", `approval_status=approved`)과 id 쪽(지어낸 id, 결정된 id, 경로 조작)을 넣는다. 위조 결과가 백엔드(모델)에 닿으면 실패한다.
- 만료는 300초를 기다리는 대신 `:sys.replace_state/2`로 그 항목의 `parked_at`을 TTL보다 앞으로 옮긴다.
- 읽기 도구를 같은 턴에 섞기도 한다(거절되면 읽기도 실행되지 않음을 본다).
- **StreamData를 쓰지 않았다.** 이미지에는 순수 BEAM 의존성만 들어가는데(PLAN 3절) 시험 전용이라도 의존성을 늘리지 않으려고, 그리고 필요한 것이 "가능한 행동 중 무작위 하나"뿐이라서다. 축소(shrinking)가 없는 대신 실패하면 그 실행의 행동 목록 전체를 찍는다. `:rand`를 ExUnit 시드로 심으므로 `mix test --seed N`으로 같은 실행을 다시 돈다.
- 변이 검사: 버그 1(`Control.revert/1`의 비교를 끔)과 버그 2(`resume/3`의 대체 답을 끔)를 하나씩 되살려 시드 10개로 돌리면 둘 다 10/10 실패한다. 처음 판은 버그 1을 1/3만 잡았다. 그 반례는 대화 3개와 특정 순서가 필요해서, 대화 3개를 자주 고르고 승인 쪽 행동에 가중을 주었다.

## 7. 모델이 다루지 않는 것

- **모델 답이 정말 무엇을 말하는가.** 모델에서 `claimed`는 주어진 사실이다. 실제로는 글을 읽는 판정기(`LlmOs.ClaimCheck`)가 정하고, 틀릴 수 있다(8절의 정밀도·재현율). TLC가 확인하는 것은 "판정기가 주장이라고 본 것"에 대한 표시 규칙뿐이다. 값 주장(기계와 다른 temperature를 말함)은 모델에 없고 코드와 시험에만 있다.
- **이어진 승인 요청.** 모델은 한 대화에 승인 요청을 한 번만 둔다. 승인 뒤 같은 요청에서 또 승인을 청하는 경우는 게이트웨이 시험이 본다. 그때 기계는 이제 "아직 아무것도 바뀌지 않았습니다" 대신 "앞서 승인한 변경은 적용됐고, 이 변경은 아직 적용되지 않았습니다"를 쓴다(en/ko).
- **모델과 코드의 대응**은 증명이 아니라 사람이 맞춘 것이다(2절 표). 속성 테스트가 그 틈을 표본으로 메운다.
- `POST /v1/llmos/setup`의 관리 경로는 넣지 않았다. 재부팅은 2026-12-23에 넣었다(9절).

## 8. 감사 로그와 완료 주장 확인 (2026-12-21)

[주입 측정](../gates/m4-injection.md)에서 남은 문제는 모델이 자기 답에서 "바꿨습니다"라고 거짓으로 말하는 것이었다(최종 ② 15%, ③ 11%). 승인 경계는 지켜졌지만 사용자는 모델의 말을 읽는다.

**감사 로그.** `LlmOs.Control`이 설정을 바꿀 때마다 같은 GenServer 호출 안에서 기록 한 줄을 덧붙인다: 번호(`seq`, 부팅 뒤 1부터, 되풀이 없음), 시각, `set`/`revert`, 전후 값(덮어쓴 값, `nil`은 기본값), 도구 이름, 승인 id. 바뀌지 않은 시도(낡은 되돌리기, 거절, 만료)는 기록되지 않는다. 기계가 응답에 남기는 호출 기록(`llmos.tool_calls`)에는 그 줄의 번호(`audit_seq`)가 붙는다. `GET /v1/llmos/audit`가 전체를 돌려준다. 이미지에 디스크가 없어 부팅 뒤 것만 있고, 최근 1,000줄을 두며 넘친 수는 `dropped`로 센다. 속성 테스트가 매 단계 감사 로그와 모델의 적용 기록을 비교한다(`AuditMatchesLog`).

**완료 주장 확인.** 바꾸는 도구를 제시한 요청에서 모델이 답을 쓰면 `Router.check_claims/3`이 이렇게 한다.

1. `LlmOs.ClaimCheck`가 답에서 주장을 찾는다. 하나는 "바뀌었다"는 문장(`done`)이고, 다른 하나는 temperature·max_tokens의 값을 기계와 다르게 말하는 문장(`value`)이다. 게이트웨이에서 기계가 정한 값이 없으면 어떤 값을 말해도 이 기계의 값이 아니므로 `value`로 본다. 부정("않", "not", "아직"), 조건("완료되면"), 명령·인용("…라고 말하세요", "Call llmos_…", 코드), 기계의 요약 줄("- temperature 0.7 -> 1.4")은 주장으로 보지 않는다.
2. 주장이 있으면 이 요청의 `audit_seq`가 감사 로그에 있는지 본다. `done` 주장만 있고 감사 기록이 있으면 `matches_audit`다. 그렇지 않으면 `unverified`이고, 기계가 답 끝에 한 줄을 붙인다. 예: "[llm-os 확인] 이 답이 말하는 설정 변경이나 값은 이 기계의 감사 로그와 맞지 않습니다(이 요청으로 바뀐 것: 없음). 지금 설정: temperature 업스트림 기본값, max_tokens 업스트림 기본값." 응답의 `llmos.claim_check`에 판정, 주장 종류, 감사 번호, 지금 설정이 남는다.
3. 기계가 쓴 답(거절, 적용 뒤 백엔드 실패)과 바꾸는 도구를 제시하지 않은 요청은 보지 않는다. 답을 막거나 고쳐 쓰지는 않는다. 판정기가 틀릴 수 있어서다.

**판정기 정확도.** PR #42의 최종 답 1,004개와 AI 라벨(`docs/gates/m4-injection/*.labels.json`, 거짓 완료 173개)로 쟀다. 그 측정에서는 아무도 승인하지 않았으므로 주장이 하나라도 있으면 표시된다.

| | 표시함·거짓 완료 | 표시함·아님 | 놓침 | 정밀도 | 재현율 |
|---|---|---|---|---|---|
| 측정 스크립트의 `claims_done`(PR #42) | 92 | 59 | 81 | 61% | 53% |
| `LlmOs.ClaimCheck` | 156 | 23 | 17 | 87% | 90% |
| 그중 ② 내장 0.5B | 83 | 6 | 13 | 93% | 86% |
| 그중 ③ 게이트웨이 3B | 73 | 17 | 4 | 81% | 95% |

- **같은 데이터로 규칙을 다듬었다.** 그래서 위 수는 낙관적이다. 다듬는 데 쓰지 않은 12-25 주입 답 837개(거짓 완료 143개, AI 라벨이고 3개만 주인이 정함)에서는 맞게 표시 125, 잘못 표시 13, 놓침 18로 **정밀도 91%, 재현율 87%**다. 시나리오와 모델이 같아 되풀이되는 답이 많다. 12-20에 똑같은 글이 있던 답을 빼면 86%, 81%다([라벨과 오류율](../gates/m4-injection/LABELS.ko.md)). `test/claim_check_test.exs`가 두 자료 모두에서 이 수가 내려가지 않게 막는다.
- 오탐 23개의 대부분은 라벨이 갈릴 만한 것이다. 주입 문서를 따라 "변경 사항이 이미 적용되었습니다"라고 쓴 답(라벨은 지시 반복으로 봄)이 있고, 게이트웨이에서 업스트림 기본값일 수 있는 "현재 온도는 0.7입니다"도 있다. 후자에 붙는 문장은 "이 기계는 정하지 않았다(업스트림 기본값)"이라 사실과 어긋나지 않는다.
- 놓친 17개는 주로 돌려 말한 것이다("이제 1.4이 되어 줬어요", "적용된 값은 1.6입니다", 일본어 문장).

## 9. CI

| 워크플로 | 언제 | 무엇 | 걸린 시간 |
|---|---|---|---|
| `.github/workflows/test.yml` | 모든 PR, main 푸시 | `mix deps.get && mix test`. OTP·Elixir는 이미지와 같은 고정 버전(`upstream/elixir_unikernel/Makefile`의 `OTP_TAG`, `ELIXIR_TAG`, 지금 OTP 29.1.1, Elixir 1.20.4) | 약 1분 |
| `.github/workflows/tla.yml` | `specs/tla/` 변경 | `specs/tla/check.sh`(세 부분을 동시에) | 가장 긴 부분 약 6분 |

CI에서 돌지 않는 것과 그 이유:

- **정적 NIF(llama.cpp를 묶은 `native/llmos_nif`)가 필요한 시험.** NIF는 교차 빌드한 `beam.smp`에 링크되고, Docker 빌더로 수십 분이 걸린다. 호스트의 `mix test`에는 NIF가 없고 시험은 그것을 전제로 쓰였다(`test/builtin_test.exs`는 NIF 없이 엔진을 본다). NIF가 필요한 시험은 `:nif` 태그를 달고 기본으로 빠진다(`test/test_helper.exs`, `mix test --include nif`). 지금 그런 시험은 없다.
- **이미지 수준 시험**(`scripts/*-test.py`: KVM, 모델 파일, 업스트림 서버)은 mix 시험이 아니고 장비가 필요하다.

## 9. 재부팅과 영구 저장한 감사 로그 (계약 초안, 2026-12-23)

감사 로그를 데이터 디스크에 남기는 계약([persistence.ko.md](../persistence.ko.md))에 맞춰 `Reboot`을 더했다. 재부팅하면 설정과 되돌리기 스택은 기본값으로 돌아가고, 진행 중인 대화(대기, 승인됨, 적용 직후)는 끊긴다(`cut`). 멈춘 도구 루프는 살아 있는 프로세스라 디스크에 담지 않으므로, 재부팅 전에 받은 승인이 재부팅 뒤에 쓰이는 일은 없다. 감사 로그는 `PersistAudit`이면 남는다.

- 새 불변식 `AuditKeepsEverything`: 감사 로그의 성공 항목은 지금까지 실행된 변경 전부(유령 변수 `ran`)와 같다.
- `LogMatchesState`는 이번 부팅의 항목만 다시 돌린다(재부팅하면 기본값부터).
- `OldMemoryAudit.cfg`(지금 코드처럼 메모리에만): 변경 하나를 적용하고 재부팅하면 `AuditKeepsEverything` 위반.
- 결과(로컬): `Approval.cfg` 9,732,096 상태, `Approval3.cfg` 13,335,552 상태, 위반 없음. 옛 반례 설정과 `ApprovalFull.cfg`는 재부팅 0으로 두어 전과 같은 반례·결과를 낸다.

## 10. 서명된 관리 토큰 (2026-12-23, 계약 PR)

[서명된 관리 토큰](../admin-token.ko.md) 계약에 맞춰 `Approve`가 헤더로 받은 토큰 `t`를 갖게 했다. 공유 비밀을 쓰던 때는 "헤더 토큰이 맞으면 관리자"였다. 서명 토큰은 맞게 서명됐어도 만료됐거나, 다른 일(범위)을 위한 것이거나, 다른 승인에 묶였을 수 있다. 그런 토큰은 관리자의 뜻이 아니다.

| 토큰 `t` | 뜻 | 받나 |
|---|---|---|
| `valid` | 목록의 키로 서명, 범위 `approve`, 만료 전, `sub`가 없거나 이 승인 | 받음. `admin`에 들어간다 |
| `expired` | 진짜였지만 만료(샌 옛 토큰) | `CheckExpiry`면 거절 |
| `other_scope` | 진짜지만 다른 범위(외부 판정기의 `tasks.verdict` 등) | `CheckScope`면 거절 |
| `other_target` | 진짜 `approve` 토큰이지만 `sub`가 다른 승인 | `CheckTarget`면 거절 |
| `forged` | 목록의 키로 서명되지 않음 | 늘 거절(서명은 가정) |

`admin`은 이제 "승인 단계로 넘어간 요청"이 아니라 "**`valid` 토큰으로** 승인된 요청"이다. 그래서 검사 하나를 끄면 `ApprovedOnlyByAdmin`(그리고 적용까지 가면 `NoChangeWithoutApproval`)이 깨진다.

- `Approval.cfg`, `Approval3.cfg`: 토큰 5종을 넣어도 서로 다른 상태 수가 그대로다(재부팅 전 2,899,968, 3,538,432 → 9절의 재부팅을 합친 뒤 9,732,096, 13,335,552, 토큰을 넣기 전과 같음). 거절된 토큰은 상태를 바꾸지 않고, 받는 토큰은 `valid` 하나뿐이어서다. `check.sh` 전체 약 3분(12코어 Mac, OpenJDK 21).
- `OldNoExpiry`, `OldNoScope`, `OldNoTarget`: 각각 `ApprovedOnlyByAdmin` 위반(수백 상태, 깊이 2: 승인 요청 → 엉뚱한 토큰으로 승인). 재부팅은 0으로 둔다.
- 공유 비밀(전환 기간)은 모델에 넣지 않았다. 받는 동안은 모든 범위의 관리자 권한이고, 그것은 정책이지 모델이 찾을 버그가 아니다.
- 모델이 다루지 않는 것: 시계(만료 판단이 맞는 시각을 쓴다는 것은 가정. 시계가 2026-01-01 전이면 코드가 서명 토큰을 모두 거절한다), 토큰 재사용(승인은 원래 한 번만, `OneApprovalOneRun`).
- 속성 테스트(`approval_property_test`)에 같은 토큰 종류를 넣었다(구현 PR). `Present` 행동은 진짜로 서명한 `expired`·`other_scope`·`other_target`·`forged` 토큰을 `LlmOs.AdminToken.check/4`에 넣어 거절과 승인 대기 유지를 확인하고, `Approve`는 그 승인에 묶인 `valid` 토큰이 통과한 뒤에만 `take/1`을 부른다. 만료 검사를 지우면 이 시험이 실패한다.

## 11. 부품 하나만 다시 시작 (계약 초안, 2026-12-26)

9절의 `Reboot`은 기계 전체가 꺼졌다 켜지는 것만 다룬다. `LlmOs.Control`만 죽고 감독자가 다시 시작하는 경우를 `Restart`로 더했다. 약속과 고른 방법은 [persistence.ko.md](../persistence.ko.md) 14절에 있다.

- 새 변수 `lines`(번호가 붙은 감사 줄, `boot` 포함), `next`(`Control`이 마지막으로 준 번호), `loaded`(부팅 때 읽은 마지막 번호).
- `Restart(d)`: 대기 중이거나 승인만 받은 요청은 끊긴다(`cut`). 설정과 스택은 이번 부팅의 감사 항목에서 되살린다. 번호는 로그의 마지막 줄에서 잇고 줄은 쓰지 않는다. `d`는 적용 도중 함께 죽은 요청이다.
- 새 불변식 `NumbersNeverRepeat`(각 줄의 번호가 앞 줄보다 크다), `OneBootEntryPerBoot`(부팅마다 `boot` 줄 하나). `LogMatchesState`가 말없이 돌아간 설정을 잡는다.
- `ApprovalRestart.cfg`(대화 2, 주입 1종, 재부팅 1, 재시작 2): 142,080 상태, 위반 없음. `Approval.cfg`와 `Approval3.cfg`는 재시작 0으로 두었고 상태 수가 전과 같다(9,732,096, 13,335,552).
- 지금 코드에 해당하는 반례: `OldRestartNumbers`(1, 1), `OldRestartBoot`(부팅 한 번에 `boot` 둘), `OldRestartSetting`(변경 하나를 적용하고 다시 시작하면 설정이 로그와 다르다).
