# Raspberry Pi: remote API probe only

`llm-os` 자체를 Raspberry Pi Zero 계열 ARMv6 장비에 올려 로컬 추론하는 경로는 지원하지 않는다. 현재 이미지는 x86-64 guest와 AVX2 계열 빌드를 전제로 하고, Asterinas guest는 ARMv6/32-bit에서 부팅 대상이 아니다. 작은 Pi는 원격 `llm-os` 또는 다른 OpenAI-compatible 서버의 **client / 상태 확인 노드**로만 쓸 수 있다.

## 의존성 없는 probe

[`scripts/pi-openai-probe.py`](../scripts/pi-openai-probe.py)는 Python 표준 라이브러리만 쓴다. 모델, Docker, QEMU, 패키지 설치, daemon 생성이 필요 없고 `/v1/models`를 확인한다. `--chat`을 붙이면 한 번의 non-streaming `/v1/chat/completions`도 확인한다.

Pi에 임시로 복사해 실행한다.

```sh
tmp=$(ssh cmini01@cmini01.local 'mktemp -d /tmp/llmos-probe.XXXXXX')
scp scripts/pi-openai-probe.py "cmini01@cmini01.local:$tmp/"
ssh cmini01@cmini01.local "python3 $tmp/pi-openai-probe.py --endpoint http://LLM_HOST:18080 --chat 'hello'; rc=\$?; rm -rf '$tmp'; exit \$rc"
```

실제 endpoint가 아직 없으면 성공으로 간주하지 않는다. 대신 loopback mock이 script의 HTTP, JSON, 모델 목록과 chat parsing 경로만 검사한다.

```sh
python3 /tmp/llmos-probe.XXXXXX/pi-openai-probe.py --mock --chat hello
```

`MODE mock-loopback` 및 `PASS`는 **remote llm-os가 동작한다는 증거가 아니다**. 실제 endpoint 검증에는 접근 가능한 URL(그리고 필요하면 `LLMOS_API_KEY`)이 필요하다. 네트워크/인증/endpoint 오류는 `FAIL endpoint probe`와 nonzero exit status로 끝난다.

## cmini01.local 실측 (2026-12-13)

| 항목 | 값 |
|---|---|
| kernel / CPU | Linux 6.18.50+rpt-rpi-v6, `armv6l`, BCM2835 |
| userspace | 32-bit (`getconf LONG_BIT=32`) |
| RAM | 426 MiB total, probe 시 326 MiB available; swap 425 MiB |
| root storage | 29 GB, 26 GB available |
| 기본 runtime | Python 3.13.5, curl 8.14.1; `git`, `node`, `elixir`, `erl` 없음 |

이 사양에서는 로컬 LLM 추론, 모델 다운로드, x86-64 Asterinas guest와 QEMU emulation은 범위 밖이다. 로컬 추론을 실제로 재 보면 135M 모델로 생성 0.42 tok/s, 첫 토큰 44~52초다([실측](pi-zero-benchmark.md)). 원격 endpoint의 주소·네트워크 연결·인증은 별도 의존성으로 남는다.
