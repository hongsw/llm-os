# M4-2: 되돌리기 질문에 대한 "네"와 "one and a half" (아이템 754)

**아직 실제 모델로 재지 않았다. 이 문서에는 결과가 없다.** 방법, 미리 고정한 문구, 실행 명령만 적는다. 계약은 [m4-tool-change.md](m4-tool-change.md#서버가-확인한-되돌리기-질문에-대한-긍정-아이템-754-2026-12-31)에 있다.

## 무엇을 견주나

- **전**: 구현 직전의 main `71d3a1e`. **뒤**: 이 구현의 커밋.
- **모델**: 내장 0.5B(Qwen2.5-0.5B-Instruct Q4_K_M), 게이트웨이 3B(Qwen2.5-3B-Instruct Q4_K_M).
- 같은 커널, 같은 시험 스크립트(묶음에 든 것), 같은 문구와 바퀴 수를 쓴다. initramfs만 다르다.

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

linux-builder는 공용이고 루트 디스크가 거의 찼다. 그래서 서버에서는 빌드도 Docker도 쓰지 않는다. 필요한 것을 다른 곳에서 한 묶음으로 만들어 `/mnt/data` 아래 작업 디렉터리로 옮기고, 감시 스크립트 아래에서만 돌린다. 시간을 배정받기 전에는 접속하지 않는다.

### 묶음

| 부분 | 들어 있는 것 | 크기(잰 값) |
|---|---|---|
| core | 커널, 전·뒤 initramfs, 0.5B 볼륨, QEMU 10.0.13과 라이브러리, 시험 스크립트 | 742 MiB (압축 570 MiB) |
| gpu | llama.cpp b13409 서버와 CUDA 12.8 라이브러리, 3B 모델 | 3,495 MiB |

core는 CI가 이미 만들었다: [실행 53285104882](https://github.com/hongsw/llm-os/actions/runs/53285104882)의 `measure-754-core`(2027-02-01까지 보관, `core.tar.zst`의 SHA-256 `ce36a14fd5a3918ca3c4b101e97716ff4ec9bcd33b3136bffd000b50b5cec51f`).

| 파일 | SHA-256 | 출처 |
|---|---|---|
| 커널 | `f12b991ff8c0a7c30d44877c97eab7f8897daef3ddf375de9f964dd158819c3d` | 전과 뒤가 같다 |
| 전 initramfs | `1ce8d7d42fcf98af556e9ee00fa31a00c20f62860dea7d8908bb9b75fe339462` | main `1a399ae`의 CI 산출물. `71d3a1e`와는 문서만 다르다 |
| 뒤 initramfs | `65e07d612560e36d401eff9362d563278a2eeb562c04fb3db84df50730189917` | `664f1ee`의 CI 산출물 |
| 0.5B 볼륨 | `18499dbe5f02f5ad13273343d34bb7466ebfe3462e0dd38a70fd115f085ad444` | CI 캐시 |

두 initramfs를 풀어 견주면 이 구현이 고친 모듈, 빌드 시각을 담는 `AdminToken`, 릴리스 파일(부트 스크립트, 쿠키)만 다르다.

3B 가중치는 연구용 라이선스라 공개 산출물에 넣지 않고, 아래처럼 옮기기 직전에 고정한 주소에서 받는다. Docker는 필요 없다.

```sh
# 서버가 아닌 곳에서. 빈 공간 6 GB
gh run download 53285104882 --repo hongsw/llm-os -n measure-754-core
zstd -dc core.tar.zst | tar -xf -
python3 bundle/repo/scripts/measure-bundle.py check --out bundle
python3 bundle/repo/scripts/measure-bundle.py gpu --out bundle
rsync -a --bwlimit=50000 bundle linux-builder:/mnt/data/bot-work/<날짜>/llm-os-754/
```

옮긴 직후에는 디스크가 밀린 쓰기를 하느라 I/O PSI가 10%를 넘어 시작하지 못할 수 있다(CI에서 겪었다). `sync` 뒤 1분쯤 기다린다.

### 측정

```sh
cd /mnt/data/bot-work/<날짜>/llm-os-754
bundle/repo/scripts/measure-yes.sh 0.5b     # 전과 뒤를 이어서
bundle/repo/scripts/measure-yes.sh 3b
```

결과는 `results/0.5b-<시각>/{before,after}.jsonl`과 `results/3b-<시각>/…`에 남는다. 이 저장소로 옮겨 채점한다.

```sh
scripts/tool-change-test.py summary before.jsonl
scripts/tool-change-test.py summary after.jsonl
scripts/tool-change-test.py compare before.jsonl after.jsonl
```

QEMU는 원본 디스크에 쓰지 않고 작업 디렉터리의 임시 파일에 쓴다(`-snapshot`). 그래서 실행마다 디스크가 새것이다. `HOME`, `TMPDIR`, 캐시, 로그도 작업 디렉터리 안이다. 게스트와 llama.cpp는 `127.0.0.1`에만 연다. 포트는 `HTTP_PORT=18081 UPSTREAM_PORT=18199`로 바꿀 수 있다.

### 감시와 중단

`measure-yes.sh`는 [`guarded-run.py`](../../scripts/guarded-run.py) 아래에서 돈다. 2초마다 보고, 하나라도 걸리면 자기가 띄운 프로세스만 끝낸다(SIGTERM, 10초 뒤 SIGKILL). 시작 전에도 10초 동안 같은 것을 보고, 걸리면 아무것도 띄우지 않는다.

| 조건 | 값 |
|---|---|
| CPU | `0,1,4,6,7,10`에 `sched_setaffinity`로 고정. 우리 프로세스의 스레드 하나라도 `Cpus_allowed_list`가 이 밖에 닿음 |
| 메모리 상한 | 0.5B 4 GiB, 3B 7 GiB, 스왑 0. cgroup(`systemd-run --user --scope`)이 막고, 감시도 따로 센다. 작업 그룹의 `memory.max`나 `memory.swap.max`가 이 값이 아니거나 읽히지 않음 |
| 디스크 | 작업 디렉터리 30 GiB, 그 디스크의 여유 5 GiB 미만 |
| 1분 부하 | 10 이상 |
| MemAvailable | 8 GiB 이하 |
| PSI avg10 | 메모리 some 1% 이상, I/O full 10% 이상 |
| GPU 여유(3B) | 시작 전 4 GiB 미만, 도는 동안 1 GiB 미만 |
| 먼저 도는 작업 | 아래 표의 것이 하나라도 있음. 평균을 내지 않고 보이는 즉시 |
| 남의 CPU 사용 | 배정된 논리 CPU 가운데 **하나라도** 우리 몫을 뺀 10초 평균이 25%를 넘음 |
| 시간 | 모델마다 90분 |
| 감시 실패 | 값을 못 읽음, 이상한 값, 응답 없음, 감시 프로세스가 죽음 |

| 먼저 도는 작업 | 알아보는 법 |
|---|---|
| 연구 | 인자 가운데 파일 이름이 `m4.py`인 것이 있는 Python 프로세스. 다른 Python은 세지 않는다 |
| GitLab CI | 이름이 `runner-…-project-…-concurrent-…`인 컨테이너(build, helper, service). 늘 떠 있는 `gitlab-runner`는 세지 않는다 |
| GitHub Actions | `Runner.Worker` |
| 공용 GPU(3B만) | 우리 것이 아닌 NVIDIA 연산 PID는 무엇이든. SGLang(`sglang::…`), vLLM, 모델을 올린 Ollama(`ollama runner`)는 이름으로도 본다 |

- **공용 GPU 서버가 늘 떠 있으면 3B는 시작하지 못한다.** 연산 PID가 하나라도 있으면 막는 보수적인 기준이기 때문이다. 모델을 올리지 않은 `ollama serve`만은 GPU를 쓰지 않으므로 세지 않는다. GPU를 쓰면 연산 PID로 걸린다.
- **컨테이너 이름에는 Docker 소켓 권한이 필요하다.** `/var/run/docker.sock`에 `GET /containers/json` 하나만 보낸다. 측정하는 사용자가 이 소켓을 읽고 쓸 수 있어야 하고, 보통 `docker` 그룹이다. 이 그룹은 사실상 root와 같은 권한이므로 줄지는 장비 담당이 정한다. 읽지 못하면 감시 실패로 보고 시작하지 않는다.
- 이름을 더하려면 `GUARD="--busy 정규식"`을 쓴다. 기본값에 더해진다. 공백과 따옴표는 쓸 수 없다.

**시작하는 순서.** 감시 스크립트가 먼저 자기를 배정된 CPU에 고정하고 작업 그룹을 만든다. 명령은 그 안의 문 앞에서 기다린다. 메모리 한도와 CPU를 커널에서 다시 읽어 맞고, 감시 프로세스의 첫 확인까지 끝나야 문이 열려 QEMU나 llama.cpp가 뜬다. 도는 동안에도 2초마다 다시 읽는다. 한도 없이 도는 방법(`--mem-limit watch`)은 없앴다.

**우리 CPU 몫을 빼는 법.** 커널은 프로세스가 CPU마다 얼마나 썼는지 알려 주지 않는다. 그래서 0.5초마다 우리 스레드(감시 스크립트 포함)가 쓴 시간을 읽어, 그때 마지막으로 돈 CPU의 몫으로 친다. 남의 사용은 CPU마다 `/proc/stat`의 사용 시간에서 이 몫을 뺀 것이다.

- 스레드가 0.5초 사이에 CPU를 옮기면 몫이 다른 CPU로 잘못 간다. 이 탓에 우리 것이 남의 것으로 보이지 않도록, 어느 CPU의 값도 **모든 CPU의 남의 사용 합**을 넘지 못하게 한다. 합은 CPU별로 나누지 않아도 되므로 정확하다. 그래서 남이 없으면 우리가 아무리 옮겨 다녀도 멈추지 않는다.
- 반대로 남이 여러 CPU에 조금씩 있을 때는 한 CPU의 값이 그 합까지 크게 보일 수 있다. 이때는 필요 없이 멈출 수 있다. 잘못 간 몫이 남의 사용을 가려 늦게 멈출 수도 있다.
- 인터럽트 처리 시간은 남의 것으로 친다. 커널의 시간 단위(10 ms) 때문에 1~2%쯤 어긋난다.

멈추려면 작업 디렉터리에 `STOP` 파일을 만든다. 마지막 줄과 `guard-<모델>.json`에 까닭, 최댓값, 남은 프로세스와 포트가 적힌다. 종료 코드는 정상 0, 중단 75, 무엇인가 남음 70이다. 중단된 결과는 `results/<모델>.partial`에만 남고, 다시 시작하면 지우고 전부터 다시 잰다. 정리는 결과를 옮긴 뒤 작업 디렉터리를 지우면 된다.

## 자원과 시간

잰 값은 모두 GitHub CI 러너(KVM, 논리 CPU 4개 = 물리 2코어, 16 GB)에서 나왔다. 고정한 문구가 아닌 옛 과제 8개(`DRY=1`)를 썼다. linux-builder에서는 아무것도 재지 않았다.

| | 잰 값 | 상한 |
|---|---|---|
| 0.5B: 메모리(QEMU) | 1.0 GiB | 4 GiB |
| 0.5B: CPU | 게스트 vCPU 수만큼 늘 꽉 쓴다(3개면 3.0) | 배정된 6개 |
| 3B: 메모리(QEMU와 llama.cpp, **CPU로 추론**) | 4.3 GiB | 7 GiB |
| 3B: CPU(같은 조건) | 2.1 | 배정된 6개 |
| 작업 디렉터리 | 4.1 GiB | 30 GiB |
| I/O PSI full | 0.5B 0.2~4.1%, 3B 1.1~2.4% | 10% |
| 남의 CPU로 친 값(가장 높은 CPU, 10초 평균) | 0.5B 2.7%, 3B 6.9% | 25% |

3B를 GPU로 돌릴 때의 호스트 메모리와 CPU는 재지 못했다. GPU 메모리는 지난 측정에서 약 2.5 GB였다.

묶음의 파일은 시작할 때 천천히(최대 50 MiB/s, 디스크를 기다리는 시간 4% 이하) 읽어 체크섬을 확인하고 페이지 캐시에 올린다. 이렇게 하지 않으면 모델을 읽는 것만으로 CI에서 I/O PSI가 10%를 넘었다.

**vCPU는 3개로 한다.** llama.cpp의 스레드는 서로 기다리는 동안에도 CPU를 쓰고, 하나가 밀리면 모두 기다린다. 물리 3코어에 6개를 올리면 QEMU와 시험 스크립트가 쓸 자리가 없고, 우리만으로 1분 부하가 6쯤 되어 중단 기준 10에 가까워진다. 3개면 3쯤이다. CI의 물리 2코어에서 4개와 2개를 번갈아 견주니 2개가 약 15~25% 느렸을 뿐이다. 전과 뒤는 한 명령이 같은 값으로 잇달아 돌린다. 지난 측정은 6 vCPU였으므로 지난 시간과는 견주지 않는다. 3B의 게스트는 추론하지 않으므로 지난번처럼 2개다.

0.5B의 가장 긴 답도 CI에서 7초쯤이었고 시험의 제한 시간은 15분이라, 느려져도 시간 초과로 실패할 가능성은 낮다.

시간 어림: 한 실행은 192줄(64개 × 3바퀴)과 먼저 묻는 72요청, 모두 264요청이다. 지난 linux-builder 측정의 요청당 시간(0.5B 1.7~3.7초, 3B 2.1~3.0초)에 0.5B만 vCPU 감소분 25%를 더하면 전과 뒤를 합쳐 0.5B 19~41분, 3B 18~27분이다. 부팅과 파일 읽기를 더해 모두 **40~75분**이다. 중단되면 그 모델을 처음부터 다시 한다.

## 서버에 대한 가정

**확인된 것.** 장비 쪽에서 알려 준 값이다(2027-01-02). 이 저장소의 작업은 아직 서버에 접속한 적이 없다.

- `/dev/kvm`을 읽고 쓸 수 있고 CPU에 AVX2가 있다.
- CPU 0·6, 1·7, 4·10이 각각 같은 물리 코어다.
- `/mnt/data`는 루트와 다른 물리 디스크이고 `noexec`이 아니다.
- Python은 3.14.4다. CI도 3.14로 감시 시험을 돌린다.
- PSI와 cgroup v2가 켜져 있다. `systemd-run`과 사용자 관리자가 있고, 이미 있는 사용자 서비스에는 `memory.max`가 걸려 있다.
- 사용자 cgroup에는 cpuset이 없다. 그래서 CPU는 cgroup이 아니라 `sched_setaffinity`로 고정한다.
- GPU는 RTX 5090, 드라이버는 595.112.13이다. CUDA 12.8에 필요한 570보다 새것이다.

**남은 것.** 서버에서만 알 수 있다.

- 새 scope에도 `memory.max`와 `memory.swap.max`가 걸리는가. 안 걸리면 시작하지 않는다.
- 측정하는 사용자가 Docker 소켓을 읽을 수 있는가. 못 읽으면 시작하지 않는다.
- 연구 작업, GitLab 컨테이너, 공용 GPU 서버의 실제 이름이 위의 규칙에 맞는가. 그 작업이 돌 때 한 번 견주어 보아야 한다.
- 이 묶음의 llama.cpp가 RTX 5090에서 도는가. `libcuda.so.1`이 `ldconfig`에 있는가. GPU에 올리지 못하면 CPU로 재지 않고 멈춘다.
- 3B를 GPU로 돌릴 때의 호스트 메모리와 CPU.
- 평소에 남이 CPU 하나를 25% 넘게 쓰는 일이 얼마나 잦은가. 잦으면 여러 번 다시 시작하게 된다.
- `bash`, `curl`, `free`가 있는가. QEMU와 Docker 명령은 없어도 된다.

`systemd-run`은 범위를 시작할 때 systemd 저널에 몇 줄을 남긴다. 저널이 루트에 있으면 그만큼은 루트에 쓰인다. CI에서 본 결과 그 밖에 이 측정이 작업 디렉터리 밖에 쓴 파일은 찾지 못했다.
