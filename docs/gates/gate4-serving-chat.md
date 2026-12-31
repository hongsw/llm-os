# 게이트 4: 서빙 + 채팅

결과: **통과** (2026-12-13). Asterinas 게스트 하나가 7B 모델로 OpenAI 호환 API와 내장 채팅 페이지를 서빙하고, 호스트에서 QEMU 포트 포워딩으로 접속해 여러 턴 대화가 된다.

## 무엇이 들어 있나

| 경로 | 내용 |
|---|---|
| `POST /v1/chat/completions` | OpenAI 호환. `stream: true`면 SSE(`chat.completion.chunk` … `data: [DONE]`), 아니면 JSON 한 번. `messages`, `max_tokens`, `temperature`, `top_p`, `seed` 지원. 마지막 청크와 응답에 `usage`와 측정값 `llmos`(프롬프트/생성 tok/s, 캐시 재사용 토큰 수)를 싣는다 |
| `GET /v1/models` | 로드된 모델 하나 |
| `GET /` | 내장 채팅 페이지(`app/priv/index.html`, 빌드 때 릴리스에 포함, 외부 리소스 없음). 스트리밍 표시, 대화 기록 유지, 중지, 새 대화 |
| `GET /healthz`, `GET /v1/llmos/status` | 생존 확인, 모델·메모리·최근 생성 수치 |

구성: Bandit + Plug(`LlmOs.Router`) → `LlmOs.Engine`(GenServer, 요청 큐, 한 번에 하나 생성) → Rust NIF. 채팅 템플릿은 ChatML(`LlmOs.ChatTemplate`)이고 사용자 입력에 든 `<|im_start|>`, `<|im_end|>`는 걸러 낸다. HTTP 연결이 끊기면 요청 프로세스가 죽고 엔진이 생성을 취소한다. 서버는 상태가 없다. 클라이언트가 매번 전체 `messages`를 보내고, 엔진이 직전 프롬프트와 공통인 앞부분의 KV 캐시를 재사용하므로 턴이 늘어도 새로 처리하는 것은 추가된 토큰뿐이다.

2026-12-28부터 키를 받지 못한 기계는 스스로 키를 만들고, `llmos.api_key_auto=0`을 적은 기계만 열려 있다([first-boot-key](../first-boot-key.ko.md)). 그 전에는 기본값에서 인증이 없었다. `llmos.api_key=...` 또는 데이터 볼륨의 `/data/llmos/api_key`(한 줄, cmdline 값 우선)를 설정하면 모든 `/v1/*`에 `Authorization: Bearer ...`가 필요하다. `llmos.api_key_auto=1`이면 키를 받지 못한 기계가 스스로 만들어 자기 화면에만 보여 준다([first-boot-key](../first-boot-key.ko.md)). 키는 저장소나 로그에 넣지 않는다. TLS는 이 이미지의 범위 밖이다. 외부에 열 때는 TLS 종료와 rate limit을 하는 Caddy/nginx 같은 reverse proxy 뒤에 두고, proxy가 API key를 보관하도록 한다.

## 측정: Qwen2.5-7B-Instruct Q4_K_M, Asterinas, 게스트 10 GB, 6 vCPU

부팅 후 준비 완료까지 uptime 68.0초(모델 로드 66.7초). 그 뒤 호스트에서:

```
$ curl -s localhost:18080/healthz
ok
$ curl -s localhost:18080/v1/chat/completions -H 'content-type: application/json' \
    -d '{"model":"qwen2.5-7b-instruct","messages":[{"role":"user","content":"Say hello in Korean in five words or fewer."}],"max_tokens":32,"temperature":0}'
{"id":"chatcmpl-…","usage":{"completion_tokens":4,"prompt_tokens":39,"total_tokens":43},"choices":[{"index":0,"message":{"role":"assistant","content":"안녕하세요."},"finish_reason":"stop"}],…}     # 1.58초
```

`scripts/chat-test.py`(SSE로 3턴: 이름과 숫자를 알려 주고, 다른 질문을 하고, 다시 물어본다. 3턴째 답에 1턴의 이름과 숫자가 있어야 통과):

| 턴 | 프롬프트 토큰 (캐시 재사용) | 첫 토큰까지 | 프롬프트 처리 | 생성 |
|---|---|---|---|---|
| 1 | 48 (24) | 0.68 s | 36.0 tok/s | 33토큰, 8.8 tok/s |
| 2 | 103 (81) | 0.61 s | 36.2 tok/s | 31토큰, 8.5 tok/s |
| 3 | 155 (134) | 0.59 s | 35.9 tok/s | 15토큰, 9.1 tok/s |

결과 `PASS: multi-turn chat over SSE, turn 1 recalled in turn 3`. 바로 이어 한 번 더 돌려도 같다(생성 9.2 tok/s, 첫 토큰 0.11~0.64초). 요청 9개 뒤 `beam.smp` RSS 7.7 GB(mmap된 모델 포함), Erlang 쪽 메모리 41 MB.

내장 페이지는 헤드리스 Chromium(Playwright)으로 호스트에서 열어 확인했다. 상태 줄에 `Qwen2.5 7B Instruct · 6 vCPU · RSS 7517 MB`가 뜨고, 한국어로 두 턴(이름과 숫자를 알려 준 뒤 되묻기)을 주고받아 두 번째 답이 첫 턴의 내용을 맞혔다. 페이지가 표시한 수치는 8.7~9.0 토큰/초, 첫 토큰 687~772 ms, 콘솔 오류 없음.

같은 테스트를 0.5B 모델(Asterinas, 3 GB, 6 vCPU)로 돌리면 생성 80~87 tok/s, 첫 토큰 0.03~0.10초다.

## 한계

- 동시 요청은 단일 모델/단일 KV cache 때문에 병렬 decode하지 않는다. 대신 FIFO(기본 8개 대기)로 공정하게 처리하고, 접수 응답에 `x-llmos-queue-position`, `x-llmos-estimated-wait-ms`, 최종 `llmos` stats에 실제 `queue_wait_ms`를 넣는다. 큐가 차면 429와 `Retry-After: 30`을 돌려준다. 따라서 1/2/4 동시 chat의 aggregate 생성량은 현재 단일 요청과 같은 약 8.5~9.3 tok/s이며, per-request throughput은 각각 약 8.5~9.3 / 4.3~4.7 / 2.1~2.3 tok/s(직렬 처리 산술값)이다. 새 7B KVM 동시 측정은 이 workspace에 모델 볼륨이 없어 보류다.
- KV 캐시는 하나다. 서로 다른 대화가 번갈아 오면 앞부분 재사용이 안 되어 매번 전체 프롬프트를 다시 처리한다(7B에서 약 36 tok/s).
- 컨텍스트는 4096 토큰 고정(`llmos.ctx`). 넘치면 생성 대신 오류를 돌려준다. 오래된 턴을 자르는 일은 클라이언트 몫이다.
- TLS와 interleaved/batched decode는 없다. bearer key는 선택 사항이며 TLS/rate limit은 reverse proxy가 담당해야 한다.

## 후속 검증 (2026-12-13, linux-builder KVM, 7B)

새 image와 10 GB/6 vCPU Asterinas에서 실제로 다시 부팅했다(`load_call_ms=129188`, RSS 7,675,916 kB). 4개의 동시에 보낸 32-token 요청은 FIFO queue position 0, 1, 2, 3을 받고 실제 queue wait는 1.970, 2.537, 3.244, 3.677초였다(도착 스케줄에 따라 HTTP request 번호 순서는 달라도 position 순서는 보장). 10개의 장문 요청에서는 기본 대기 한도 8을 넘긴 요청이 `429`, `Retry-After: 30`, `rate_limit_error`를 받았다.

`llmos.api_key=verify-secret`로 재부팅하면 token 없는 `GET /v1/models`는 401 `authentication_error`, 같은 요청에 `Authorization: Bearer verify-secret`을 주면 200과 모델 목록을 받았다. Key는 검증 명령줄에만 사용했고 저장소·이미지·문서에 실제 비밀값을 넣지 않았다.
- 모델 로드 중에 온 요청은 503(`model_loading`)을 받는다. 7B는 로드가 약 67초다. `/healthz`와 `/v1/llmos/status`는 로드 중에도 답한다.

## 재현

```sh
scripts/build.sh all
scripts/fetch-model.sh 7b && LABEL=llmos-models-7b scripts/mkmodel-volume.sh build/models-7b build/model-7b.raw
MODEL_IMG=build/model-7b.raw MEM=10G SMP=6 scripts/run.sh        # 또는 make run-7b. 포그라운드, Ctrl-A X로 종료
# 다른 터미널에서 (LLMOS model_ready 로그가 뜬 뒤)
python3 scripts/chat-test.py http://127.0.0.1:18080
open http://127.0.0.1:18080/                                      # 채팅 페이지
```

자동 실행: `KEEP=1 MODEL_IMG=build/model-7b.raw MEM=10G SMP=6 scripts/boot-test.sh g4 300 "LLMOS model_ready"` 뒤 `chat-test.py`, 끝나면 `scripts/boot-test.sh --stop g4`. 소형 모델은 `MODEL_IMG`를 빼고 `MEM=2G SMP=2`.
