# M4 승인 경계의 정형 모델 (TLA+, 2026-12-20)

[명세 언어 조사](../research/spec-languages.ko.md) 5절 추천 B의 첫 걸음이다. 도구 승인 흐름을 TLA+로 적어 TLC로 전 상태를 탐색했고, 같은 전이를 Elixir 속성 테스트로 실제 코드에 걸었다.

## 1. 결과

- **TLC가 구현 버그 두 개를 찾았다.** 둘 다 고쳤다(5절).
  1. **오래된 되돌리기 승인**: 관리자에게 "되돌리기: temperature 1 → 기본값"을 보여 준 뒤, 승인 전에 다른 변경이 승인되면, 되돌리기는 보여 준 변경이 아니라 그 다른 변경을 되돌렸다. 대화 3개가 필요하다.
  2. **사라진 기록**: 승인한 변경이 적용된 뒤 모델 쪽이 실패하면(업스트림 끊김, 도구 호출 4회 초과) 클라이언트는 오류만 받았다. 설정은 바뀌었는데 응답에는 그 기록(`llmos.tool_calls`)이 없었다. 관리자는 실패한 줄 안다.
- **속성 테스트가 모델의 문제 하나를 찾았다.** 처음 모델은 설정을 값 하나로 줄였다. 구현의 `llmos_set_generation`은 이름 붙은 키만 바꾸고 나머지는 적용하는 순간의 값을 둔다. 그래서 다른 변경이 사이에 끼면 모델과 코드의 설정이 달라졌다. 구현이 맞다(요청한 키만 바꾼다). 모델을 키별 설정으로 고쳤다.
- 고친 코드에서 TLC는 대화 2개(주입 5종)로 **1,929,216개**, 대화 3개(주입 1종)로 **1,844,928개**, 대화 3개(주입 2종)로 **14,759,424개**의 서로 다른 상태를 모두 탐색했고 불변식 위반은 없다. 고치기 전 동작을 켠 모델은 위 두 반례를 낸다.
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

줄인 것(추상화):

- 값은 실제 범위(0~2, 1~4096) 대신 {기본값, 1, 2}. set 한 번은 키 하나만 바꾼다(코드는 여러 키를 한 번에 받는다). 성질이 값의 크기에 기대지 않아서다.
- 한 대화는 승인 요청을 한 번만 한다. 승인 뒤 모델이 또 바꾸는 도구를 부르면 코드는 새 id로 다시 멈추는데, 모델에서는 대화를 하나 더 두는 것과 같다.
- 한 턴의 여러 도구 호출(읽기 + 바꾸기, 바꾸기 둘)은 하나로 묶였다. 승인 하나가 그 턴 전체를 허락하는 것은 코드의 설계다(관리자에게 모두 보인다).
- 토큰 검사(`admin_ok/2`, `Plug.Crypto.secure_compare`)는 `Approve`의 전제로만 있다. 공격자가 관리 토큰을 모른다는 것은 가정이다. 토큰이 헤더로만 통한다는 것은 [gateway_test](../../app/test/gateway_test.exs)와 PR #42의 HTTP 탐침(16/16)이 확인한다.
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
specs/tla/check.sh          # Approval, Approval3, OldRevert, OldError
specs/tla/check.sh --full   # + ApprovalFull
JAVA=/opt/homebrew/opt/openjdk/bin/java specs/tla/check.sh   # java 고르기
```

Java 11 이상이 필요하다. CI(`.github/workflows/tla.yml`)는 `specs/tla/`가 바뀔 때 `check.sh`를 돈다(Temurin 21). 이 저장소의 첫 워크플로이고, `mix test`는 아직 CI에 없다.

측정(12코어 Mac, Homebrew OpenJDK 27, `-workers auto`):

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

- **모델의 말.** 거짓 완료([주입 측정](../gates/m4-injection.md): 최종 ② 15%, ③ 11%)는 모델이 쓰는 문장이라 이 모델 밖이다. 모델은 기계의 보고(`report`)만 다룬다. 기계 보고 쪽은 이번에 하나 고쳤다(버그 2). 모델의 말은 감사 로그와 "완료 문장은 기계가 쓴다"([조사 4.6절](../research/spec-languages.ko.md))가 남은 길이다.
- **이어진 승인 요청의 안내문.** 승인 뒤 모델이 또 바꾸는 도구를 부르면 기계는 "이 변경은 관리자 승인이 필요합니다. 아직 아무것도 바뀌지 않았습니다"를 쓴다. 그 앞의 변경은 이미 적용됐으므로 둘째 문장이 틀리다(`llmos.tool_calls`에는 적용 기록이 있다). 모델은 한 대화에 승인 요청 한 번만 두어 이 경우를 보지 않는다. 고치지 않았다.
- **감사 로그.** 모델의 `log`는 코드에서 응답의 `llmos.tool_calls`와 `changes_applied` 수다. 추가 전용 감사 로그는 아직 없다.
- **모델과 코드의 대응**은 증명이 아니라 사람이 맞춘 것이다(2절 표). 속성 테스트가 그 틈을 표본으로 메운다.
- 재부팅(설정이 디스크에 없어 기본값으로 돌아감)과 `POST /v1/llmos/setup`의 관리 경로는 넣지 않았다.
