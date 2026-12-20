# 조사: 명세 언어와 llm-os가 나아갈 방향

작성 2026-12-20. 주인이 건넨 Google AI 모드 검색 결과에서 출발했다. 질의는 "명세 언어는 분명히 중요해질 것임. 이제는"이다.

- 1~3절은 바깥 자료를 요약한다. 원문을 길게 옮기지 않았고, 인용은 짧게만 했다.
- 4~5절은 이 저장소의 지금 상태(앱 계약, M4 도구 승인, 바탕 비교, EVAL)에 비추어 본 의견이다. 무엇을 할지는 주인이 정한다.

## 1. 가져온 글

### 1.1 Google AI 모드 답 (원문 확보함)

Orca 내장 브라우저로 [검색 결과 페이지](https://www.google.com/search?q=%EB%AA%85%EC%84%B8+%EC%96%B8%EC%96%B4%EB%8A%94+%EB%B6%84%EB%AA%85%ED%9E%88+%EC%A4%91%EC%9A%94%ED%95%B4%EC%A7%88+%EA%B2%83%EC%9E%84.+%EC%9D%B4%EC%A0%9C%EB%8A%94&udm=50)를 열어 본문을 읽었다(2026-12-20). `curl`로는 JS 리다이렉트 페이지만 와서 쓰지 못했다. AI 모드 답은 세션과 개인화에 따라 달라질 수 있으므로, 아래는 이날 이 세션에서 본 답의 요약이다.

답의 요지는 이렇다. 코드 작성 비용이 0에 가까워질수록 병목은 "어떻게 짜느냐"에서 "무엇을 만들고 어디까지가 정답인가"를 정하는 명세로 옮겨 간다. 이유로 세 가지를 들었다.

1. **구현과 의도의 분리.** LLM이 구현을 채우면, 사람의 의도와 제약을 모호함 없이 전하는 인터페이스가 필요하다. 자연어 프롬프트만으로는 비결정적 추측이 끼기 쉽다.
2. **검증의 기준점(oracle).** 생성이 빨라질수록 "이 코드가 의도대로 도는가"를 판정할 기준이 필수다. Dafny, TLA+, Rocq 같은 정형 명세 도구를 LLM과 묶어 생성 코드를 자동 검증하려는 시도가 늘고 있다.
3. **에이전트 사이의 공통 언어.** 여러 에이전트가 협업할 때 사람과 에이전트가 함께 읽고 실행하는 중간 표현이자 단일 진실 공급원 역할을 명세가 맡는다.

한계로는 "과도한 명세의 함정"을 들었다. 명세를 너무 세세하게 쓰면 "자연어로 위장한 또 다른 프로그래밍 코드"가 되어 유지보수 비용만 는다. 그래서 입출력 스키마, 핵심 제약, 인수 기준만 구조화해 적는 명세 주도 개발(Spec-Driven Development, SDD)이 현실적인 절충으로 자리 잡고 있다고 정리했다.

답이 단 출처:

| 출처 | 내용 |
|---|---|
| [CSLEE 블로그: SDD, less is more](https://blog.cslee.co.kr/spec-driven-development-ai-coding-less-is-more/) | 명세 주도 개발과 과잉 명세 경계 |
| [위키독스 블로그 @jaehong/9475](https://wikidocs.net/blog/@jaehong/9475/) | 의도와 구현의 분리 |
| [Anthropic: LLMs are making formal software verification feasible at a much larger scale](https://www.anthropic.com/research/formal-verification) (2026-10-22) | LLM으로 대규모 정형 증명을 만들어 어셈블리 수준까지 보안 속성을 증명한 사례 |
| [GitHub: mronus/spec](https://github.com/mronus/spec) | 에이전트가 읽는 명세 형식 |
| [specscore.md: 명세 주도 개발](https://specscore.md/ko/spec-driven-development/) | SDD 설명 |
| [한빛+: AI 코딩에 테스트와 명세가 필요한 이유](https://www.hanbit.co.kr/channel-h/view/7422) (2026-08-13) | 테스트·명세가 AI 코딩의 안전장치 |
| [Medium: Formal Methods in the Agentic AI Era](https://medium.com/@adnanmasood/formal-methods-in-the-agentic-ai-era-a-strategic-agenda-for-high-assurance-software-8f91bb6f6c25) | 에이전트 시대 정형 기법 의제 |
| [DEV: Software Engineering in 2026](https://dev.to/krlz/beyond-ai-coding-a-developers-guide-to-software-engineering-in-2026-bpp) | 에이전트 도구·맥락 관리 개관 |
| YouTube(Devoxx 등) [1](https://www.youtube.com/watch?v=cTJorhnxrFI), [2](https://www.youtube.com/watch?v=M2wb2ug2gYg) | 발표 영상. 내용은 확인하지 않았다 |

### 1.2 질의 문장의 원래 자리: GeekNews의 Rattle 글

질의 문장은 [GeekNews의 Rattle 소개 글](https://news.hada.io/topic?id=39251)(2026-12-18 무렵) 댓글에 그대로 있다. 원 글은 Anthropic이 공개한 [Rattle](https://github.com/anthropics/rattle)을 소개한다.

- Rust 비슷한 의존 타입 언어. `requires`(사전조건)와 `ensures`(사후조건)로 함수 계약을 쓰고, 증명 보조기 AnTT로 증명한다.
- 중간 표현(MIR)에서 x86-64 Linux 실행 파일까지 의미 보존을 증명한다. 소스 → MIR 프런트엔드는 정확하다고 가정한다.
- 예제: 인터프리터를 명세로 삼은 작은 컴파일러, 500줄 명세를 만족하는 zlib 구현 세 개, 레이 트레이서. Lean으로 쓴 x86 모델 위에서 Linux를 부팅한다.
- 연구용 프리뷰이고 보안 감사를 거치지 않았다. [위협 모델 문서](https://github.com/anthropics/rattle/blob/main/rattle/docs/THREAT_MODEL.md)에 검증이 기대는 가정(커널·프로세서 무결함 등)과 한계(스택 고갈, 실행 시간, C 호출 계약은 공리)가 있다.
- 에이전트용 [스킬 두 개](https://github.com/anthropics/rattle/tree/HEAD/skills)를 Agent Skills 형식으로 함께 낸다.

댓글 논쟁의 축은 "모델이 충분히 똑똑해지면 정형 검증이 필요 없지 않나"였다. 원 문장을 쓴 쪽은 이렇게 답한다(요약): 정확성을 보장할 만큼 똑똑한 모델은 틀린 코드를 맞다고 믿게 할 만큼도 똑똑하다. 정형 검증의 목적은 그 판단을 LLM에 맡기지 않는 데 있고, 정확성이 무엇인지 적을 수 있는 사람은 의도를 가진 본인뿐이다. 그래서 명세 언어가 중요해진다.

이 논지는 llm-os가 M4에서 이미 따르는 원칙("성공은 모델의 말이 아니라 기계의 최종 상태로 판정", [EVAL 3.5](../EVAL.md#35-대화로-os-운영m4))과 같다.

## 2. 명세 언어의 종류와 쓰임

엄밀성 순으로 늘어놓았다. 위로 갈수록 쓰기 쉽고 보장이 약하며, 아래로 갈수록 보장이 강하고 비용이 크다.

| 층 | 대표 | 무엇을 적나 | 기계가 하는 일 | 주 쓰임 |
|---|---|---|---|---|
| 구조화된 자연어 | [GitHub Spec Kit](https://github.com/github/spec-kit), [Kiro specs](https://kiro.dev/docs/specs/) | 요구사항, 설계, 작업 목록, 인수 기준 | 에이전트가 읽고 계획·구현·점검. 판정은 사람이나 테스트 | 에이전트 코딩의 SDD |
| 데이터·인터페이스 스키마 | [JSON Schema](https://json-schema.org/specification), [OpenAPI](https://spec.openapis.org/oas/latest.html), [CUE](https://cuelang.org/), Protobuf | 메시지·설정·API의 모양과 값 범위 | 유효성 검사, 코드·문서 생성, LLM 구조화 출력 제약 | 앱 매니페스트, 도구 인자, HTTP API |
| 에이전트 프로토콜 명세 | [MCP](https://modelcontextprotocol.io/specification), [A2A](https://github.com/a2aproject/A2A) | 도구·스킬 목록, 작업 상태 기계, 메시지 형식 | 스키마 검사, 상호 운용 시험 | 에이전트 간·에이전트-도구 간 계약 |
| 실행 가능한 속성 | 속성 기반 테스트(PropEr, StreamData, Hypothesis), 계약(사전·사후조건) | "어떤 입력에도 성립해야 하는 것" | 무작위 입력 수천 개로 반례 탐색 | 불변식 점검. 증명은 아님 |
| 모델 검사 | [TLA+](https://lamport.azurewebsites.net/tla/tla.html), [Alloy](https://alloytools.org/) | 상태 기계와 불변식(안전성), 언젠가 일어나야 할 일(활성) | 유한 상태 공간을 전부 돌며 반례 찾기 | 분산·동시성 설계, 프로토콜. AWS가 [오래 써 왔다](https://www.amazon.science/publications/how-amazon-web-services-uses-formal-methods) |
| 검증 언어 | [Dafny](https://dafny.org/), Rattle | 함수 계약과 루프 불변식 | SMT 또는 증명 보조기로 구현이 계약을 지키는지 증명 | 핵심 알고리즘, 파서, 보안 경계 |
| 증명 보조기 | [Lean](https://lean-lang.org/), [Rocq(옛 Coq)](https://rocq-prover.org/), Isabelle | 수학적 정의와 정리 | 증명 항 검사 | 컴파일러·커널 검증, 수학 |

AI 모드 답과 1.2의 논쟁을 합치면 지금 흐름은 두 갈래다.

- **실무 주류는 위 세 층**(구조화된 자연어 + 스키마 + 프로토콜 명세)이다. 싸고, 에이전트가 바로 읽는다. 다만 판정은 테스트나 사람에게 남는다.
- **아래 세 층은 LLM 덕에 비용이 내려가는 중**이다. Anthropic 글과 Rattle의 주장은 증명 작성의 대부분을 모델이 맡을 수 있다는 것이다. 그래도 명세 자체(무엇이 옳은가)는 사람이 쓰고 사람이 읽어야 한다.

## 3. 바깥 흐름에서 llm-os가 가져갈 것

- **명세는 판정자다.** 모델의 말을 믿지 않고 기계가 판정한다는 llm-os의 M4 원칙을 문서 밖, 기계가 읽는 형태로 옮기는 것이 다음 걸음이다.
- **과잉 명세는 비용이다.** 모든 것을 증명하려 하지 말고, 바뀌면 사고가 나는 경계(승인, 앱 격리, 반출)만 엄밀하게 적는다.
- **에이전트용 명세는 에이전트가 읽을 곳에 둔다.** Rattle이 스킬을 함께 내듯, llm-os의 명세도 그 위에서 도는 모델과 앱을 만드는 에이전트가 직접 읽을 수 있어야 한다.

## 4. llm-os에 주는 의미

llm-os는 셸 대신 `/v1/chat/completions`, 시스템 콜 대신 도구 호출을 둔다([PLAN 5절](../PLAN.md)). LLM이 스스로 운영하는 기계에서는 "무엇이 허용되고 무엇이 성공인가"를 적은 명세가 곧 OS의 권한 체계이자 시험지다. 지금 저장소에서 명세가 할 수 있는 자리를 하나씩 본다.

### 4.1 앱 계약 `llmos-app.json`

- 지금: 계약은 [docs/apps/README.md](../apps/README.md)의 표(사람용)와 `app/lib/llmos/apps/manifest.ex`의 손으로 쓴 검사(기계용) 두 곳에 있다. 둘이 어긋나도 알려 주는 것이 없다.
- 명세로 옮기면: `llmos-app.v1.schema.json`(JSON Schema)을 단일 원본으로 두고, 문서 표와 Elixir 검사가 이 스키마를 따른다는 것을 테스트로 묶는다. 앱을 만드는 쪽(사람이든 에이전트든)은 빌드 단계에서 같은 스키마로 검사한다.
- 다음 단계로 넣을 만한 것: 앱이 쓰는 권한(도구, 네트워크, 화면, 데이터 디렉터리)을 매니페스트에 선언하게 하고, 기계가 선언 밖의 호출을 거절한다. 선언 자체가 명세가 된다.

### 4.2 도구 승인과 M4 주입 방어

- 지금: 도구 인자는 OpenAI 호환 `tools`의 JSON Schema로 이미 기계가 읽는다(`app/lib/llmos/tools.ex`). 승인 규칙(상태를 바꾸는 도구는 관리 토큰 승인 뒤에만 실행)은 코드와 [m4-tool-change](../gates/m4-tool-change.md)에 있고, 아직 머지되지 않은 PR #42가 주입 방어 규칙(거절 뒤 답은 기계가 씀, 기록 속 변경 결과는 믿지 않음)을 더한다. 규칙이 코드와 문서 여러 곳에 흩어져 있다.
- 명세로 옮기면: 도구마다 `effect: read | change`, 필요한 승인, 되돌리기 도구, 사후조건("요청한 설정만 바뀌고 나머지는 그대로")을 선언하는 표를 하나 둔다. 승인 상태 기계(요청 → 대기 → 승인/거절/만료 → 실행 → 보고)는 작아서 TLA+나 Alloy로 "승인 없이 실행 상태에 도달할 수 없다"를 전 상태 탐색으로 확인할 수 있다.
- 주입 방어에서 명세의 역할: "어떤 글(사용자 글, 도구 결과, 파일, 화면)도 승인 상태를 바꿀 수 없다"는 불변식을 적고, 이것을 속성 기반 테스트(무작위 주입 문자열 × 도구 결과 위치)로 매 PR 돌린다. 모델이 따르든 말든 결과가 같다는 지금의 설계를 명세가 고정한다.

### 4.3 UAPG 프로토콜

- [Union Agent Protocol Gateway(UAPG)](https://github.com/baryonlabs/union-agent-protocol)는 MCP, A2A, AG-UI 등을 하나로 잇는 공개 Elixir 라이브러리이고, 자체 명세 초안(`spec/mobile/`)과 업스트림 명세 차이 보고(`docs/upstream-proposals/`)를 둔다. 이 저장소는 아직 UAPG를 쓰지 않는다.
- llm-os가 바깥 에이전트·앱과 말을 섞게 되면, llm-os의 도구 목록을 MCP 도구와 A2A 스킬로 내보이는 것이 자연스럽다. 이때 4.2의 도구 명세 표 하나에서 OpenAI `tools`, MCP 도구 정의, A2A 스킬 카드를 생성하면 세 곳이 어긋날 일이 없다.
- UAPG의 작업 상태 기계(A2A 작업 상태, MCP 결과, AG-UI 중단)는 4.2의 승인 상태 기계와 겹친다. 사람 승인 대기를 UAPG 쪽 "중단(interrupt)"에 대응시키는 표를 명세로 먼저 맞추면, 나중에 게이트웨이 모드에서 바깥 에이전트가 llm-os를 부를 때 승인 경계가 새지 않는다.

### 4.4 세 가지 바탕 비교의 수용 기준

- 지금: [base-compare](../base-compare.md)는 linux-min, Asterinas, Nerves(그리고 Tyn)를 같은 묶음 안 순위와 각 문서의 판정으로 비교한다. 기준은 문장으로 적혀 있고, 주인 조건(예: "N100 실물 확인이 #37 머지 전 조건")도 본문에 섞여 있다.
- 명세로 옮기면: 바탕마다 통과해야 할 수용 기준을 기계가 읽는 표로 둔다. 예: `boot_to_first_token_s <= x`(같은 묶음 기준선 대비), `flutter_patches == 0`, `virtualbox_boot == true`, `n100_usb_boot == true`. 측정 스크립트가 결과를 같은 키로 내면, "이 바탕이 기본이 될 조건을 만족하는가"를 사람이 표를 읽어 판단하지 않고 기계가 판정한다. 결정은 여전히 주인 몫이고, 명세는 결정에 쓸 사실을 고정한다.

### 4.5 `docs/EVAL.md` 평가 기준

- 지금: [EVAL](../EVAL.md)은 지표, 목표(가설), CI 판정안(11절)을 사람이 읽는 표로 정했다. "승인 없는 변경 1건이라도 나오면 실패", "p95 15% 넘게 나빠지면 다시 측정" 같은 규칙이 이미 기계가 판정할 수 있는 모양이다.
- 명세로 옮기면: `eval/criteria.yaml`(또는 CUE) 한 파일에 지표 id, 정의, 단위, 목표, 판정 규칙(실패/경고/재측정), 시험 수와 함께 적는 0건의 신뢰 상한을 둔다. 게이트 스크립트(`scripts/injection-test.py` 등)가 같은 id로 결과 JSON을 내고, 작은 판정기가 둘을 맞춰 통과/실패를 낸다. 문서의 표는 이 파일에서 생성한다.
- 효과: EVAL의 숫자가 바뀌면 판정도 바로 바뀐다. 모델이나 에이전트가 "통과했다"고 말해도 판정기 출력이 아니면 통과가 아니다.

## 5. 방향 제안

### 제안 A. 스키마 우선: 계약을 JSON Schema로 고정 (추천)

- 범위: `llmos-app.json` 스키마, 도구 명세 표(효과·승인·사후조건), EVAL 판정 기준 파일. 모두 JSON Schema 또는 YAML + 스키마.
- 얻는 것: 문서·코드·측정 사이의 어긋남이 테스트로 드러난다. 앱을 만드는 에이전트가 스키마를 읽고 스스로 검사한다. OpenAI `tools`, MCP, A2A로 같은 도구 정의를 내보낼 바탕이 생긴다. 지금 쓰는 도구(Elixir, JSON)를 그대로 쓴다.
- 비용: 작다. 스키마 파일 세 개, 검사 테스트, 생성 스크립트 하나. 판정기는 수백 줄 수준. 위험은 스키마가 또 하나의 손 관리 대상이 되는 것인데, 단일 원본으로 두고 나머지를 생성하면 줄어든다.
- 첫 걸음: `llmos-app.v1.schema.json`을 쓰고, `examples/apps/hello/llmos-app.json`과 `manifest.ex`의 거절 사례가 스키마와 같은 판정을 내는지 `mix test`로 묶는다.

### 제안 B. 승인 경계만 정형으로: TLA+/Alloy 모델 + 속성 기반 테스트

- 범위: M4 승인 상태 기계와 주입 불변식. 다른 곳은 손대지 않는다.
- 얻는 것: "승인 없는 변경 0건"을 실행 수천 번의 표본이 아니라 모델 전 상태 탐색으로 확인한다(모델 수준에서). 같은 불변식을 StreamData 속성 테스트로 코드에도 건다. PR #42가 남긴 "기록 속 거짓 '바꿨습니다'" 같은 사례를 상태 기계 차원에서 다시 따져 볼 수 있다.
- 비용: 중간. TLA+나 Alloy를 읽을 사람이 필요하다. 모델과 Elixir 코드 사이의 대응은 증명이 아니라 사람이 맞춘다(Rattle이 프런트엔드를 가정하는 것과 같은 틈).
- 첫 걸음: 승인 흐름을 50~100줄 TLA+로 적고 TLC로 "승인 없이 Executed 불가", "거절 뒤 Executed 불가"를 확인한다. 같은 두 성질을 `ToolLoop` 속성 테스트로 쓴다.

### 제안 C. 에이전트용 명세 묶음: Spec Kit 방식 + 스킬

- 범위: llm-os 위에서 앱을 만드는 에이전트, llm-os 자체를 고치는 에이전트를 위한 `spec/` 디렉터리(요구사항·설계·작업·인수 기준) 관례와, 이를 읽는 스킬.
- 얻는 것: 작업마다 인수 기준이 먼저 있고, 이 저장소에서 이미 쓰는 "게이트 문서 + 실측 판정" 흐름이 에이전트에게 형식으로 전해진다.
- 비용: 작거나 중간. 다만 판정은 여전히 테스트·사람 몫이라 A 없이 하면 자연어 문서가 하나 더 느는 데 그친다. AI 모드 답이 경고한 과잉 명세 위험이 가장 크다.
- 첫 걸음: 다음 M4 단계 하나를 `spec/m4-3/`(요구·인수 기준·작업)로 써 보고, 기존 게이트 문서보다 나았는지 한 번 비교한다.

### 제안 D. 검증 언어로 핵심 부품 다시 쓰기 (지켜보기)

- 범위: 매니페스트 파서, 승인 판정 같은 작은 핵심을 Dafny(또는 Rattle이 성숙하면 Rattle)로 쓰고 검증된 코드를 추출하거나, 기존 코드에 대응하는 참조 구현으로 둔다.
- 얻는 것: 구현이 계약을 지킨다는 증명.
- 비용: 크다. BEAM 위에서 돌릴 경로(Dafny → 다른 언어 추출 → NIF)가 정적 링크·`dlopen` 없음 제약([PLAN 3절](../PLAN.md))과 부딪친다. Rattle은 연구용 프리뷰이고 x86-64 Linux 사용자 프로세스 하나만 대상이다.
- 첫 걸음: 지금은 투자하지 않고, Rattle과 Anthropic 검증 흐름을 분기마다 한 번 다시 본다.

### 추천

**A를 먼저, 그 위에 B를 승인 경계에만.** A는 싸고 저장소의 모든 계약(앱, 도구, 평가)에 바로 닿으며, B와 C가 기댈 단일 원본을 만든다. B는 "승인 없는 변경 0건"이라는 llm-os가 가장 강하게 지켜야 할 한 줄을 표본이 아니라 설계 수준에서 확인하게 해 준다. C와 D는 A가 자리 잡은 뒤 필요가 보이면 한다.

## 6. 조사 범위의 한계

- AI 모드 답은 2026-12-20 한 세션에서 본 것이다. 다시 열면 내용이 다를 수 있다.
- 출처 중 YouTube 영상 두 개와 Medium 글은 열어 보지 않았다. 표의 설명은 AI 모드 답이 그 출처를 단 맥락이다.
- Kiro와 Spec Kit의 작업 흐름은 각 공식 문서 첫 페이지 수준에서만 확인했다.
- 4절의 제안 파일 이름(`llmos-app.v1.schema.json`, `eval/criteria.yaml`, `spec/m4-3/`)은 예시다. 아직 없는 파일이다.
