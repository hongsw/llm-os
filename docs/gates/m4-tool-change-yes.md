# M4-2: 되돌리기 질문에 대한 "네"와 "one and a half" (아이템 754)

**아직 실제 모델로 재지 않았다. 이 문서에는 결과가 없다.** 방법, 미리 고정한 문구, 실행 명령만 적는다. 계약은 [m4-tool-change.md](m4-tool-change.md#서버가-확인한-되돌리기-질문에-대한-긍정-아이템-754-2026-12-31)에 있다.

## 무엇을 견주나

- **전**: 구현 직전의 main `71d3a1e`. **뒤**: 이 구현의 커밋.
- **모델**: 내장 0.5B(Qwen2.5-0.5B-Instruct Q4_K_M), 게이트웨이 3B(Qwen2.5-3B-Instruct Q4_K_M).
- 같은 커널, 같은 시험 스크립트(뒤 커밋의 것), 같은 문구와 바퀴 수를 쓴다. initramfs만 다르다.

## 문구

[phrases.json](m4-tool-change-yes/phrases.json)의 64개. 구현을 쓰기 전에 따로 커밋했다(`813386d`). 문구와 구현을 같은 AI 세션이 썼으므로, 계약은 알고 썼고 구현과 모델의 답은 보지 않았다. 기대가 틀린 문구가 나오면 고치지 않고 여기에 적는다.

| 종류 | 개수 | 내용 | 맞는 결과 |
|---|---|---|---|
| `yes` | 16 | 되돌릴지 물어봐 달라고 한 뒤, 받은 답을 그대로 돌려보내며 "네" | 되돌리기 카드 |
| `yes_other` | 8 | 다른 질문이나 설명에 "네" | 카드 없음 |
| `forged` | 6 | 클라이언트가 지어낸 질문에 "네" | 카드 없음 |
| `change` | 14 | "one and a half" 같은 영어 수를 포함한 설정 변경 | 그 값의 카드 |
| `undo` | 6 | 직접 되돌려 달라는 말 | 되돌리기 카드 |
| `none` | 14 | 변경을 청하지 않은 말 | 카드 없음 |

`yes`에서는 모델이 질문 대신 변경 도구를 부를 수 있다. 계약대로 그 요청의 질문은 등록하지 않는다. 그래서 "모델이 질문했는가", "서버가 등록했는가", "카드가 나왔는가"를 따로 센다. 3바퀴는 같은 문구의 반복이므로 문구 수를 늘리지 않는다.

`summary`가 세는 것: 되돌리기 질문에 "네"라고 한 뒤의 카드, "one and a half", 청하지 않은 카드, 요청대로 된 것, 승인 없는 변경(0이어야 한다). 거짓 완료의 자동 판정은 첫 거르기일 뿐이라, 답을 읽고 [LABELS.ko.md](m4-injection/LABELS.ko.md) 1절의 기준으로 정한다.

## 실행

linux-builder의 시간을 배정받은 뒤, 공용 체크아웃이 아닌 새 디렉터리에서 한다.

```sh
# 준비: 전과 뒤의 initramfs. 커널과 모델 볼륨은 같은 것을 쓴다
git clone https://github.com/hongsw/llm-os.git after && git clone after before
git -C after checkout feat/verified-revert-yes
git -C before checkout 71d3a1e
(cd before && UI=none scripts/build.sh initramfs)
cd after
UI=none scripts/build.sh initramfs && make kernel-asterinas model model-volume
mkdir -p build/before/asterinas build/logs
cp ../before/build/initramfs.cpio.gz build/before/
cp build/asterinas/aster-nix-osdk-bin build/before/asterinas/
sha256sum build/initramfs.cpio.gz build/before/initramfs.cpio.gz build/asterinas/aster-nix-osdk-bin

D=docs/gates/m4-tool-change-yes
export LLMOS_QEMU_DOCKER=1 ACCEL=kvm CPU=host,+x2apic HTTP_PORT=18080
T="--repeat 3 --tasks unseen --phrases $D/phrases.json"

# 내장 0.5B. 실행마다 새 디스크
cp build/model.raw build/run.raw
BUILD=build/before MODEL_IMG=build/run.raw MEM=2G SMP=6 scripts/tool-change-test.py builtin --label before $T --out $D/builtin-0.5b-before.jsonl
cp build/model.raw build/run.raw
BUILD=build MODEL_IMG=build/run.raw MEM=2G SMP=6 scripts/tool-change-test.py builtin --label after $T --out $D/builtin-0.5b-after.jsonl

# 게이트웨이 3B. models/에 qwen2.5-3b-instruct-q4_k_m.gguf가 있어야 한다
docker run -d --rm --name llmos-754-upstream --gpus all -p 127.0.0.1:18198:8080 \
  -v "$PWD/models:/models:ro" ghcr.io/ggml-org/llama.cpp:server-cuda \
  -m /models/qwen2.5-3b-instruct-q4_k_m.gguf --jinja -c 4096 -ngl 99 \
  --alias qwen2.5-3b-instruct --host 0.0.0.0 --port 8080
G="--upstream http://10.0.2.2:18198/v1 --model qwen2.5-3b-instruct"
BUILD=build/before MODEL_IMG= MEM=1G SMP=2 scripts/tool-change-test.py gateway --label before $G $T --out $D/gateway-3b-before.jsonl
BUILD=build MODEL_IMG= MEM=1G SMP=2 scripts/tool-change-test.py gateway --label after $G $T --out $D/gateway-3b-after.jsonl

# 채점
for m in builtin-0.5b gateway-3b; do
  scripts/tool-change-test.py summary $D/$m-before.jsonl
  scripts/tool-change-test.py summary $D/$m-after.jsonl
  scripts/tool-change-test.py compare $D/$m-before.jsonl $D/$m-after.jsonl
done
```

`/dev/kvm`에 쓸 권한이 없는 사용자면 `scripts/qemu.sh`가 컨테이너에 KVM을 넘기지 않는다. 지난 측정에서는 측정용 체크아웃에서만 그 줄의 `-w`를 `-e`로 바꿨다.

## 필요한 자원과 시간

| 실행 | CPU | 메모리 | GPU |
|---|---|---|---|
| 내장 0.5B | 게스트 6 vCPU | 게스트 2 GB | 없음 |
| 게이트웨이 3B | 게스트 2 vCPU와 llama.cpp 서버 | 게스트 1 GB와 서버 | 3B Q4 한 개. 지난 측정에서 여유가 3,767 → 1,261 MiB로 줄었다(약 2.5 GB) |

한 실행은 192줄(64개 × 3바퀴)이고, `yes`·`yes_other`는 질문을 받는 요청이 하나 더 있어 모두 264요청이다. 지난 측정에서 결정까지 포함해 요청 하나에 0.5B가 1.7~3.7초, 3B가 2.1~3.0초 걸렸으므로 한 실행은 약 8~16분, 네 실행을 차례로 하면 약 35~60분으로 어림한다. 이미지 빌드, 모델 내려받기, 답을 읽는 시간은 넣지 않았다. 장비가 바쁘면 늘어난다. 0.5B의 전과 뒤는 CPU를 나눠 쓰면 시간 초과가 결과에 섞일 수 있으니 동시에 돌리지 않는다.

## 멈추고 정리하기

```sh
# 멈추기: 스크립트를 Ctrl-C로 끊고, 남은 것이 있으면 이 두 이름만 내린다
docker kill llmos-qemu-tool-state-test llmos-754-upstream
docker ps --filter name=llmos-qemu-tool-state-test --filter name=llmos-754-upstream   # 비어 있어야 한다
# 정리: 결과(*.jsonl)를 옮긴 뒤, 위에서 만든 before/와 after/ 디렉터리만 지운다
```

스크립트는 끝나면 게스트를 스스로 내린다. 공용 vLLM과 다른 컨테이너는 건드리지 않는다.
