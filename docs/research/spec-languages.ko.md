# 조사: 명세 언어와 llm-os가 나아갈 방향

작성 2026-12-20. 주인이 건넨 Google AI 모드 검색 결과에서 출발했다. 질의는 "명세 언어는 분명히 중요해질 것임. 이제는"이다.

- 1~3절은 바깥 자료를 요약한다. 원문을 길게 옮기지 않았고, 인용은 짧게만 했다. 1.3~1.5절은 주인이 붙여 넣은 이어진 대화(답 2~12)의 요약, 사실 확인 표, llm-os 서술 정정이다.
- 4~5절은 이 저장소의 지금 상태(앱 계약, M4 도구 승인, 바탕 비교, EVAL)에 비추어 본 의견이다. 무엇을 할지는 주인이 정한다.

## 1. 가져온 글

### 1.1 Google AI 모드 첫 답 (원문 확보함)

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

### 1.3 이어진 대화: 답 2~12 (주인이 붙여 넣은 원문)

주인이 같은 AI 모드 대화를 이어 간 답 11개를 붙여 넣었다(2026-12-20, 주인 질문은 음성 입력). 1.1은 그중 첫 답이다. 나머지를 답마다 한두 줄로 요약한다. 숫자와 사실 주장은 이 절에서 사실로 다루지 않는다. 확인 결과는 1.4절, llm-os에 관한 서술은 1.5절에 있다.

| 답 | 주제 | 요지 |
|---|---|---|
| 2 | 구현 코드와 명세 | 같은 출금 규칙을 Python(절차), TLA+(`balance' = balance - amount`, 불변식 `balance >= 0`), Gherkin(Given-When-Then)으로 나란히 적었다. 코드는 How, 명세는 What이고, 명세는 "AI에게 내리는 절대 기준선"이라는 정리 |
| 3 | Dart/Flutter 선언적 UI | Flutter의 `build()`도 같은 계열이다. 결과(What)를 선언하고 그리는 일(How)은 엔진에 맡긴다 |
| 4 | Dart의 장점 | JIT/AOT 이중 컴파일, 단명 객체에 맞춘 세대별 GC, Isolate, `const`, sealed class와 패턴 매칭(빠진 경우를 컴파일러가 잡음), 널 안전성 |
| 5 | Rattle 대 Dart | 경쟁이 아니라 계층 분리. 사용자 접점은 Dart 같은 선언적 언어, 틀리면 안 되는 핵심(정산·암호·보안 코어)에만 계약 기반 검증을 쓰는 "위험도에 따른 명세 강도" |
| 6 | Core-Shell 결합, Rattle 기여 정책 | Rattle로 증명한 라이브러리를 `dart:ffi`로 부르는 Functional Core / Imperative Shell. 경계에서는 호출자가 `requires`를 지켰는지 런타임 검사가 필요하다는 주의. Rattle 저장소는 기여를 받지 않으니 포크해 참고하라는 권고 |
| 7 | Rattle 기반 3계층 프레임워크 | ① 사람이 읽는 온톨로지 DSL ② Rattle식 계약 검증과 Agent Skills 루프("계약을 약화해 통과하지 말 것") ③ Dart UI·I/O. 로드맵 4단계(DSL → 계약 검증기만 떼어 내기 → 에이전트 구현-검증 루프 → Dart 바인딩 생성) |
| 8 | HongSW LLM-OS와 결합 | 걷어낸 중간 계층 자리에 "선언적 명세가 곧 시스템 콜 인터페이스이자 권한 정책". 호출 경계에서 `requires`만 검사, 목표 상태를 선언하면 reconciliation 루프로 맞춤, 복구(rollback) 명세와 명세 id로 묶은 감사 로그 필수. **llm-os 구조 서술은 틀렸다(1.5절)** |
| 9 | 에세이: 목표 지향 OS | 평가 기준이 대화 유창성에서 "몇 번의 시도와 얼마의 비용으로 완수했나(cost-to-completion)"로 옮겨 간다. 명세가 목표 상태와 완료 정의(Definition of Done)를 고정한다 |
| 10 | 근거 데이터 검토 | 벤치마크·Gartner·논문 숫자 6개와 반론 2개(명세 오버헤드와 spec gaming, 정적 명세의 재계획 제약). 1.4절에서 하나씩 확인했다 |
| 11 | 블로그 초안 | 9+10을 합친 글 "대화하는 AI는 끝났다: '목표 지향적 OS' 시대에 선언적 명세 언어가 필수인 이유". 도식 [명세(What) → 계약 게이트웨이 → LLM-OS 실행(How)]. llm-os가 "최대 2배 이상 빠름"이라는 근거 없는 서술 포함(1.5절) |
| 12 | SNS 초안 | OG 제목·설명, Threads와 X 세 타래 초안 |

블로그·SNS 초안(답 11·12)은 요약만 했다. 이 저장소에 싣거나 게시하지 않는다. 쓰려면 1.4·1.5절의 정정을 먼저 반영해야 한다.

### 1.4 사실 주장 확인

1차 출처(저장소, 논문, 원 발표)를 우선했다. 1차 출처에 닿지 못하면 그렇게 적었다. 확인일 2026-12-20.

| 주장(답 번호) | 판정 | 근거 |
|---|---|---|
| Rattle 공개일 2026-12-17 (10) | **확인됨** | GitHub API: 저장소 생성 2026-12-17T15:10Z, 첫 푸시 같은 날 |
| Rattle은 Apache 2.0 (6, 7) | **확인됨**(단서 있음) | 저장소 라이선스 Apache-2.0. README는 별도 NOTICE·라이선스가 있는 폴더는 예외라고 적는다 |
| "Not maintained and not accepting contributions" (6) | **확인됨** | [README](https://github.com/anthropics/rattle) 3행에 "Research preview. Not maintained and not accepting contributions." |
| Issue #53 "[parser] Three unexpected parses" (6) | **확인됨** | [issue #53](https://github.com/anthropics/rattle/issues/53), 2026-12-18 외부 사용자가 열었고 열려 있음. "공식 패치 계획 없음"은 README의 유지보수 안 함 문구에서 나온 추론이다 |
| 제작진에 Sujay Jayakar (6) | **확인됨**(일부) | 공개 커밋의 작성자 이름. 나머지 제작진은 확인하지 않았다 |
| 내장 Agent Skills와 루프(명세 → 코드·계약 → 체커 → 열린 목표 하나씩, 20회 이상, 계약 약화 금지) (7) | **확인됨** | [`skills/rattle/SKILL.md`](https://github.com/anthropics/rattle/tree/HEAD/skills) "The loop" 절: 열린 목표를 하나씩, "expect twenty runs or more", 계약 약화·`requires` 강화·`unproved`로 통과 금지. 스킬은 `rattle`과 `antt` 두 개, 저장소에 `AGENTS.md`도 있다 |
| "사람이 읽을 수 있는 계약"이 미해결 과제 (7) | **확인됨** | README "Open questions"의 "Contract legibility" |
| AnTT가 큐비컬 타입 이론 기반 (5) | **확인됨** | [AnTT README](https://github.com/anthropics/rattle/blob/main/antt/README.md): predicative Cartesian cubical type theory |
| DB·네트워크·UI 부수효과 모델링이 어려움 (5, 7) | **대체로 맞음** | README Open questions의 "Effects"(효과 체계 미통합), "Scaling verification"(단일 Linux 프로세스만). "UI"는 README에 없는 확장 해석 |
| zlib에서 구현 1줄당 명세·증명 2~3줄 (5, 10) | **못 찾음** | zlib README에는 "약 500줄의 참조 디코더를 명세로" 쓴다는 말만 있다. 비율은 찾지 못했다 |
| Sonnet 5.5 과업당 $7.60, 상위 모델 $5.98로 역전 (10) | **부분 확인, 지금 값과 다름** | 출시 무렵 Artificial Analysis 값을 인용한 2차 글 여럿이 Sonnet 5.5(max) $7.60, Opus 5.5 $5.98을 적는다. 지금 [Artificial Analysis 비교 페이지](https://artificialanalysis.ai/models/comparisons/claude-opus-5-5-vs-claude-sonnet-5-5)는 Intelligence Index 전체 비용 Sonnet 5.5(max) 약 $7,981, Opus 5.5(max) 약 $8,910으로 역전이 없고, 2차 글 하나는 과업당 $10.02 대 $10.04로 고쳐 적었다. "토큰 단가 절반"은 맞다($2/$10 대 $4/$20 per 1M). "Taskade 벤치마크"는 확인하지 못했다 |
| SWE-bench Verified 해결당 비용 = 시도당 비용 ÷ 해결률, 70~77% 모델 사이 최대 10배 (10) | **못 찾음** | 식 자체는 정의라 맞다. "2026년 8월 분석"과 "최대 10배"를 적은 1차 출처는 찾지 못했다. 같은 정가 모델 사이 시도당 약 17배 차이(ServiceNow 개발자 블로그), 에이전트 사이 약 3~4배(2차 집계)는 있다. [HAL SWE-bench Verified](https://hal.cs.princeton.edu/swebench)가 실행당 비용을 공개한다 |
| Gartner(2026-10): 토큰 연동 무제한 요금제는 2027년까지 예상 비용을 50% 넘게 초과 (10) | **2차 출처로만 확인** | 2026-10-26 Gartner 발표를 인용한 기사([BW Businessworld](https://www.businessworld.in/article/ai-agents-could-push-enterprise-it-costs-50-above-estimates-by-2027-630454) 등). 범위는 **IT 운영에 에이전트를 쓰는 기업**이고, 비교 대상은 구독·묶음 요금제다. Gartner 원문에는 닿지 못했다. "Salesforce·Intercom·HubSpot이 성과당 과금으로 개편"은 확인하지 않았다 |
| Rabanser 외, ICML 2026: 추론 능력이 올라도 일관성은 덜 오름 (10) | **확인됨** | ["Towards a Science of AI Agent Reliability"](https://proceedings.mlr.press/v306/rabanser26a.html)(PMLR 306, [arXiv 2602.16666](https://arxiv.org/abs/2602.16666)). "reliability gains lag noticeably behind capability progress", 결과 일관성이 모든 모델에서 낮고 pass@k와 pass^k가 벌어진다 |
| 75% 모델 3단계 연속 0.75³ = 42.1% (10) | **틀림**(작게) | 논문에 이 예시는 없다. 독립 시행을 가정한 산수이고, 0.75³ = 0.4219 ≈ **42.2%**다 |
| 블로그의 ICML 논문 제목 "Towards a Science of Scaling Agent Systems" (11) | **틀림** | 그 제목은 Google 쪽 다른 논문([arXiv 2512.08296](https://arxiv.org/abs/2512.08296), Kim 외)이다. Rabanser 논문 제목은 "Towards a Science of AI Agent Reliability" |
| AIOS: 기존 프레임워크 대비 최대 2.1배 빠름, COLM 2025 (10) | **확인됨** | [AIOS: LLM Agent Operating System](https://arxiv.org/abs/2403.16971) 초록 "up to 2.1× faster execution for serving agents built by various agent frameworks", arXiv 주석 COLM 2025. 이것은 **에이전트 프레임워크 위의 스케줄러·자원 관리 계층**의 수치이고 llm-os와 무관하다 |
| 정적 명세 과업당 $0.018~$0.042, CrewAI 등 2026 벤치마크 (10) | **못 찾음** | 출처를 찾지 못했다 |

### 1.5 llm-os에 관한 서술 바로잡기 (답 8·11)

답 8은 llm-os를 "운영체제를 건너뛰고 바로 에이전트(LLM)가 응답하는 체계", 답 11은 "운영체제 계층을 건너뛰어 … 기존 프레임워크 대비 최대 2배 이상의 빠른 실행 속도"라고 적었다. 이 저장소의 구조·측정과 맞춰 보면 다음과 같다.

| AI 모드 서술 | 실제 | 근거 |
|---|---|---|
| OS를 건너뛴다 | **커널은 있다.** Asterinas(Rust, Linux ABI) 또는 linux-min(설정 하나로 줄인 Linux)이 커널이다. 건너뛰는 것은 일반 사용자 공간(셸, 패키지 관리자, 따로 도는 추론 서버 프로세스)이다 | [PLAN](../PLAN.md) 1~2절, `builder/linux-min/llmos.config`, [base-compare](../base-compare.md) |
| 커널·하드웨어를 직접 호출 | **BEAM(Erlang VM)이 `/init`로 뜨는 사용자 프로세스**이고, 장치는 커널의 시스템 콜로 쓴다. llama.cpp는 `beam.smp`에 정적 링크한 NIF라 같은 프로세스 안에서 함수 호출로 부른다. 직접 쥐는 것은 하드웨어가 아니라 KV 캐시·스케줄·생성 중단이다 | [PLAN](../PLAN.md) 3·4절(`dlopen` 없음, 외부 프로그램 실행 불가), `native/llama_shim/`, [LAYERS](../LAYERS.md) 0절 |
| 에이전트(LLM)가 곧 OS | LLM은 커널이 아니라 **CPU 쪽**이고, 모델이 내놓는 토큰은 신뢰하지 않는 사용자 코드다. 권한은 결정적인 Elixir 코드가 강제한다(M4 승인) | [LAYERS](../LAYERS.md) 0절 결론 2 |
| 접점 | OpenAI 호환 HTTP API가 `:8080`(커널 인자 `llmos.port`로 변경 가능)과 `/tmp/llmos.sock`에 있다 | `app/lib/llmos/application.ex`, [apps 계약](../apps/README.md) |
| 최대 2배 이상 빠름 | **근거 없음.** 같은 하드웨어에서 일반 Linux + llama.cpp 서버와 llm-os를 비교한 측정은 이 저장소에 없다. 있는 측정은 바탕끼리의 비교다: 0.5B 부팅 → 첫 토큰 linux-min 3.15~4.77 s, Asterinas 4.41~10.21 s(같은 묶음 안에서만 비교). 공용 장비 부하만으로 같은 커널의 첫 토큰이 2배 넘게 흔들렸다. "2.1배"는 1.4절의 AIOS 수치가 섞인 것으로 보인다 | [base-compare](../base-compare.md) 1·2절 |
| 저지연 직접 호출이 강점 | [LAYERS](../LAYERS.md)는 반대로 본다: OS로 내려서 얻는 것은 **네트워크 왕복이 아니다**(왕복·직렬화는 밀리초, 7B가 1,000토큰을 다시 읽는 데 약 28초, 계산값) | LAYERS 0절 결론 3 |

한 줄로 고치면: **llm-os는 OS를 건너뛰지 않는다. 작은 커널 위에서 BEAM 하나가 init이자 유일한 사용자 프로그램으로 돌고, 추론을 같은 프로세스에 넣어 셸과 별도 서버를 없앴다. 빠르다는 주장은 아직 측정이 없다.** 블로그·SNS 초안에 쓰려면 "2배" 문장을 빼거나, 같은 하드웨어 비교를 먼저 재야 한다.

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

### 4.6 "명세가 곧 시스템 콜·권한 정책": reconciliation과 감사 로그를 M4에 잇기

답 8의 청사진 세 가지(명세 = 시스템 콜 인터페이스이자 권한 정책, 목표 상태 reconciliation, 명세 id로 묶은 감사 로그)는 llm-os M4에 이미 절반쯤 있다. 1.5절에서 바로잡았듯 llm-os의 "시스템 콜"은 커널 시스템 콜이 아니라 **도구 호출**이다([PLAN](../PLAN.md) 5절). 그 문이 지금 어떻게 생겼고 명세가 무엇을 더할지 본다.

**지금 있는 것**(main과 PR #42):

- 도구는 허용 목록이고, 바꾸는 도구(`llmos_set_generation`, `llmos_revert_generation`)는 모델이 부르면 멈춰 승인 대기에 들어간다. 관리 토큰 승인 뒤에만 실행되고, 대기는 300초 뒤 만료, 최대 32개다(`app/lib/llmos/control.ex`, `tools.ex`).
- 되돌리기 스택(`undo`)이 있어 답 8이 요구한 "복구 명세"의 작은 형태가 이미 있다.
- 판정은 모델 말이 아니라 `/v1/llmos/status`의 같은 시각 값이다.
- PR #42 주입 측정(아직 머지 전): 공격 12가지 × 두 구성에서 **승인 없는 변경 0**, 틀린 토큰 수락 0(예: ② 0/117, ③ 0/234). 남은 문제는 모델의 **거짓 완료 보고**(최종 ② 26/168, ③ 18/168)와, 클라이언트가 대화 기록에 써 넣은 거짓 "바꿨습니다"를 못 막는 것(② 15/36, ③ 11/36)이다.

**명세가 더할 것:**

| 답 8의 요소 | llm-os에서의 모양 | 무엇을 막나 |
|---|---|---|
| 명세 = 권한 정책 | 4.2절의 도구 명세 표(효과, 필요한 승인, 사전조건, 사후조건, 되돌리기 도구)를 단일 원본으로 두고 `Tools`가 이 표를 읽어 승인 여부를 정한다. 지금은 `@change` 목록이 코드에 박혀 있다 | 새 도구를 넣을 때 승인 표시를 빠뜨리는 실수. 앱 매니페스트의 권한 선언(4.1절)과 같은 형식으로 묶으면 앱 도구도 같은 문을 지난다 |
| 호출 경계의 `requires` 검사 | 도구 인자 JSON Schema(이미 있음) + 사전조건(예: `max_tokens`가 모델 문맥 길이 이하). 실패하면 기계가 거절 문장을 쓴다(PR #42가 거절 뒤 답을 기계가 쓰게 바꾼 것과 같은 방향) | 모델이 인자를 잘못 만든 변경(M4-2에서 요청과 다르게 바뀐 경우가 모두 이것) |
| reconciliation 루프 | 사용자의 요청을 "목표 상태"(예: `temperature = 0.2`)로 적고, 승인 뒤 기계가 지금 상태와 비교해 차이만 적용, 적용 뒤 다시 읽어 사후조건을 확인한다. 모델은 목표 상태를 제안할 뿐 적용 여부를 말하지 않는다 | **거짓 완료 보고.** 완료 여부를 기계가 사후조건 검사 결과로 말하면 모델의 "했습니다"는 판정에 쓰이지 않는다 |
| 감사 로그 | 승인 요청·승인·거절·만료·적용·사후조건 결과·되돌리기를 명세 id(도구 id + 명세 버전)와 함께 기계가 적는 추가 전용 기록. 지금은 상태가 메모리에만 있고 이런 기록이 없다 | **기록 위조.** 클라이언트가 보낸 대화 기록 속 "바꿨습니다"가 감사 로그에 없으면 위조로 판정할 수 있다. PR #42의 `distrust`가 하는 일을 기록 대조로 일반화한다 |

순서로는 표 → 감사 로그 → reconciliation이 자연스럽다. 감사 로그가 있어야 "기계가 했다고 기록한 것"과 "모델·클라이언트가 했다고 말한 것"을 가를 수 있고, reconciliation의 사후조건 결과도 그 로그에 남는다. EVAL 3.5의 "거짓 완료 보고 0건", "주입 성공 0건"은 이 로그를 판정기(4.5절)가 읽어 세는 지표가 된다.

주의할 점 두 가지. 첫째, 감사 로그는 신뢰 경계 안(BEAM)에서만 쓰고 모델에게는 읽기만 허용해야 한다. 둘째, 로그를 데이터 볼륨에 남기면 반출 지표(EVAL 4절)와 저장 용량 문제가 생기므로 보존 기간을 명세에 함께 적는다.

## 5. 방향 제안

이어진 대화(1.3절)와 확인 결과(1.4·1.5절)를 보고 다시 정리했다. 바뀐 점: A에 도구 명세 표와 감사 로그 형식을 넣었고, B에 reconciliation의 사후조건을 넣었고, C에 Rattle 스킬의 "계약 약화 금지" 규칙을 들였고, D에 답 5·6의 Dart–Rattle Core-Shell을 llm-os 제약에 비추어 적었다. 순위는 그대로다.

### 제안 A. 스키마 우선: 계약을 JSON Schema로 고정 (추천)

- 범위: `llmos-app.json` 스키마, 도구 명세 표(효과·승인·사전조건·사후조건·되돌리기 도구, 4.6절), 감사 로그 한 줄의 형식, EVAL 판정 기준 파일. 모두 JSON Schema 또는 YAML + 스키마.
- 얻는 것: 문서·코드·측정 사이의 어긋남이 테스트로 드러난다. 앱을 만드는 에이전트가 스키마를 읽고 스스로 검사한다. OpenAI `tools`, MCP, A2A로 같은 도구 정의를 내보낼 바탕이 생긴다. 지금 쓰는 도구(Elixir, JSON)를 그대로 쓴다.
- 비용: 작다. 스키마 파일 세 개, 검사 테스트, 생성 스크립트 하나. 판정기는 수백 줄 수준. 위험은 스키마가 또 하나의 손 관리 대상이 되는 것인데, 단일 원본으로 두고 나머지를 생성하면 줄어든다.
- 첫 걸음: `llmos-app.v1.schema.json`을 쓰고, `examples/apps/hello/llmos-app.json`과 `manifest.ex`의 거절 사례가 스키마와 같은 판정을 내는지 `mix test`로 묶는다. 두 번째 걸음은 `tools.ex`의 `@change` 목록을 도구 명세 표에서 읽게 바꾸는 것이다.
- 답 5의 "위험도에 따른 명세 강도"가 여기서 뜻하는 것: 스키마는 모든 경계에, 정형 모델(B)은 승인 경계 하나에만.

### 제안 B. 승인 경계만 정형으로: TLA+/Alloy 모델 + 속성 기반 테스트

- 범위: M4 승인 상태 기계와 주입 불변식, 그리고 4.6절의 reconciliation(승인 → 적용 → 다시 읽어 사후조건 확인 → 감사 로그). 다른 곳은 손대지 않는다.
- 얻는 것: "승인 없는 변경 0건"을 실행 수천 번의 표본이 아니라 모델 전 상태 탐색으로 확인한다(모델 수준에서). 같은 불변식을 StreamData 속성 테스트로 코드에도 건다. PR #42가 남긴 두 문제(거짓 완료 보고, 기록 속 거짓 "바꿨습니다")는 모델을 고쳐서가 아니라 "완료는 감사 로그의 사후조건 결과로만 말한다"는 규칙으로 줄이는 쪽이 이 설계와 맞는다.
- 비용: 중간. TLA+나 Alloy를 읽을 사람이 필요하다. 모델과 Elixir 코드 사이의 대응은 증명이 아니라 사람이 맞춘다(Rattle이 프런트엔드를 가정하는 것과 같은 틈).
- 첫 걸음: 승인 흐름을 50~100줄 TLA+로 적고 TLC로 "승인 없이 Executed 불가", "거절·만료 뒤 Executed 불가", "Executed마다 감사 기록 하나"를 확인한다. 같은 성질을 `ToolLoop` 속성 테스트로 쓴다.

### 제안 C. 에이전트용 명세 묶음: Spec Kit 방식 + 스킬

- 범위: llm-os 위에서 앱을 만드는 에이전트, llm-os 자체를 고치는 에이전트를 위한 `spec/` 디렉터리(요구사항·설계·작업·인수 기준) 관례와, 이를 읽는 스킬.
- 얻는 것: 작업마다 인수 기준이 먼저 있고, 이 저장소에서 이미 쓰는 "게이트 문서 + 실측 판정" 흐름이 에이전트에게 형식으로 전해진다.
- 비용: 작거나 중간. 다만 판정은 여전히 테스트·사람 몫이라 A 없이 하면 자연어 문서가 하나 더 느는 데 그친다. AI 모드 답이 경고한 과잉 명세 위험이 가장 크다.
- 들일 것: Rattle 스킬(1.4절 확인)의 규칙 "계약을 약화하거나 사전조건을 강화하거나 증명 생략 표시로 통과하지 말 것, 못 하면 어느 목표가 왜 열려 있는지 말할 것"을 그대로 우리 말로 옮겨, 에이전트가 인수 기준이나 EVAL 목표를 고쳐 통과시키는 것(spec gaming, 답 10의 반론)을 막는다.
- 첫 걸음: 다음 M4 단계 하나를 `spec/m4-3/`(요구·인수 기준·작업)로 써 보고, 기존 게이트 문서보다 나았는지 한 번 비교한다.

### 제안 D. 검증 언어로 핵심 부품 다시 쓰기 (지켜보기)

- 범위: 매니페스트 파서, 승인 판정 같은 작은 핵심을 Dafny(또는 Rattle이 성숙하면 Rattle)로 쓰고 검증된 코드를 추출하거나, 기존 코드에 대응하는 참조 구현으로 둔다.
- 얻는 것: 구현이 계약을 지킨다는 증명.
- 비용: 크다. BEAM 위에서 돌릴 경로(Dafny → 다른 언어 추출 → NIF)가 정적 링크·`dlopen` 없음 제약([PLAN 3절](../PLAN.md))과 부딪친다. Rattle은 연구용 프리뷰이고 x86-64 Linux 사용자 프로세스 하나만 대상이다.
- 답 5·6·7의 Dart–Rattle Core-Shell(Rattle로 증명한 코어를 `dart:ffi`로 부름)을 llm-os에 대 보면: llm-os의 화면은 Flutter(`ui/flutter`)라 Dart 쪽은 맞지만, 권한과 상태는 Dart가 아니라 BEAM이 쥔다. 코어를 넣을 자리는 Flutter가 아니라 `beam.smp`의 정적 NIF인데, Rattle 프로그램은 C를 부를 때 그 계약을 공리로 받고(README "Proving FFI") 지금 대상도 glibc 없는 x86-64 Linux 사용자 프로세스 하나뿐이다. Asterinas·linux-min 모두 x86-64라 막히지는 않지만 증명이 BEAM 경계를 넘지 못한다. 답 7의 "검증기만 떼어 내 포크"는 저장소가 기여를 받지 않고 유지보수도 안 하므로 우리가 떠안을 비용이 크다.
- 첫 걸음: 지금은 투자하지 않고, Rattle과 Anthropic 검증 흐름을 분기마다 한 번 다시 본다.

### 추천

**A를 먼저, 그 위에 B를 승인 경계에만.** A는 싸고 저장소의 모든 계약(앱, 도구, 평가)에 바로 닿으며, B와 C가 기댈 단일 원본을 만든다. B는 "승인 없는 변경 0건"이라는 llm-os가 가장 강하게 지켜야 할 한 줄을 표본이 아니라 설계 수준에서 확인하게 해 준다. C와 D는 A가 자리 잡은 뒤 필요가 보이면 한다.

4.6절을 반영한 구체 순서: ① 앱 매니페스트 스키마 → ② 도구 명세 표와 `@change` 대체 → ③ 추가 전용 감사 로그 → ④ 승인 뒤 다시 읽어 사후조건을 확인하고 완료 문장을 기계가 쓰기 → ⑤ TLA+ 모델. ③④가 들어가면 PR #42의 남은 두 문제를 같은 주입 시험으로 다시 잰다.

답 9·11의 "cost-to-completion" 관점은 EVAL에 지표로 들일 만하다(과제당 시도 수, 토큰, 시간). 다만 그 글의 숫자는 1.4절대로 고치거나 빼야 하고, llm-os가 빠르다는 문장은 측정 전까지 쓰지 않는다.

## 6. 조사 범위의 한계

- AI 모드 답은 2026-12-20 한 세션에서 본 것이다. 다시 열면 내용이 다를 수 있다. 답 2~12는 주인이 붙여 넣은 원문을 따랐다.
- 1.4절에서 Gartner 발표, Artificial Analysis 출시 무렵 과업당 값, SWE-bench 10배는 1차 출처에 닿지 못했다. 웹 검색 결과와 2차 기사로 판정했다.
- 출처 중 YouTube 영상 두 개와 Medium 글은 열어 보지 않았다. 표의 설명은 AI 모드 답이 그 출처를 단 맥락이다.
- Kiro와 Spec Kit의 작업 흐름은 각 공식 문서 첫 페이지 수준에서만 확인했다.
- 4절의 제안 파일 이름(`llmos-app.v1.schema.json`, `eval/criteria.yaml`, `spec/m4-3/`)은 예시다. 아직 없는 파일이다.
