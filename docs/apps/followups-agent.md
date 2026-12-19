# 사용 사례: followups-agent를 llm-os 위에서 돌리기

followups-agent는 Baryon Labs의 대화형 에이전트다(여러 의도를 한 번에 처리하고, 답과 함께 다음에 고를 후속 제안을 보여 준다). **비공개 저장소이고 llm-os에 포함되지 않는다.** llm-os 배포물(이미지, 이 저장소)에는 그 코드도 빌드 의존성도 없다. followups-agent는 [앱 계약](README.md)을 쓰는 앱 중 하나이고, 이 문서는 그런 앱이 llm-os 위에 올라가는 방법을 그 예로 적는다.

**주인 결정(2026-12-19).** followups-agent를 llm-os에 넣지 않는다. 방향을 뒤집어 followups-agent가 llm-os를 플랫폼으로 쓰는 별도 앱이 된다. llm-os는 범용 앱 확장 지점(이 PR)을 내고, 앱 쪽 패키징은 followups-agent 저장소가 맡는다.

## 붙이는 방법 비교

대화형 에이전트 앱이 llm-os에 올라갈 수 있는 길은 셋이다. 어느 앱에나 해당하는 일반적인 비교다.

| | (a) OTP 앱 | (b) Flutter 화면 | (c) Python 그대로 |
|---|---|---|---|
| 무엇 | 앱의 Elixir 구현을 llm-os BEAM 안에 `kind: otp`로 | 앱의 Flutter 클라이언트를 `screen`으로 | CPython과 의존성을 이미지에 넣어 `kind: exec`로 |
| 런타임 추가 | 없음 (같은 VM) | 없음 (같은 엔진) | CPython 정적 빌드 + 순수 Python 패키지 전부 |
| 크기 | 앱 `.beam` 수 MB | 앱 `app.so` + 에셋 수 MB(폰트 포함 시 +4 MB) | 수십~백수십 MB (LLM 프레임워크 의존성이 크다) |
| 메모리 | 앱 프로세스·데이터만큼 | 화면 프로세스 약 25 MB(홈 화면 기준), 홈 화면 대신 돈다 | 인터프리터 + 라이브러리 수십~백 MB |
| 막히는 곳 | NIF 불가, 이미지의 Elixir 1.20/OTP 29로 다시 빌드, llm-os와 겹치는 라이브러리는 llm-os 버전 | 플랫폼 플러그인 불가(임베더가 구현하지 않음: 보안 저장소 등), 텍스트 입력은 `llmos/key` 채널, 폰트 직접 | 이미지에 동적 로더·`/lib`가 없다, 네이티브 확장 모듈(`.so`) 불가, Asterinas에서 CPython 검증 필요 |
| 외부 API(OpenRouter 등) | `OPENAI_BASE_URL`로 바꾸면 llm-os의 모델·게이트웨이 | (서버 쪽이 바꾼다) | 같음 |
| 관측(Langfuse 등) | 끄거나, 게이트웨이 모드에서 네트워크로 | — | 같음 |
| 작업량 | 중간: 설정 읽는 곳, 라이브러리 버전, Plug 마운트 | 중간: 입력·저장소·엔드포인트를 llm-os 방식으로 | 큼: CPython 정적 빌드와 검증 |

**추천: (a) + (b).** 서버 쪽은 Elixir 구현을 OTP 앱으로, 화면은 Flutter 클라이언트를 앱 화면으로 얹는다. 런타임이 늘지 않고, llm-os가 이미 검증한 것(BEAM, Flutter 엔진)만 쓴다. Python 구현은 기준·평가용으로 llm-os 밖에 둔다. 표준 라이브러리만 쓰는 다른 언어 구현이 있으면 정적 실행 파일로 `kind: exec`도 가능하다(Asterinas에서 그 언어 런타임이 도는지 먼저 확인해야 한다).

## 앱 쪽에서 할 일 (이 저장소 밖)

1. 매니페스트 `llmos-app.json`(`kind: otp`, `otp.plug`로 HTTP 라우터를 `/apps/<id>/`에, 화면이 있으면 `screen`).
2. LLM 호출의 base URL과 키를 `Application.get_env(<app>, :llmos)`의 `OPENAI_BASE_URL`(또는 `LLMOS_API_SOCKET`)에서 읽는다. 모델 이름은 생략하거나 `GET /v1/models`에서 고른다.
3. 외부 서비스(관측, Redis, Postgres 등)는 없을 때 메모리로 도는 경로를 기본으로 한다. 데이터는 `LLMOS_APP_DATA` 아래에.
4. 화면은 `llmos/key` 채널로 키를 받고, Unix 소켓 `/tmp/llmos.sock`으로 `/apps/<id>/`에 붙고, 플랫폼 플러그인을 쓰지 않는다. Esc 같은 키로 `POST /v1/llmos/screen/home`.
5. `scripts/build-app.sh <앱 체크아웃>`으로 패키지를 만들어 데이터 볼륨에 넣는다. 앱 코드는 이 저장소에 들어오지 않는다.

## 라이선스

앱의 라이선스는 앱 저장소가 정한다. llm-os 배포물에 포함되지 않으므로 [THIRD_PARTY_LICENSES.md](../../THIRD_PARTY_LICENSES.md)의 목록에 없다. 비오픈소스 라이선스의 앱이 llm-os 위에서 돌 때의 경계는 [THIRD_PARTY_LICENSES.md의 "llm-os 위에서 도는 앱"](../../THIRD_PARTY_LICENSES.md#llm-os-위에서-도는-앱)에 적었다.
