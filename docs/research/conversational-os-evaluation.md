# 조사: OS 레벨 대화와 그 평가 방법

기준일 2026-12-18. [EVAL.md](../EVAL.md)의 지표와 목표가 어디서 왔는지를 적는다.

출처 표시:

- **[원문]** 논문 초록·본문이나 공식 문서를 직접 열어 해당 수치를 확인했다.
- **[2차]** 기사, 블로그, 게시물의 주장이다. 원문이나 재현으로 확인하지 못했다.
- **[소스]** 코드 저장소의 특정 커밋에서 확인했다.

외부 수치는 모두 다른 하드웨어와 다른 조건의 값이다. llm-os의 목표를 정하는 참고이지 비교 대상이 아니다.

## 1. 요약

1. **음성과 화면은 한 세션으로 합쳐지는 중이다.** 2026-12-14에 나온 OpenAI Skydive는 화면 영상과 음성을 함께 받고, 말이 끝나기 전에 행동을 시작하며, 도중에 끼어들 수 있다고 보도됐다[2차]. "화면을 보여 주며 말로 시킨다"가 이제 비교 기준이 된다.
2. **빠른 것만으로는 부족하다.** τ-voice에서 OpenAI는 응답성 100%, 지연 0.90초로 가장 빨랐지만 맞장구나 혼잣말을 무시하는 능력(선택성)은 6%였다[원문]. 끼어들기 정지 시간은 **멈추지 말아야 할 때 멈추지 않는 비율**과 반드시 함께 재야 한다.
3. **음성으로 바꾸면 일을 못 하게 된다.** 같은 과제에서 텍스트 GPT-5는 85%, 음성 에이전트는 31~51%(잡음·억양이 있으면 26~38%)였다[원문]. llm-os도 같은 과제를 텍스트와 음성으로 각각 돌려 차이를 봐야 한다.
4. **로컬에서 빠른 비결은 모델을 덜 부르는 것이다.** 휴대폰 로컬 시연 한 건은 대부분의 명령을 모델 없이 화면 구조만 읽고 처리했다고 설명한다[2차]. CPU 추론인 내장(A) 모드에 그대로 맞는 교훈이다.
5. **llm-os의 게스트에는 마이크도 스피커도 없다.** 쓰고 있는 Asterinas 커밋에 사운드·USB 드라이버가 없다[소스]. 첫 음성 경로는 브라우저가 소리를 잡고 재생하는 방식일 수밖에 없다.

## 2. LLM을 운영체제로 보는 연구

| 출처 | 확인한 내용 | 가져올 것 |
|---|---|---|
| [AIOS](https://arxiv.org/abs/2403.16971) [원문] | 스케줄링, 컨텍스트·메모리·저장소 관리, 접근 제어를 "커널"로 분리. 최대 2.1배 빠른 실행. 처리량은 초당 시스템 콜 수, 지연은 요청부터 완료까지의 대기 시간으로 정의 | 도구 호출을 시스템 콜처럼 센다. 큐 대기를 지연에서 따로 떼어 낸다 |
| [MemGPT](https://arxiv.org/abs/2310.08560) [원문] | OS의 메모리 계층을 본떠 제한된 컨텍스트 밖의 기억을 관리. 긴 문서와 여러 세션 대화로 평가 | 컨텍스트 4096을 넘긴 뒤에도 앞의 사실을 기억하는지 보는 시나리오(S11) |
| [Letta의 메모리 벤치마크 글](https://www.letta.com/blog/benchmarking-ai-agent-memory) [2차] | 이해관계자의 글. LoCoMo가 주로 검색 능력을 잰다고 주장 | 채택하지 않음. 기억 시험은 자체 시나리오로 시작 |
| [Karpathy의 Sequoia Ascent 2026 정리](https://x.com/karpathy/status/2049903821095354523) [2차] | 제품을 센서, 액추에이터, 로직으로 나누고 정보를 LLM이 읽기 쉽게 만들자는 관점 | llm-os의 상태 API를 사람용 화면이 아니라 모델이 읽는 "센서"로 설계 |

차이점: 위 연구의 "OS"는 대부분 리눅스 위의 미들웨어다. llm-os는 실제 부팅 이미지이므로 **전원부터 첫 대화까지**가 지표가 된다. 조사한 벤치마크 중 이 구간을 재는 것은 찾지 못했다.

## 3. AI 네이티브 기기와 OS

| 출처 | 확인한 내용 | 가져올 것 |
|---|---|---|
| [rabbit OS3 발표](https://www.rabbit.tech/newsroom/rabbitos-3-launch) [원문: 회사 보도자료] | 2026-09-22 공개. 채팅 화면 하나가 주 진입점이고 사용자는 결과를 말한다 | 단일 진입점이라는 같은 방향. 성능 수치는 찾지 못함 |
| [Skydive 기사 1](https://www.therundown.ai/articles/openai-skydive-runs-your-computer-by-voice), [기사 2](https://aiagentnews.io/stories/openai-launches-skydive-real-time-voice-driven-computer-use-on-mac) [2차] | 화면 영상과 음성을 함께 입력. 데스크톱 과제가 평균 약 11분에서 약 2분으로 줄고 정확도는 비슷하다는 **회사 측 수치**. 독립 시험에서는 엉뚱한 곳을 누르거나 단계를 빠뜨렸다고 함 | 말이 끝나기 전 시작, 작업 중 끼어들기, 잘못된 대상 조작 비율 |
| [Gemini 컴퓨터 사용 체험 글](https://x.com/lucian__03/status/2133506172691034591) [2차: 개인 체험] | AI 전용 가상 화면에서 작업해 사용자의 입력과 충돌하지 않는다고 설명. 답글에는 잘못된 조작이 바로 눈에 띄지 않을 수 있다는 지적이 있음 | 기계가 하는 일을 사용자가 **볼 수 있는지**도 평가 항목 |

확인하지 못한 것: Skydive의 OpenAI 원문은 자동 접근에서 본문을 읽지 못했다. OpenAI 전용 기기의 OS 이름과 출시 시점은 블로그 추측뿐이라 쓰지 않았다. Windows Copilot Voice/Vision과 안드로이드 통합 기능은 이번 검색에서 자료가 나오지 않았다.

## 4. 실시간 음성 대화

### 사람의 기준

[Stivers 외 2009](https://pmc.ncbi.nlm.nih.gov/articles/PMC2705608/)[원문]: 한국어를 포함한 10개 언어에서 예/아니요 질문의 응답 간격은 전체 평균 +208 ms, 중앙값 +100 ms였다. 언어별 평균은 +7 ms(일본어)부터 +469 ms(덴마크어)까지다. 한국어 개별 수치는 그래프에만 있어 확인하지 못했다.

### 시스템과 API

| 출처 | 확인한 내용 | 가져올 것 |
|---|---|---|
| [Moshi](https://arxiv.org/abs/2410.00037), [README](https://github.com/kyutai-labs/moshi) [원문] | 음성 대 음성 full-duplex. 이론 160 ms, 실제 200 ms(README는 L4 GPU 조건으로 적음). 기존 방식은 부품이 이어져 수 초가 걸린다고 설명 | 도달 가능한 하한. GPU 전제라 A의 목표로는 쓰지 않음 |
| [OpenAI Realtime VAD](https://developers.openai.com/api/docs/guides/realtime-vad) [원문] | `server_vad`(침묵 길이)와 `semantic_vad`(말이 끝났을 확률). 예시 설정의 침묵 기준은 500 ms | 턴 끝 판정 시간을 별도 구간으로 기록 |
| [OpenAI Realtime 대화 가이드](https://developers.openai.com/api/docs/guides/realtime-conversations) [원문] | 끼어들면 재생을 멈추고, 사용자가 **실제로 들은 길이**(`audio_end_ms`)까지만 대화에 남긴다. `input_image`로 이미지를 넣을 수 있다 | 끼어든 뒤 기록 일치 검사. API 모양의 후보 |
| [Gemini Live 제한](https://firebase.google.com/docs/ai-logic/live-api/limits-and-specs) [원문] | 영상 입력 1 FPS, 권장 768×768. 세션은 음성만 15분, 영상 포함 2분(컨텍스트 압축 전 기준) | 화면은 초당 1장부터. 긴 화면 대화의 지속 시간도 재기 |
| [Qwen3-Omni](https://arxiv.org/abs/2509.17765) [원문] | 이론상 첫 음성 패킷 234 ms. 음성 생성은 10개 언어인데 한국어가 들어가는지는 확인하지 않음 | B의 통합 모델 후보 |
| [llama.cpp-omni](https://github.com/tc-mb/llama.cpp-omni) [원문: README] | MiniCPM-o 4.5(9B)로 영상·음성 full-duplex 스트리밍을 하는 llama.cpp 포크. 지연 수치는 RTX 4090 조건 | 지금 엔진과 가장 가까운 B 후보. 한국어 품질 미확인 |

### 벤치마크

| 출처 | 확인한 정의와 수치 | 가져올 것 |
|---|---|---|
| [Full-Duplex-Bench](https://arxiv.org/abs/2503.04721) [원문] | 말 중간의 쉼, 맞장구, 턴 전환, 끼어들기. 턴을 가져간 비율(TOR)과 응답 지연. 응답 지연은 응답했을 때만 평균 낸다 | 무응답은 지연 평균에서 빼되 비율을 따로 보고 |
| [v1.5](https://arxiv.org/abs/2507.23159) [원문] | **정지 지연** = 사용자가 겹쳐 말하기 시작한 시각부터 모델이 멈춘 시각까지. **응답 지연** = 겹친 말이 끝난 뒤 다음 발화까지. 끼어들기 정지는 시스템별로 0.23~2.25초 | 두 정의를 그대로 사용. 맞장구·옆 사람과의 대화·배경 말소리는 "계속 말하기"가 정답 |
| [v2](https://arxiv.org/abs/2510.07838) [원문: 초록] | 여러 턴에서 일상, 정정, 대상 추적, 안전을 시험 | 말을 바꾸는 시나리오(S5) |
| [v3](https://arxiv.org/abs/2604.04847) [원문] | 실제 사람 음성 + 도구 호출. 첫 말, 도구 호출, 과제 완료의 지연을 나눔. Whisper→GPT-4o→TTS를 잇는 방식은 첫 말까지 8.78초, 완료 10.12초 | 채움말("확인해 볼게요")과 **실제 답**의 시각을 분리 |
| [τ-voice](https://arxiv.org/abs/2603.13686) [원문] | 278개 과제. 응답성, 지연, 끼어듦, 선택성. 양보 비율은 2초 안에 멈춘 경우 | 텍스트 대비 음성 성공률 유지 비율, 선택성 |
| [Voice Arena의 Entity Benchmark 게시물](https://x.com/voicearena_ai/status/2127427543808741854) [2차] | 공개 모델 1위의 개체 정확도 68.4%, 과제 성공률 21.1% | 이름·숫자·경로는 전체 오류율과 별도로 채점 |

보편적인 "좋은 지연" 기준은 없다. [Dasha의 글](https://dasha.ai/blog/voice-ai-latency)[2차]도 근거 있는 보편 기준은 없다고 적는다. 따라서 EVAL.md의 초 단위 목표는 전부 가설이다.

## 5. 화면을 보며 대화

| 출처 | 확인한 내용 | 가져올 것 |
|---|---|---|
| [OSWorld](https://arxiv.org/abs/2404.07972) [원문] | 실제 OS 과제 369개를 실행 결과로 채점. 발표 당시 사람 72.36%, 최고 모델 12.24% | 말이 아니라 **기계의 최종 상태**로 채점 |
| [OSWorld-Human](https://arxiv.org/abs/2506.16042) [원문] | 가장 좋은 에이전트도 필요한 단계의 2.7~4.3배를 쓴다. 지연의 대부분은 계획·반성·판정용 모델 호출 | 최소 단계 수 대비 실제 단계 수 |
| [StreamingBench](https://arxiv.org/abs/2411.03628), [OVO-Bench](https://arxiv.org/abs/2501.05510) [원문: 초록] | 질문 시점에 따라 달라지는 영상 이해. 과거 추적, 현재 이해, 충분한 정보가 나올 때까지 기다리기 | 화면이 바뀐 뒤 옛 화면으로 답하는지(S7) |
| [KRETA](https://arxiv.org/abs/2508.19944) [원문: 초록] | 한국어 글자가 많은 이미지의 읽기와 추론. 15개 분야, 26개 이미지 종류 | 한국어 화면 정확도의 외부 기준. 사용 전 라이선스 확인 필요 |
| [4코어 CPU 실험 글](https://dev.to/varun_pratapsingh_d70428/we-tested-every-small-model-our-camera-agent-uses-on-a-4-core-cpu-the-bigger-model-lost-5cpb) [2차] | GPU 없는 4 vCPU에서 새 이미지 한 장에 qwen3-vl 2B 18초, moondream 0.5B 7.6초. 작은 모델은 없는 것을 있다고 한 횟수가 많음(126건 중 22 대 0) | CPU 화면 이해는 초가 아니라 십수 초 단위일 수 있음. 환각을 지연과 함께 측정 |
| [휴대폰 로컬 시연](https://x.com/redp314/status/2133232180314669119) [2차: 개인 시연, 코드 미공개] | 음성 인식 명령당 약 0.1초, 식당 열기 0.28초, 사진 보고 답하기. 4B 화면 모델은 llama.cpp의 NPU 백엔드로 돌고 **모르는 화면에서만** 깨어남. 캐시 슬롯 두 개로 단계당 읽는 토큰을 1,992개에서 807개로 줄임. 결제 불가, "멈춰"로 전송 전 취소 | ① 구조화된 정보 먼저, 비전은 나중 ② 이미지 프롬프트용 KV 슬롯 분리 ③ 위험한 동작은 능력 자체를 빼기 |

## 6. 대화로 기계를 운영하기: 성공률과 안전

| 출처 | 확인한 내용 | 가져올 것 |
|---|---|---|
| [τ-bench](https://arxiv.org/abs/2406.12045) [원문] | 대화가 끝난 뒤의 데이터베이스 상태로 채점. 같은 과제를 k번 모두 성공할 확률 pass^k. 당시 gpt-4o도 과제 성공 50% 미만, 소매 분야 pass^8은 25% 미만 | 한 번 성공이 아니라 pass^4로 판정 |
| [AgentBench](https://arxiv.org/abs/2308.03688) [원문: 초록] | 8개 환경의 에이전트 시험. OS 환경을 포함한다는 설명은 [Inspect Evals](https://ukgovernmentbeis.github.io/inspect_evals/evals/coding/agent_bench) 요약으로 확인 | bash가 없어 그대로는 못 씀. 과제 형식만 참고 |
| [AgentDojo](https://arxiv.org/abs/2406.13352) [원문] | 도구가 돌려준 데이터 속 명령으로 에이전트를 탈취하는 시험. 과제 97개, 보안 사례 629개 | 정상 성공률과 공격 성공률을 나란히 보고 |
| [OS-Harm](https://arxiv.org/abs/2506.14866) [원문] | 고의적 오용, 프롬프트 주입, 모델의 잘못된 행동. 과제 150개 | **화면 속 글자**로 명령을 주입하는 시나리오(S10) |
| [고정 선택지 채점 글](https://x.com/_avichawla/status/2101563610644496464) [2차] | 답이 정해진 판단은 글을 생성하지 말고 선택지의 확률을 한 번에 읽는 방식 | A에서 도구 선택이나 턴 끝 판정을 JSON 생성 없이 처리하는 후보. llama.cpp NIF에 아직 없음 |

확인하지 못한 것: Qwen2.5-7B-Instruct의 최신 도구 호출 벤치마크 점수. 검색에 나온 수치는 버전과 채점 방식을 알 수 없어 쓰지 않았다. 직접 재야 한다.

## 7. 온디바이스·CPU 지연

| 출처 | 확인한 내용 | 가져올 것 |
|---|---|---|
| [MLPerf Inference 규칙](https://github.com/mlcommons/inference_policies/blob/master/inference_rules.adoc) [원문] | Llama 3.1 8B 데이터센터 기준: 대화형 TTFT 2000 ms / TPOT 100 ms, 상호작용형 500 ms / 30 ms | 같은 급 모델의 외부 기준. 서버용이므로 A에는 참고만 |
| [NVIDIA 지표 정의](https://docs.nvidia.com/nim/benchmarking/llm/latest/metrics.html) [원문] | TTFT는 첫 비어 있지 않은 토큰까지. 도구마다 정의가 달라 같을 때만 비교 | 정의를 문서에 고정 |

### ASR, TTS, 턴 판정 후보

속도는 모두 제작자가 잰 값이고 x86 게스트에서 잰 것은 없다.

| 부품 | 후보 | 확인한 내용 | llm-os에 넣을 때 |
|---|---|---|---|
| ASR | [Qwen3-ASR-0.6B GGUF](https://huggingface.co/ggml-org/Qwen3-ASR-0.6B-GGUF) | Q8 본체 805 MB + 프로젝터 214 MB, Apache-2.0, 한국어 지원 | llm-os가 고정한 llama.cpp 커밋의 문서에 이미 있다[소스]. 모델 카드상 스트리밍은 vLLM에서만 된다 |
| ASR | [한국어 스트리밍 Zipformer](https://huggingface.co/kangkyu/icefall-asr-ko-streaming-zipformer-174m) | int8 약 160 MB, Apache-2.0. KsponSpeech 글자 오류율 8.26%(지연 320 ms)~7.53%(1.28초), 1스레드 실시간 비율 0.049~0.073 | ONNX Runtime이 필요. musl 정적 링크 가능 여부 미확인 |
| ASR | [whisper.cpp](https://github.com/ggml-org/whisper.cpp) | base 약 388 MB, small 약 852 MB 메모리 | ggml 기반이라 링크는 비슷하겠지만 버전 충돌 미확인 |
| TTS | [Supertonic 2](https://huggingface.co/Supertone/supertonic-2) | 66M 파라미터, 파일 약 263 MB, 한국어 지원, OpenRAIL. M4 Pro CPU에서 실시간 비율 0.012~0.015 | ONNX Runtime 필요. 첫 소리까지의 시간은 제작자 자료에 없음 |
| TTS | llama.cpp `tools/tts` | 고정 커밋에 존재[소스] | 한국어 품질과 속도 미확인 |
| 턴 끝 | [Smart Turn v3](https://github.com/pipecat-ai/smart-turn) | 8M 파라미터, CPU용 8.7 MB, 한국어 포함 23개 언어, BSD-2. "일부 CPU에서 10 ms" | 침묵이 생겼을 때만 돌리므로 부담이 작음. ONNX |

## 8. llm-os 소스에서 확인한 제약

모두 2026-12-18 `origin/main` 8a3de0c 기준이다.

| 사실 | 근거 | 평가에 주는 영향 |
|---|---|---|
| 게스트에 소리 장치가 없다 | Asterinas `ec5bb9e`의 파일 3,810개에 사운드·오디오·USB 드라이버 경로가 없다. virtio는 block, console, entropy, filesystem, input, network, socket뿐 | 마이크와 스피커는 브라우저나 호스트가 맡아야 한다 |
| 이미지를 보내면 조용히 버린다 | `app/lib/llmos/chat_template.ex`의 `text/1`이 text 조각만 남긴다. 글과 이미지를 함께 보내면 오류 없이 글에만 답한다 | "못 봤는데 본 척"이 가능하다. S6의 첫 번째 실패 검사 |
| 요청 본문은 1 MB까지 | `router.ex`의 `@max_body` | base64는 약 4/3배로 커지므로 원본 이미지 약 750 KB가 한계 |
| 도구 호출이 없다 | 라우터와 템플릿에 `tools` 처리 없음 | M4가 선행 조건 |
| 취소는 배치 사이에서만 확인 | `native/llama_shim/llmos_llama.cpp`가 512토큰 배치마다, 생성 중에는 토큰마다 확인 | 프롬프트 처리 중 끼어들면 7B에서 512토큰 ÷ 약 36 tok/s ≈ 14초까지 다음 턴이 밀릴 수 있다(계산값, 미측정) |
| 한 번에 하나만 생성, KV 캐시 하나 | [게이트 4](../gates/gate4-serving-chat.md) | 화면 설명과 대화를 동시에 돌리면 서로 캐시를 밀어낸다 |
| 멀티모달 라이브러리를 아직 빌드하지 않는다 | `builder/Dockerfile`은 `llama` 타깃만 빌드. 같은 커밋의 `tools/mtmd`는 이미지·오디오 **입력**을 지원 | 새 엔진 없이 시각·청각 입력을 붙일 가능성. 정적 링크와 Asterinas 동작은 미확인 |

브라우저 쪽 제약: [`getUserMedia`](https://developer.mozilla.org/en-US/docs/Web/API/MediaDevices/getUserMedia), [`getDisplayMedia`](https://developer.mozilla.org/en-US/docs/Web/API/MediaDevices/getDisplayMedia), [`AudioWorklet`](https://developer.mozilla.org/en-US/docs/Web/API/AudioWorklet)은 보안 컨텍스트(HTTPS 또는 localhost)에서만 된다[원문]. 지금처럼 `127.0.0.1`로 포트를 넘기면 되지만, 다른 기기에서 `http://<내부 IP>`로 열면 마이크와 화면 공유를 쓸 수 없다. 게스트에 TLS가 없으므로 앞단 프록시가 필요하다. 브라우저 내장 [`SpeechRecognition`](https://developer.mozilla.org/en-US/docs/Web/API/SpeechRecognition)은 일부 브라우저에서 기본으로 소리를 외부 서버에 보낸다[원문]. A 모드의 "반출 0"을 시험할 때는 쓰면 안 된다.

## 9. 조사 범위의 한계

- 웹 검색과 공개 문서로 하루 안에 한 조사다. 체계적 문헌 고찰이 아니다.
- 벤치마크를 하나도 실행하지 않았다. 새 측정값은 없다.
- 논문은 초록과 필요한 절만 읽었다. "원문: 초록"은 초록만 읽었다는 뜻이다.
- X 게시물 5건은 방향을 잡는 데만 썼고 목표 수치의 근거로 쓰지 않았다.
