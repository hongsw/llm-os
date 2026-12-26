# 게이트 5: 게이트웨이 모드 (B)

결과: **통과** (2026-12-18). 같은 이미지가 모델 볼륨 없이 게이트웨이로 부팅하고, 같은 `/v1/chat/completions`(SSE)·`/v1/models`를 업스트림 OpenAI 호환 서버로 넘긴다. QEMU 시작부터 호스트의 클라이언트가 첫 토큰을 받기까지 중앙값 **2.80초**(10회). PLAN 6절 M1의 기준(부팅 후 5초 안에 `curl`로 스트리밍 응답)을 만족한다(10회 중 9회. 한 번은 QEMU 시작 기준 5.17초).

2026-12-18 주인 결정: A(내장 추론)는 유지하고 B(게이트웨이)를 추가한다.

## 설정

전부 커널 명령줄(`LlmOs.Cmdline`)이다. 기본값은 지금까지와 같은 내장 추론이다.

| 키 | 뜻 |
|---|---|
| `llmos.backend=builtin\|gateway` | 안 쓰면 `llmos.upstream`이 있을 때 `gateway`, 없으면 `builtin` |
| `llmos.upstream=http://10.0.2.2:11434/v1` | 업스트림 base URL. 경로가 없으면 `/v1`을 붙인다. QEMU user 네트워크에서 호스트는 `10.0.2.2` |
| `llmos.upstream_model=...` | 요청에 `model`이 없을 때 채울 이름. 내장 채팅 페이지는 `model`을 보내지 않으므로 페이지를 쓰려면 필요하다 |
| `llmos.upstream_api_key=...` | 업스트림 키. 명령줄은 QEMU 프로세스 목록에 보이므로 아래 파일을 권한다 |
| `llmos.upstream_api_key_file=...` | 기본 `/data/llmos/upstream_api_key`(한 줄). 명령줄 값이 우선. 기본 파일은 저장된 선택이 없거나 저장된 주소가 같을 때만 쓴다([setup-approval](../setup-approval.ko.md) 9절) |
| `llmos.upstream_timeout_ms=600000` | 업스트림이 아무것도 보내지 않을 때 기다리는 한도 |

키는 이미지에 들어가지 않고 시리얼 로그에는 `upstream_key=set|none`만 찍힌다. 키 파일만 담은 볼륨은 `scripts/mkconfig-volume.sh`로 만든다.

## 동작

- 구현은 순수 Elixir다(`LlmOs.Upstream`, `LlmOs.Gateway`). HTTP 클라이언트는 Mint(`:gen_tcp`/`:ssl` 위). 새 NIF나 외부 프로그램은 없다.
- 게이트웨이로 부팅하면 엔진을 띄우지 않고 모델도 찾지 않는다.
- 본문은 그대로 통과한다. 고치는 것은 빠진 `model` 하나뿐이다. SSE는 오는 대로 넘긴다. 클라이언트가 끊으면 업스트림 연결도 끊는다.
- `llmos.api_key`(이 머신의 키)는 그대로 적용된다. 클라이언트의 `Authorization`은 업스트림으로 보내지 않는다.
- `https`는 이미지의 CA 묶음으로 인증서와 호스트 이름을 검증한다. 사설 CA는 지원하지 않는다.
- 업스트림 오류: 4xx/5xx와 `Retry-After`는 통과. 401/403은 502로 바꾼다(클라이언트 키 문제로 오해하지 않도록). 연결 실패 502, 무응답 504. 스트림 도중 끊기면 `error` 이벤트를 보내고 `[DONE]` 없이 끝낸다.
- 내장 엔진의 FIFO 큐와 `llmos` 통계는 게이트웨이에 없다. 동시 요청은 그대로 업스트림에 간다.
- `/v1/llmos/status`의 `ready`는 설정이 유효하다는 뜻이지 업스트림이 살아 있다는 뜻이 아니다.

## 측정: 부팅 → 첫 토큰

linux-builder(Ryzen 5 7600, RTX 4090), KVM, Asterinas(v0.2.0 릴리스 커널), 게스트 1 GB·2 vCPU, 볼륨 없음. 업스트림은 같은 장비에 이미 떠 있던 vLLM(`127.0.0.1:8282`, 모델 이름 `decision`). 48토큰 스트리밍 요청 하나. 다른 서비스가 돌고 있는 공용 장비다(load average 4.7~5.9).

`scripts/gateway-test.py http://10.0.2.2:8282/v1 decision 5`를 두 번 돌린 부팅 10회(QEMU 시작부터 초):

| 항목 | 중앙값 | 최소 | 최대 |
|---|---|---|---|
| 리스닝 시작(시리얼 로그) | 1.99 | 1.90 | 2.51 |
| **첫 토큰(호스트 클라이언트)** | **2.80** | 2.68 | 5.17 |
| `[DONE]` | 3.10 | 2.98 | 5.43 |
| 게스트 uptime(리스닝 시점) | 1.55 | 1.49 | 1.78 |
| 같은 요청을 업스트림에 직접: 첫 토큰 | 0.02~0.03 | 0.02 | 0.03 |

첫 토큰 전체 값: 1차 5.17, 2.72, 2.68, 2.69, 2.69 / 2차 3.28, 2.82, 2.88, 2.85, 2.77. 두 세트 모두 첫 회차가 가장 느렸다. 1차의 5.17초는 리스닝(1.90초) 뒤에 늦어졌고 2차의 3.28초는 부팅 자체(2.51초)가 늦었다. 원인은 확인하지 않았다.

게스트 안에서 부팅 직후 바로 요청하면(`llmos.selftest=1`, 1회) uptime 1.45초에 요청, 2.19초에 첫 토큰이다.

7B 내장 추론의 부팅 → 첫 토큰은 70초였다([게이트 4](gate4-serving-chat.md)). 모델 로드가 없어진 차이이며, 모델과 실행 장치가 달라 추론 성능 비교는 아니다.

**리스닝과 첫 토큰 사이 약 0.77초는 프록시 비용이 아니다.** 부팅 후 첫 네트워크 사용에 드는 시간으로, `/healthz`도 첫 요청은 0.724초, 두 번째는 0.0007초다. 안에서 나가는 첫 요청도 같다(위의 1.45 → 2.19). 원인은 확인하지 않았다. 이것을 없애면 첫 토큰은 2초 안팎이 된다.

첫 요청 뒤 같은 부팅에서 연속으로 잰 응답 시작 시간(`curl` `time_starttransfer`):

| | ms |
|---|---|
| 게이트웨이 경유 6회 | 24, 11, 3, 11, 3, 4 |
| 업스트림 직접 3회 | 2, 2, 2 |

전체 시간은 경유 0.319~0.350초, 직접 0.318~0.327초다. 게스트의 `beam.smp` RSS는 69 MB, initramfs는 16.0 MB.

## 그 밖에 KVM에서 확인한 것

| 확인 | 결과 |
|---|---|
| 모델 없이 키 파일만 있는 볼륨 | 부팅, `upstream_key=set`, 업스트림이 올바른 `Authorization`을 받음. 시리얼 로그에 키 없음 |
| 공인 HTTPS 업스트림(`https://openrouter.ai/api/v1`, 키 없이 `/v1/models`) | 200, 950,572바이트 |
| 자체 서명 인증서(`https://self-signed.badssl.com`) | 502, `selfsigned_peer`로 거부 |
| 같은 이미지, 게이트웨이 설정 없이 0.5B 볼륨 | `backend=builtin`, `chat-test.py` 3턴 통과 |

단위 테스트는 `cd app && mix test`(21개). 실제 소켓으로 가짜 업스트림에 붙여 스트리밍 즉시 전달, 클라이언트 끊김, 업스트림 중단, 키 분리, TLS 검증, 엔진 없는 부팅을 확인한다.

## 확인하지 못한 것

- **Ollama로 채팅.** 원래 업스트림으로 쓰려던 이 장비의 Ollama(0.22.1)는 게이트웨이를 거치지 않고 직접 불러도 `llama3:latest`가 60초 동안 0바이트였다. 경유한 요청도 응답이 없었다. `/v1/models`는 경유해서 200이다. 기존 서비스라 재시작하지 않았고 원인은 모른다.
- 키가 필요한 외부 API로 하는 실제 채팅(키가 없음). HTTPS 연결과 `/v1/models`까지만 확인했다.

## 재현

```sh
scripts/build.sh all
MODEL_IMG= MEM=1G scripts/run.sh llmos.upstream=http://10.0.2.2:11434/v1 llmos.upstream_model=llama3:latest
curl -N http://127.0.0.1:18080/v1/chat/completions -H 'content-type: application/json' \
  -d '{"messages":[{"role":"user","content":"안녕?"}],"stream":true}'

MEM=1G scripts/gateway-test.py http://10.0.2.2:11434/v1 llama3:latest 5    # 부팅 5회 측정
```
