# RISC-V 1단계: QEMU `virt`에서 게이트웨이 모드

결과(2026-12-19): **동작한다.** 같은 Asterinas 커밋(`ec5bb9e`)을 riscv64로 빌드하고, Alpine riscv64 위에 OTP/Elixir를 교차 빌드한 initramfs로 `qemu-system-riscv64 -M virt`에서 부팅했다. 커널 DHCP, `/healthz`, 게이트웨이 경유 스트리밍 채팅, ramfb 프레임버퍼 콘솔까지 확인했다. QEMU 시작부터 호스트 클라이언트의 첫 토큰까지 중앙값 **6.34초**(10회, TCG, 스텁 업스트림). 2026-12-19에 실제 모델(x86 llm-os 내장 Qwen2.5-0.5B)을 업스트림으로 붙여 경유 채팅도 확인했다. 그때 첫 토큰 중앙값은 **5.88초**(5회)다([아래](#실제-모델-업스트림-x86-llm-os-내장-05b)).

**이 숫자는 TCG(소프트웨어 에뮬레이션)의 값이다.** x86-64 호스트에는 riscv64 게스트용 KVM이 없어서 모든 게스트 명령어를 번역해 실행한다. [게이트 5](gates/gate5-gateway.md)의 x86 KVM 값(2.80초)과 직접 비교하면 안 된다. 실물 보드의 속도도 이 값으로 짐작할 수 없다.

실물 보드는 이번 범위 밖이다. 아래 "실물 보드로 가려면"에 확인한 것과 추정한 것을 나눠 적었다.

![riscv64 ramfb console](images/riscv64-ramfb-console.png)

QEMU 모니터 `screendump`로 뜬 ramfb 화면(800x600). 시리얼 출력이 프레임버퍼 콘솔에도 나온다(패치 9006의 미러가 riscv64에서도 동작). 한글 "안녕"이 빈칸인 것은 커널 콘솔 글꼴에 한글이 없어서이며 x86도 같다. 채팅 자체는 화면이 아니라 HTTP로 확인했다(아래).

## 무엇을 만들었나

| 항목 | 내용 |
|---|---|
| 커널 | Asterinas `ec5bb9e`(x86과 같은 핀, `nightly-2026-07-21`), `cargo osdk build --target-arch riscv64 --scheme riscv --release`, dev 이미지 `asterinas/dev:0.18.1-20260926` 그대로. 버전을 올릴 필요는 없었다 |
| 커널 패치 | 업스트림 0001~0009와 우리 9001~9010 중 **9004, 9007만 뺐다**(아래). riscv64 전용 9101(ramfb), 9102(clone 인자 순서) 추가 |
| userland | `builder/riscv64.Dockerfile`. OTP-29.1.1, Elixir 1.20.4, Alpine 3.22 riscv64 sysroot, clang/lld 교차. `beam.smp`는 정적 링크, emu flavor(BEAMJIT에 riscv64 백엔드가 없다) |
| NIF | `native/llmos_nif`를 `riscv64gc-unknown-linux-musl`, `NIF_FEATURES=""`(add/echo)로 정적 링크. **llama.cpp와 candle은 넣지 않았다.** 이 이미지는 게이트웨이로만 쓴다. 부팅 로그에 `{"llm","false"},{"llama","false"}`로 찍힌다 |
| initramfs | 9,668,173바이트(9.7 MB, gzip). 풀면 22 MB. x86 이미지(llama.cpp 포함)는 16.0 MB |
| 실행 | `scripts/run-riscv64.sh`: `-M virt -cpu rv64,svpbmt=true,zkr=true`, virtio-net(mmio), `-device ramfb` |

x86 경로(`scripts/build.sh`, `builder/Dockerfile`, `scripts/run.sh`)는 고치지 않았다. riscv64 전용 패치는 `builder/asterinas-patches/riscv64/`에 있고, x86 빌드는 그 상위 디렉터리의 `*.patch`만 읽으므로 들어가지 않는다. `scripts/gateway-test.py`에는 환경 변수 두 개(`LLMOS_RUN`, `BOOT_TIMEOUT`)만 추가했고 기본값은 이전과 같다. 수정한 `gateway-test.py`로 기존 x86 KVM 이미지(v0.2.0 빌드)를 2회 부팅해 통과했다(첫 토큰 3.61, 3.66초. 아래 부하에서, 스텁 업스트림). x86 이미지를 이 브랜치에서 다시 빌드하지는 않았다(입력이 바뀌지 않았다).

## 막혔던 곳과 해결

| 증상 | 원인 | 해결 |
|---|---|---|
| `aster-virtio` 컴파일 실패(`map_gsi_pin_to`) | 9004(VirtualBox용 virtio-pci INTx 폴백)가 x86 IOAPIC API를 부른다 | riscv64에서 9004 제외. `virt`의 장치는 virtio-mmio |
| OTP `crypto.so` 링크 실패(`R_RISCV_JAL cannot be used against symbol 'AES_set_encrypt_key'`) | Alpine riscv64의 `libcrypto.a` 어셈블리가 자기 export 함수를 `jal`로 부른다. lld는 공유 객체에서 이를 거부 | xcomp 설정 `DED_LDFLAGS`에 `-Wl,-Bsymbolic`. 영향받는 것은 쓰지 않는 `crypto.so`뿐이고 이미지에는 정적 `crypto.a`가 들어간다 |
| NIF가 `beam.smp`에 안 들어감 | JIT가 없으면 에뮬레이터가 `beam.emu`로 빌드되고 `beam.smp`로 복사된다. `beam.smp`만 지우면 make가 옛 `beam.emu`를 다시 복사 | 재링크 전에 `beam.emu`도 지운다 |
| qemu-user 스모크 테스트 실패(`Failed to write to erl_child_setup: 32`) | `beam.smp`가 `erl_child_setup`을 exec하는데 빌드 호스트에 riscv64 binfmt가 없다 | 스모크 단계를 빼고 실제 부팅으로 검증 |
| 화면 없음 | Asterinas는 RISC-V에서 프레임버퍼를 장치 트리에서 읽지 않는다(`main`까지 `TODO`). `-kernel` 부팅이라 펌웨어도 ramfb를 설정하지 않는다 | 패치 9101: fw_cfg `etc/ramfb`를 찾아 RAM 꼭대기 2 MiB 블록에 800x600 XRGB8888을 설정하고 부트 프레임버퍼로 보고 |
| `unsupported cache policy` 패닉 | 프레임버퍼 컴포넌트가 `WriteCombining`을 요청하는데 RISC-V 페이지 테이블 코드가 지원하지 않는다 | 9101에서 Svpbmt `NC`로 매핑 |
| `beam.smp killed by signal 11`(새 스레드가 0번지 읽기) | Asterinas `ec5bb9e`의 `clone`이 x86 인자 순서(`ctid`, `tls`)로 읽는다. RISC-V는 `tls`, `ctid` 순서 → musl 스레드의 TLS 포인터가 `__thread_list_lock` 주소가 됐다 | 패치 9102. 업스트림 `main`의 `7cdfd3df`(2026-12-05, "Fix `clone` argument order on RISC-V and AArch64")와 같은 내용. v0.19.0에는 없다 |
| 게스트가 아무것도 보내지 않음 | 9007(VirtualBox용 16비트 큐 알림)이 virtio-mmio에도 적용된다. QEMU virtio-mmio는 32비트가 아닌 레지스터 접근을 무시한다 | riscv64에서 9007 제외 |
| 프레임 앞에 2바이트가 붙어 나감, DHCP 응답 없음 | QEMU `virt`의 virtio-mmio 기본값은 레거시(v1)이고 헤더가 10바이트인데, Asterinas는 항상 12바이트 헤더를 쓴다 | `-global virtio-mmio.force-legacy=false`(modern v2). 커널은 그대로 |

마지막 두 가지는 패킷 캡처(`PCAP=... scripts/run-riscv64.sh`, QEMU `filter-dump`)로 찾았다.

## 측정: 부팅 → 첫 토큰 (스텁 업스트림)

linux-builder(Ryzen 5 7600 6코어/12스레드), QEMU 10.0.13(Debian trixie, `builder/qemu-riscv64.Dockerfile`), **TCG**, 게스트 1 GB·2 hart, ramfb 켬, 볼륨 없음. `LLMOS_RUN=scripts/run-riscv64.sh scripts/gateway-test.py http://10.0.2.2:8383/v1 stub 5`를 두 번(부팅 10회). 시작 전후 load average는 8.7~13.7로 높았다. TCG는 호스트 CPU에 묶이므로 이 부하가 값을 흔든다.

**업스트림은 vLLM이 아니라 스텁이다.** gate5의 업스트림(4090의 vLLM `127.0.0.1:8282`)은 작업 초반(2026-12-18 23:20경)에는 살아 있었지만 측정할 때는 프로세스가 없었고(포트 닫힘), GPU는 다른 Ollama 러너가 쓰고 있었다. 공용 장비라 vLLM을 다시 띄우거나 Ollama 모델을 올리지 않았다. 대신 `scripts/stub-upstream.py`(OpenAI 호환, 고정 문장을 단어 단위 SSE로 즉시 전송, 2 ms 간격)를 호스트에 띄웠다. 업스트림에 직접 보낸 첫 토큰은 0.00초로, gate5의 vLLM 직접 값(0.02~0.03초)과 거의 같은 조건이다.

QEMU 시작부터 초:

| 항목 | 중앙값 | 최소 | 최대 |
|---|---|---|---|
| 리스닝 시작(시리얼 로그) | 5.20 | 4.03 | 6.21 |
| **첫 토큰(호스트 클라이언트)** | **6.34** | 4.97 | 7.32 |
| `[DONE]` | 6.41 | 5.03 | 7.38 |
| 게스트 uptime(리스닝 시점) | 4.70 | 3.68 | 5.48 |
| 첫 토큰 − 리스닝 | 1.10 | 0.94 | 1.20 |

첫 토큰 전체 값: 1차 5.98, 5.75, 4.97, 5.74, 6.47 / 2차 6.62, 6.52, 6.22, 7.32, 6.95. 2차가 더 느렸고 그동안 load average가 올라갔다.

같은 10회의 시리얼 로그로 나눈 구간(중앙값):

| 구간 | 초 |
|---|---|
| QEMU 시작 → 커널 진입(`Enter riscv_boot`, 호스트 시각, OpenSBI 포함) | 0.35 |
| 커널 → `/init`(게스트 uptime) | 0.87 |
| `/init` → Elixir 앱 시작(`LLMOS starting`) | 3.54 |
| 앱 시작 → 리스닝 | 0.29 |

가장 큰 부분은 BEAM 부팅(인터프리터 `beam.smp`가 TCG 위에서 OTP 앱을 올리는 시간)이다. 리스닝 뒤 첫 토큰까지 약 1.1초는 gate5에서 본 "부팅 후 첫 네트워크 사용" 지연(x86 KVM에서 0.77초)과 같은 현상으로 보인다. `/healthz`도 첫 요청 0.939초, 두 번째 0.0096초였다. 원인은 확인하지 않았다.

참고로 같은 시각, 같은 부하에서 x86 KVM 이미지는 첫 토큰 3.61~3.66초였다(gate5 측정 당시 2.80초). 부하가 이 정도로 값을 바꾼다는 뜻이지 두 아키텍처의 비교가 아니다.

## 실제 모델 업스트림: x86 llm-os 내장 0.5B

위 10회는 스텁 업스트림으로 잰 값이다. 2026-12-19 06:29에 업스트림을 실제 모델로 바꿔 riscv64 게이트웨이 경유 채팅을 확인했다. 공용 vLLM은 건드리지 않았다. 외부 의존이 없도록 같은 linux-builder에서 x86 llm-os를 따로 띄워 업스트림으로 썼다.

- **업스트림:** v0.2.0 x86 이미지(`~/llmos-gateway/build`의 커널·initramfs 복사본), 내장 엔진, Qwen2.5-0.5B-Instruct Q4_K_M 볼륨(`model.raw`, 600 MB). KVM, 게스트 2 GB·2 vCPU, 호스트 포트 18081. `model_ready`는 uptime 4.72초였다.
- **riscv64 게이트웨이:** `llmos.upstream=http://10.0.2.2:18081/v1 llmos.upstream_model=qwen2.5-0.5b-instruct`. 조건은 위와 같다(TCG, 1 GB, 2 hart, ramfb).
- **명령:** `LLMOS_RUN=scripts/run-riscv64.sh BOOT_TIMEOUT=120 scripts/gateway-test.py http://10.0.2.2:18081/v1 qwen2.5-0.5b-instruct 5`
- **부하:** load average는 시작 9.37, 끝 10.06이었다.

QEMU 시작부터 초(부팅 5회):

| 항목 | 중앙값 | 최소 | 최대 |
|---|---|---|---|
| 리스닝 시작 | 4.75 | 4.31 | 5.45 |
| **첫 토큰** | **5.88** | 5.25 | 7.01 |
| `[DONE]`(48토큰) | 7.06 | 6.29 | 8.15 |
| 게스트 uptime(리스닝 시점) | 4.18 | 3.76 | 4.43 |
| 첫 토큰 − 리스닝 | 1.13 | 0.94 | 2.16 |
| 업스트림에 직접: 첫 토큰 | 0.03 | 0.03 | 0.09 |

첫 토큰 전체 값은 5.61, 5.88, 6.45, 7.01, 5.25초다. 스텁 측정(중앙값 6.34초)과 같은 범위다. 0.5B의 첫 토큰은 업스트림에 직접 보내도 0.03초라, 이 구성에서도 부팅 → 첫 토큰은 riscv64 게스트(TCG)가 거의 다 차지한다. `[DONE]`은 스텁(첫 토큰 뒤 0.06초)보다 약 1.1초 늦다. 48토큰을 실제로 생성하는 시간이며, 업스트림에 직접 요청했을 때 생성 시간은 1.28초였다. 두 측정은 시각과 부하가 달라 차이를 업스트림 탓으로만 돌리지는 않는다.

riscv64 게이트웨이를 거쳐 받은 실제 답(`temperature 0`, 응답의 `model`은 `qwen2.5-0.5b-instruct`):

> **Q.** What is a unikernel? Answer in one sentence.
> **A.** A unikernel is a type of software architecture where the entire system is designed and executed from a single, immutable kernel, which is responsible for managing the entire system's resources, processes, and interactions. ...

같은 경로로 한국어 질문("RISC-V가 뭐야? 한 문장으로 답해줘.")도 보냈다. 답은 "RISC-V는 블록체인 기술의 한 종류입니다. ..."로 틀렸다. 0.5B 모델의 품질 문제이고, 게이트웨이는 한글 SSE를 깨지 않고 그대로 넘겼다.

![riscv64 gateway to x86 0.5B](images/riscv64-ramfb-upstream-x86.png)

위 화면은 이 구성으로 부팅한 riscv64 게스트의 ramfb 화면이다(QEMU `screendump`, 위 두 질문을 보낸 직후). 업스트림 줄에 `http://10.0.2.2:18081/v1 model=qwen2.5-0.5b-instruct`가 보인다. 콘솔은 요청마다 로그를 찍지 않으므로 답은 화면에 나오지 않는다.

## 메모리

| 항목 | 값 |
|---|---|
| `beam.smp` RSS(채팅 4회 뒤, `/v1/llmos/status`의 `rss_kb`) | 50,868 KB(49.7 MB). x86 이미지는 69 MB였다(llama.cpp 포함) |
| Erlang 할당 합계(`erlang_total_kb`) | 38,905 KB |
| 최소 게스트 RAM | **104 MB**(부팅·스트리밍 채팅 1회 통과). 100 MB와 96 MB는 `beam.smp`가 SIGSEGV로 죽어 리스닝 전에 재부팅. 128·160·192·256·512 MB는 통과 |

최소 RAM은 ramfb 켬(2 MiB 블록 예약) 기준 한 번씩만 돌렸다. 여러 번 돌려 경계를 굳히지는 않았다.

## 그 밖에 확인한 것

| 확인 | 결과 |
|---|---|
| 커널 DHCP(패치 0004) | `net: eth0 10.0.2.15/24 ... (kernel dhcp)` |
| `/healthz`, `/v1/models`, `/v1/llmos/status` | 200 |
| 스트리밍 채팅(게이트웨이 경유, 스텁) | 48토큰 요청에 34청크와 `[DONE]` |
| 스트리밍 채팅(게이트웨이 경유, x86 llm-os 0.5B) | 5회 모두 48청크와 `[DONE]`(위 절) |
| `-cpu rv64,svpbmt=false,zkr=false`(Svpbmt·Zkr 없음) | 부팅, 첫 토큰 6.02초. 실물 보드에 두 확장이 없어도 이 경로는 막히지 않는다 |
| `-cpu rv64,v=true,vlen=256,...` | 부팅, 첫 토큰 6.57초. 다만 사용자 코드가 RVV를 쓰지 않으므로 벡터 지원 확인은 아니다(아래) |

## 확인하지 못한 것

- **vLLM(4090)으로 게이트웨이 채팅.** 실제 모델 경유는 x86 llm-os 내장 0.5B로 확인했다(위). 공용 vLLM으로는 재지 않았다. vLLM이 떠 있을 때 `LLMOS_RUN=scripts/run-riscv64.sh BOOT_TIMEOUT=120 scripts/gateway-test.py http://10.0.2.2:8282/v1 decision 5`로 잴 수 있다.
- HTTPS 업스트림, 키 파일 볼륨(riscv64에서는 블록 장치를 붙여 보지 않았다. virtio-blk-mmio는 Asterinas에 있다).
- 화면에서 하는 채팅(키보드 입력). 화면은 콘솔 출력만 확인했다.
- 부팅 후 첫 네트워크 사용 1.1초의 원인.
- 내장 추론(llama.cpp riscv64 빌드). 이번 범위 밖.

## 재현

```sh
scripts/build-riscv64.sh                      # userland(교차 OTP 약 10분) → initramfs → 커널
python3 scripts/stub-upstream.py 8383 &       # 업스트림이 없을 때만
scripts/run-riscv64.sh llmos.upstream=http://10.0.2.2:8383/v1 llmos.upstream_model=stub
curl -N http://127.0.0.1:18080/v1/chat/completions -H 'content-type: application/json' \
  -d '{"messages":[{"role":"user","content":"hi"}],"stream":true}'

LLMOS_RUN=scripts/run-riscv64.sh BOOT_TIMEOUT=120 scripts/gateway-test.py http://10.0.2.2:8383/v1 stub 5
MONITOR=4555 scripts/run-riscv64.sh ...       # 그리고 echo "screendump /path/x.ppm" | nc -q 3 127.0.0.1 4555
GUI=1 scripts/run-riscv64.sh ...              # QEMU 창에서 ramfb 화면 보기(호스트 QEMU에 GUI가 있을 때)
```

`build/riscv64/rootfs`와 `initramfs.cpio.gz`는 업스트림 스크립트가 컨테이너 안에서 만들어 root 소유가 된다(x86 빌드와 같다). 지울 때 권한이 필요할 수 있다.

## 실물 보드로 가려면

### 확인한 것(이번 작업에서 소스나 실행으로)

- **장치 탐색은 장치 트리 기반이다.** virtio-mmio(`virtio,mmio`), PCI는 `pci-host-ecam-generic`만, PLIC는 `sifive,plic-1.0.0`·`thead,c900-plic`·`andestech,nceplic100`·`riscv,plic0`, UART는 ns16550a와 SiFive UART(`kernel/comps/uart/src/arch/riscv`). 이것 말고 RISC-V SoC의 실제 장치 드라이버는 Asterinas `ec5bb9e`에 없다.
- **이더넷 드라이버 없음.** 커널의 NIC 드라이버는 virtio-net과 ENA(업스트림 패치, PCI)뿐이다. 보드의 온칩 MAC(Synopsys DWMAC 계열, SpacemiT K1 EMAC 등)용은 없다. PCIe 슬롯에 NIC를 꽂는 경로도 보드의 PCIe 컨트롤러가 generic ECAM이 아니면 안 된다.
- **디스플레이 드라이버 없음.** RISC-V에서 프레임버퍼를 장치 트리(`simple-framebuffer`)에서 읽는 코드가 없다(`main`까지 `TODO`). 9101은 QEMU ramfb 전용이다. U-Boot가 `simple-framebuffer` 노드를 넘기는 보드라면 그 노드를 읽는 몇십 줄이면 될 것으로 보인다(추정).
- **오디오 드라이버 없음.** Asterinas 커널 전체에 오디오 장치 드라이버가 없다(아키텍처 무관).
- **블록 장치**: virtio-blk(mmio)와 NVMe(PCI)뿐. SD/eMMC 컨트롤러 드라이버가 없다. 지금 이미지는 initramfs만으로 돌아가므로 게이트웨이 모드에는 디스크가 필요 없다.
- **RVV 사용자 공간 지원 없음.** `ostd/src/arch/riscv`에는 `sstatus.FS`(FPU) 처리만 있고 `sstatus.VS`(벡터 상태) 처리가 없다(`ec5bb9e`, v0.19.0, 2026-12 `main`에서 검색). 사용자 프로그램이 벡터 명령을 쓰면 트랩될 것이다(추정, 실행해 보지 않음). 내장 추론을 RVV로 하려면 커널에 벡터 문맥 저장·복원이 먼저 필요하다. 게이트웨이 모드에는 상관없다.
- **ISA 확장**: Svpbmt와 Zkr 없이도 부팅·서빙된다(QEMU에서). Svpbmt가 없으면 ramfb/프레임버퍼 매핑이 캐시 가능 메모리로 남는다.
- **클럭·부팅**: OpenSBI + `-kernel`로 S-mode 진입, 장치 트리는 a1로 받는다. 실물 보드에서는 OpenSBI/U-Boot가 같은 조건을 만들어 주면 된다(U-Boot `booti` 대신 ELF를 올리는 방법은 확인하지 않았다).

### 추정한 것(확인하지 않음)

- 실물 보드 1단계의 최소 작업: 보드 이더넷 MAC 드라이버 1개(가장 큼), 장치 트리 `simple-framebuffer` 파서, 보드 UART가 ns16550a 호환인지 확인. 오디오는 그다음 문제다.
- 대안으로 USB 이더넷을 생각할 수 있지만 Asterinas에 USB 호스트(xHCI) 드라이버도 RISC-V용으로 쓸 만한 것이 없어 보인다(소스를 자세히 보지는 않았다).
- 첫 토큰 시간: 실물 코어에서 BEAM 부팅 3.5초 구간이 크게 줄 것이다. 얼마나 줄지는 모른다.

### RVV 보드 후보

| SoC(보드 예) | 코어 / 벡터 | 근거 | 이더넷 | 비고 |
|---|---|---|---|---|
| SpacemiT K1/M1(Banana Pi BPI-F3, Milk-V Jupiter, Sipeed LicheePi 3A 등) | X60 8코어, **RVV 1.0, VLEN 256** | Banana Pi 데이터시트, Ubuntu 포럼 실측(VLEN 256) | 온칩 GbE MAC 2개. 리눅스용 K1 EMAC 드라이버는 2025-06 netdev 패치로 나왔다(메인라인 병합 여부 미확인) | 1순위로 본다(값싸고, 표준 RVV 1.0, 리눅스 업스트림 진행 중). 보드별 PHY·장치 트리는 미확인 |
| Sophgo SG2044(서버 보드) | C920v2 64코어, **RVV 1.0** | arXiv 2508.13840 평가 논문 | 미확인 | 전작 SG2042(Milk-V Pioneer)는 RVV 0.7.1이라 표준 툴체인으로 벡터화 불가. 개발용 보드 형태와 가격 미확인 |
| Canaan K230 | C908, RVV 1.0 | 기억에 의존(문서 미확인) | 미확인 | 큰 코어 1개라 추론용으로는 작다(추정) |
| StarFive JH7110(VisionFive 2), ESWIN EIC7700(Milk-V Megrez) | U74 / P550, **RVV 없음** | 기억에 의존(문서 미확인) | DWMAC 계열(추정) | 게이트웨이 모드용으로는 쓸 수 있지만 RVV 추론 후보는 아니다 |
| RVA23 프로파일 보드(2026 발표들) | RVV 1.0 필수 | 프로파일 정의상 | 미확인 | 출하·가격 미확인 |

근거 링크:
- [Banana Pi BPI-F3 / SpacemiT K1 datasheet](https://docs.banana-pi.org/en/BPI-F3/SpacemiT_K1_datasheet)
- [Testing RISC-V Vector instructions on the BPI-F3 (Ubuntu Discourse)](https://discourse.ubuntu.com/t/testing-risc-v-vector-instructions-on-the-bpi-f3/51030)
- [\[PATCH net-next 0/4\] Add Ethernet MAC support for SpacemiT K1](https://lkml.iu.edu/hypermail/linux/kernel/2506.1/08064.html)
- [Is RISC-V ready for HPC? An evaluation of the Sophon SG2044 (arXiv 2508.13840)](https://arxiv.org/html/2508.13840v1)

Asterinas 버전: RISC-V는 Asterinas에서 Tier 2이고, 0.19(2026-10)는 `ec5bb9e`에서 커밋 19개 뒤의 태그다. 이번에 필요했던 RISC-V 수정(clone 인자 순서)은 0.19 이후 `main`에 들어갔다. 실물 보드 작업을 시작할 때 커널 핀을 `main` 쪽으로 올리는 것을 검토할 만하다. 그때는 x86 게이트 1~5와 VirtualBox 확인을 다시 돌려야 한다.
