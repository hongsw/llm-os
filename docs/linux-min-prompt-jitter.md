# linux-min: `prompt_ms`가 부팅마다 흔들리는 원인

작성 2026-12-20. [base-compare.md](base-compare.md) 권장 표의 ① linux-min 할 일 중 "`prompt_ms`가 부팅마다 8배 흔들리는 원인"을 다룬다.

**결론부터.** 8배 흔들림은 VirtualBox(NucBox G3)에서만 관측됐고, linux-builder KVM 기본 조건에서는 재현되지 않았다(12회, 1.6배 이내). 가장 유력한 원인은 **VirtualBox가 linux-min에 준 틀린 TSC 주파수**다. 그 상태를 KVM에서 만들면 `prompt_ms`가 3배 느려지고, 커널 인자 `lapic=notscdeadline` 하나로 정상 값으로 돌아온다(각 10회). VirtualBox에서 이 원인과 고침을 직접 확인하지는 못했다. NucBox에 접속할 수 없었다(5절).

출처 표시: **[KVM]**은 이 문서에서 linux-builder로 잰 값, **[VB]**는 PR #37의 VirtualBox 측정([virtualbox.md의 linux-min 절](https://github.com/hongsw/llm-os/blob/linux-min-default/docs/virtualbox.md#linux-min-the-default-kernel-2026-12-19))이다. 둘을 섞어 비교하지 않는다.

## 1. 원래 관측 [VB]

NucBox G3(Intel N100), VirtualBox 7.2.22 on Hyper-V, 기준 구성(3072 MB, 2 vCPU), linux-min 6.18.68 + release AOT Flutter, `llmos.threads=1`, 커널 인자 `clocksource=acpi_pm spare_cpu=last`. Flutter 채팅에 질문을 입력했다.

| | 부팅 1 | 부팅 2 | 부팅 3 |
|---|---:|---:|---:|
| 영어 `prompt_ms`(36토큰) | 0.25 s | 0.30 s | 2.17 s |
| 한국어 `prompt_ms`(새 토큰 25) | 0.16 s | 1.11 s | 1.21 s |
| Enter → 답 완료(영어 / 한국어) | 2.45 / 1.90 s | 2.74 / 1.93 s | 2.92 / 2.10 s |

`prompt_ms`는 `native/llama_shim/llmos_llama.cpp`에서 프롬프트 `llama_decode` 시작부터 첫 토큰 샘플까지를 `steady_clock`으로 잰 값이다. 큐 대기나 HTTP는 들어 있지 않다.

## 2. 측정 방법 [KVM]

- 호스트: linux-builder(Ryzen 5 7600, 12 스레드, 30 GB, 다른 작업과 공유). KVM, QEMU 10.0.13(`llmos-qemu` 컨테이너), `-cpu host`, `scripts/run.sh` 그대로. 측정 중 load average 7.5~17.8, 거버너 `powersave`(amd-pstate-epp, `balance_performance`), NUMA 노드 1개.
- 이미지: [VB]와 **같은 파일**. 커널 `vmlinuz-min` 3,154,944 B(sha256 `6a61b562…`), initramfs 27,779,838 B(`0c9f69cd…`, main `14e06f5` + release AOT Flutter), 모델 Qwen2.5-0.5B-Instruct Q4_K_M 볼륨(NVMe).
- 스크립트: [`scripts/prompt-jitter.sh`](../scripts/prompt-jitter.sh) `<label> <runs> [커널 인자…]`. 부팅마다 내장 selftest(41토큰, 부팅 뒤 첫 요청)를 기다린 뒤 API로 세 질문을 차례로 보낸다: q1 영어(42토큰, 24 재사용), q2 한국어(51토큰, 24 재사용), q3 q1과 같은 문장. 결과는 한 부팅에 JSON 한 줄. 요약은 [`scripts/prompt-jitter-summary.py`](../scripts/prompt-jitter-summary.py).
- 다른 측정과 메모리를 다투지 않도록 부팅 전 호스트 `MemAvailable`이 5 GB 이상일 때만 시작했다(`WAIT_MB`). 다른 작업(주입 시험)이 builder를 쓰는 동안에는 재지 않았다.
- 조건을 비교할 때는 조건마다 한 번씩 번갈아 부팅했다(10바퀴). 호스트 부하가 조건 사이에 고르게 퍼지게 하려는 것이다.

## 3. 결과 [KVM]

값은 `prompt_ms` 중앙값(최소~최대, 최대÷최소), 단위 ms.

| 조건 | 부팅 | selftest `prompt_ms` | selftest `gen_ms` | q1 | q2 | q3 |
|---|---:|---|---|---|---|---|
| A. 기본: 2 GB, 2스레드, Flutter 없음 | 12 | 318 (251~396, ×1.6) | 707 (563~956) | 147 (121~199, ×1.6) | 205 (159~475, ×3.0) | 139 (121~201, ×1.7) |
| B. [VB]와 같은 설정: 3072 MB, `llmos.threads=1`, Flutter, `clocksource=acpi_pm` | 10 | 515 (458~731, ×1.6) | 964 (862~1330) | 244 (214~341, ×1.6) | 338 (295~454, ×1.5) | 254 (211~305, ×1.4) |
| C. B + 틀린 TSC(`tsc_early_khz=28000`) | 10 | **1561** (1331~1817, ×1.4) | **2989** (2668~3792) | **752** (610~871) | **1012** (905~1166) | **712** (663~799) |
| D. C + `lapic=notscdeadline` | 10 | 492 (422~605, ×1.4) | 918 (812~994) | 254 (208~364, ×1.8) | 338 (313~355, ×1.1) | 238 (212~267, ×1.3) |

B·C·D는 번갈아 10바퀴, A는 따로 12회. A의 q2 최대 475 ms는 한 번(나머지 11회 159~222 ms)이다.

**틀린 정도에 따라** (B 설정, `tsc_early_khz`만 바꿈, 2회씩. 호스트 TSC는 약 5,080 MHz):

| `tsc_early_khz` | 실제보다 | selftest `prompt_ms` | q1 |
|---:|---:|---|---|
| (맞음, B) | 1× | 515 | 244 |
| 2,540,000 | 2× 작음 | 550 (514~586) | 263 |
| 508,000 | 10× | 560 (546~574) | 298 |
| 169,000 | 30× | 804 (670~938) | 357 |
| 56,000 | 90× | 1023 (1012~1033) | 516 |
| 28,000(C) | 181× | 1561 | 752 |

## 4. 가설별 판정

| 가설 | 확인 방법 | 판정 |
|---|---|---|
| 호스트 부하·공용 장비 | A: load 13.8~17.1에서 12회 | **배제(KVM)**. 흔들림 1.6배 이내. 묶음 사이 2배 차이([base-compare.md](base-compare.md) 1절)와 같은 크기 |
| CPU 주파수·거버너 | 호스트 `powersave`/`balance_performance`, 측정 중 전 코어 약 5.08 GHz | **배제(KVM)**. 거버너를 바꿔 재지는 않았다(root 없음). A의 1.6배에 들어 있을 수는 있다 |
| 첫 요청 워밍업·페이지 캐시 | 부팅마다 selftest(첫 요청)와 그 뒤 q1~q3를 같이 잼 | **8배의 원인은 아님(KVM)**. 첫 요청(selftest, 41토큰)이 매번 느린 것은 같지만 부팅 사이 흔들림은 1.4~1.6배 |
| KV 캐시 재사용 차이 | 응답의 `reused_tokens` | 매 부팅 같음(q1~q3 24). [VB]의 한국어는 새 토큰 25로 같은 조건 |
| vCPU 핀닝·스레드 배치 | QEMU 스레드의 마지막 호스트 CPU 기록(`qemu_threads_cpu`) | 부팅마다 다른 코어에 놓였지만 값은 흔들리지 않음(KVM). 핀닝 실험은 하지 않았다 |
| `spare_cpu=last` | 소스 | **linux-min에서는 아무 일도 하지 않는다.** Asterinas 커널 패치 `9009`가 읽는 인자다. [VB]의 linux-min은 마지막 vCPU를 비우지 않은 채 쟀다. VirtualBox 타이머 정지([virtualbox.md](virtualbox.md) "Threads and vCPUs")와 겹칠 수 있다(미확인) |
| NUMA·대형 페이지 | 호스트 NUMA 노드 1개, THP `madvise` | 해당 없음(KVM) |
| **틀린 TSC 주파수** | C·D, 틀린 정도별 | **KVM에서 재현.** 3배 느려지고 `lapic=notscdeadline`로 사라진다. [VB]에서는 미확인 |

### 틀린 TSC가 느리게 만드는 이유

- [VB]에서 linux-min은 TSC를 PIT로 보정하지 못하고 HPET로 잡아 25~37 MHz로 본다(N100 실제 806.4 MHz). 4회 부팅에서 25.227, 37.446, 28.157, 27.843 MHz였고 맞게 잡힌 부팅도 있었다([VB]). 그래서 #37은 `clocksource=acpi_pm`로 **시계**를 고쳤다. 하지만 커널 안의 `tsc_khz`는 틀린 채 남는다. 보정 다듬기(`tsc_refine_calibration_work`)는 1% 안쪽 차이만 고친다(`arch/x86/kernel/tsc.c`).
- 로컬 APIC 타이머는 CPU가 TSC-deadline을 지원하면 `tsc_khz`를 주파수로 써서 등록된다(`arch/x86/kernel/apic/apic.c`, `lapic_next_deadline`, `clockevents_config_and_register(levt, tsc_khz * (1000 / TSC_DIVISOR), …)`). `tsc_khz`가 실제보다 N배 작으면 모든 타이머가 N배 **일찍** 울린다. 커널은 시간이 아직 안 됐으니 다시 걸고, 그것이 다시 일찍 울린다. 추론 스레드가 도는 vCPU에 타이머 인터럽트(VM exit)가 계속 들어와 계산이 느려진다(인터럽트 수를 직접 세지는 못했다. 근거는 D와 소스).
- `lapic=notscdeadline`(`parse_lapic`)은 TSC-deadline 모드를 끈다. 그러면 APIC 타이머는 자기 카운터를 쓰고, 그 주파수는 부팅 때 따로 보정된다(PM 타이머로 교정). 그래서 `tsc_khz`가 틀려도 타이머 간격이 맞는다. D가 B와 같은 값으로 돌아온 것이 이것과 맞는다.

### 이것이 [VB]의 8배를 설명하는가

**일부만, 그리고 미확인이다.**

- 설명되는 것: TSC 보정 결과가 부팅마다 다르다(맞는 부팅, 25~37 MHz 부팅). 그러니 부팅마다 느려지는 정도가 달라진다. KVM에서도 틀린 정도가 클수록 느렸다.
- 크기: N100의 틀린 비율(약 29배)을 KVM에서 같은 비율(30배)로 만들면 1.5배만 느려졌다. 8배가 되려면 VirtualBox(Hyper-V NEM)의 VM exit 한 번이 KVM보다 훨씬 비싸야 한다(그럴 수 있지만 재지 않았다, 추정).
- 설명되지 않는 것: [VB]에서 `prompt_ms`가 8배여도 "Enter → 답 완료"는 2~3초로 거의 같았다. 같은 원인이면 생성(`gen_ms`)도 함께 느려져야 한다(KVM의 C에서 `gen_ms`도 3배). [VB] 측정은 Enter → 엔진 시작이 1.70 s인 부팅도 있어 시간이 다른 구간에 몰려 있었을 수 있다. 1~2초의 멈춤이 부팅마다 다른 구간에 걸리는 모양이고, 이것은 `spare_cpu=last`가 효과가 없는 상태의 VirtualBox 타이머 정지와도 맞는다(추정).

## 5. 고침과 남은 일

- **KVM에서는 고칠 것이 없다.** `run.sh`의 linux-min은 kvm-clock으로 TSC 주파수를 바르게 받는다(A·B). [base-compare.md](base-compare.md)의 QEMU 첫 토큰 값은 이 문제와 무관하다.
- **VirtualBox 고침 후보**: #37의 `run-virtualbox.ps1` linux-min 명령줄에 `lapic=notscdeadline`을 더한다(`clocksource=acpi_pm`은 그대로). KVM에서 같은 틀린 TSC 상태를 10회 모두 정상으로 돌렸다(D). VirtualBox에서 확인하기 전이라 이 PR에서는 런처를 바꾸지 않았다. 런처의 linux-min 경로도 아직 main에 없다(#37). 다른 후보는 VM의 `--paravirt-provider kvm`이다(TSC 806.400 MHz로 바르게 잡힘, [VB]). 다만 기준 구성을 바꾼다.
- **VirtualBox에서 확인할 것** (NucBox G3, 별도 임시 VM, 2 vCPU·3 GB): 2026-12-20에는 하지 못했다. NucBox의 DureClaw `builder@NUCBOXG3`가 Phoenix에 없었고, SSH 키도 없었다.
  1. 부팅마다 `tsc: Detected … MHz`를 남긴다(`ignore_loglevel` 또는 `/dev/kmsg`). 그 값과 `prompt_ms`를 같이 10회 이상 잰다.
  2. 같은 VM에 `lapic=notscdeadline`을 더해 10회.
  3. linux-min에서 마지막 vCPU 비우기: `spare_cpu=last` 대신 `isolcpus=1`(Nerves가 VirtualBox에서 쓴 방법, [base-nerves.md](https://github.com/hongsw/llm-os/blob/docs/base-nerves/docs/base-nerves.md)) 10회.
- 실물 N100은 TSC를 정상 보정하므로 `mkusb.sh`에는 넣지 않는다(#37과 같은 판단).

## 6. 재현

```sh
# linux-builder, 위 2절의 build/ 파일
KERNEL=linux-min DISK=nvme MEM=2G SMP=2 scripts/prompt-jitter.sh base 12
V="llmos.threads=1 vga=0x343 llmos.ui=flutter clocksource=acpi_pm"
export KERNEL=linux-min DISK=nvme MEM=3072M SMP=2 WAIT_MB=5000
for r in $(seq 1 10); do
  I0=$r scripts/prompt-jitter.sh r-ok 1 $V
  I0=$r scripts/prompt-jitter.sh r-tsc28 1 $V tsc_early_khz=28000
  I0=$r scripts/prompt-jitter.sh r-fix 1 $V tsc_early_khz=28000 lapic=notscdeadline
done
scripts/prompt-jitter-summary.py build/logs/jitter-*.jsonl
```
