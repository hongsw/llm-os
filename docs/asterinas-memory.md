# Asterinas 메모리 사용: 원인과 줄이는 방법

결과 (2026-12-19): **원인을 찾았다.** Asterinas가 같은 모델에 리눅스보다 메모리를 더 쓰는 것은 커널이 메모리를 더 쓰기 때문이 아니라, **한 번 읽은 파일 페이지를 끝까지 내놓지 않기 때문**이다. 리눅스는 메모리가 모자라면 이 페이지를 회수하는데 Asterinas에는 페이지 캐시 회수가 없다. 그 위에서 앱 쪽 두 가지가 페이지 캐시를 키운다.

1. **llama.cpp의 가중치 재배열(CPU_REPACK).** AVX2에서 Q4_K 텐서를 별도 익명 버퍼에 다시 배열해 쓴다. mmap으로 로드하면 그 원본 파일 페이지는 로드 때 한 번 읽히고 다시 쓰이지 않는데도 매핑된 채 남는다. 7B에서 이 버퍼가 **2976.75 MiB**다. "3 GB 이상 더"의 거의 전부가 이것이다.
2. **ext2 O_DIRECT가 파일 끝에서 EINVAL.** 파일 크기가 4096의 배수가 아니면 Asterinas는 마지막 direct 읽기를 거부하고, llama.cpp는 조용히 buffered 읽기로 바꾼다. 그러면 페이지 캐시를 피하려던 `llmos.load=direct`도 모델 전체를 페이지 캐시에 남긴다.

메모리가 바닥나면 OOM 킬러 대신 사용자 페이지 폴트가 실패해 `beam.smp`가 SIGSEGV로 죽거나, 커널 힙 할당이 실패해 VM이 멈춘다.

줄이는 방법 두 가지를 넣었고 3B에서 최소 게스트 메모리가 **3.7 GB → 2.3~2.5 GB**로 줄어 리눅스와 같아졌다(생성 속도 유지). 7B는 아래 "7B" 절을 본다.

## 환경

linux-builder(Ryzen 5 7600, RAM 30 GB, RTX 4090은 게스트가 쓰지 않음, 다른 사용자와 공유), KVM, QEMU(`llmos-qemu` 컨테이너), 2 vCPU. Asterinas는 게이트 1~4와 같은 `ec5bb9e` 빌드, 리눅스 참조 커널은 6.1(`vmlinux-m0`). 모델 볼륨은 ext2(Asterinas는 NVMe, 리눅스는 virtio-blk). llama.cpp `e73bdeb`, 컨텍스트 4096.

| 모델 | 파일 | 크기 | CPU_REPACK 버퍼(실측, llama.cpp 로그) |
|---|---|---|---|
| Qwen2.5-0.5B-Instruct Q4_K_M | `models/SHA256SUMS`와 같은 파일 | 491,400,032 B | 28.05 MiB |
| Qwen2.5-3B-Instruct Q4_K_M | sha256 `5ee4f07c…caa6`(llmos-m4에서 쓰던 파일) | 1,929,903,008 B | 1265.62 MiB |
| Qwen2.5-7B-Instruct Q4_K_M | `models/SHA256SUMS`와 같은 파일 | 4,683,074,240 B | 2976.75 MiB (2026-12-13 `v7-mmap-10g.log`) |

호스트 메모리가 빠듯해 측정은 하나씩 돌렸다. 런마다 다른 `llmos-qemu-*` 게스트가 없고 호스트 `MemAvailable`이 게스트 크기보다 넉넉할 때만 시작했다. 측정 중 호스트 load average는 7~10이었다. 그래서 속도는 같은 조건에서도 ±10~15% 흔들린다. 메모리 수치는 흔들리지 않았다(같은 설정의 반복 런 차이 수 MB).

### 재는 방법

새 커널 명령줄 옵션 `llmos.memlog=500`은 앱 시작부터 0.5초마다 한 줄을 찍는다.

```
LLMOS mem uptime=7.86 erl_kb=38261 MemTotal=… MemFree=… MemAvailable=… [Cached= AnonPages= Mapped=] Slab=… VmSize=… VmRSS=… RssAnon=… RssFile=…
```

- **사용량** = `MemTotal − MemFree`. 두 커널에서 같은 뜻이다(커널·페이지 캐시·프로세스 전부).
- **회수 불가** = `MemTotal − MemAvailable`. 리눅스에서는 페이지 캐시 중 회수할 수 있는 몫이 빠진다. Asterinas는 `MemAvailable`을 `MemFree`와 같은 값으로 보고한다(`kernel/core/src/fs/fs_impls/procfs/meminfo.rs`의 주석: "Currently, no pages can be evicted"). 즉 Asterinas에서는 사용량 = 회수 불가다.
- 단계는 같은 로그의 `model_ready`, `first_token`, `selftest done` 줄로 나눈다. 부팅 직후 = 앱 시작 직후 첫 줄, 로드 후 = `model_ready` 직후 줄, 생성 중 = `first_token`과 `selftest done` 사이의 최댓값.
- 호스트 쪽에서 QEMU 프로세스의 RSS 최댓값도 같이 적었다(게스트가 실제로 건드린 메모리).
- 최소 게스트 메모리는 256 MB 간격으로 부팅해 셀프 테스트(41토큰 프롬프트, 최대 96토큰 생성)가 끝나는지로 판정했다.

## 1. 단계별 사용량

### 0.5B, 게스트 2 GB (MB)

| 설정 | 커널 | 부팅 직후 | 로드 후 | 생성 중 | 회수 불가(생성 중) | `RssAnon` / `RssFile` |
|---|---|---|---|---|---|---|
| mmap (기본) | Asterinas | 172 | 688 | 697 | 697 | 171 / 408 |
| mmap (기본) | 리눅스 | 121 | 728 | 728 | 386 | 171 / 462 |
| mmap, `llmos.repack=0` | Asterinas | 173 | 668 | 669 | 669 | 143 / 408 |
| mmap, `llmos.repack=0` | 리눅스 | 121 | 697 | 699 | 357 | 142 / 462 |
| `llmos.load=read` | Asterinas | 173 | 1217 | 1217 | 1217 | 606 / 32 |
| `llmos.load=read` | 리눅스 | 122 | 1163 | 1163 | 821 | 606 / 0 |
| `llmos.load=direct` | Asterinas | 172 | 1099 | 1101 | 1101 | 606 / 32 |
| `llmos.load=direct` | 리눅스 | 120 | 697 | 697 | 697 | 605 / 0 |
| `llmos.load=direct`, 파일 4096 패딩 | Asterinas | 173 | 752 | 752 | 752 | 606 / 32 |

0.5B에서는 재배열 버퍼가 28 MiB뿐이라 mmap의 차이가 작다. 대신 read와 direct의 차이가 잘 보인다. Asterinas direct는 로그에 `falling back to buffered I/O due to Invalid argument`가 찍히고 read와 거의 같은 양을 쓴다. 파일을 4096의 배수로 늘리면 그 줄이 사라지고 리눅스 direct(697)와 비슷해진다(752).

### 3B, 게스트 4 GB (MB)

| 설정 | 커널 | 부팅 직후 | 로드 후 | 생성 중 | 회수 불가(생성 중) | `RssAnon` / `RssFile` | 로드 | 프롬프트 | 생성 |
|---|---|---|---|---|---|---|---|---|---|
| mmap (기본) | Asterinas | 236 | 3568 | 3570 | 3570 | 1510 / 1866 | 25.1 s | 27.1 tok/s | 12.6 tok/s |
| mmap (기본) | 리눅스 | 132 | 3447 | 3449 | 1807 | 1510 / 1834 | 16.6 s | 32.6 | 13.6 |
| mmap, `llmos.repack=0` | Asterinas | 237 | 2300 | 2302 | 2302 | 244 / 1866 | 19.1 s | 25.1 | 10.6 |
| mmap, `llmos.repack=0` | 리눅스 | 134 | 2180 | 2182 | 540 | 245 / 1834 | 9.4 s | 35.2 | 12.6 |
| direct, 패딩 | Asterinas | 236 | 2292 | 2294 | 2294 | 2079 / 32 | 13.9 s | 34.3 | 13.5 |
| direct, 패딩 | 리눅스 | 137 | 2165 | 2166 | 2283 | 2079 / 0 | 10.6 s | 37.4 | 14.4 |
| read | Asterinas | 237 | 로드 중 SIGSEGV (30.8 s, 마지막 표본 3919) | | | 1897 / 30 | | | |
| read | 리눅스 | 132 | 3831 | 3833 | 2365 | 2078 / 0 | 14.4 s | 38.3 | 14.7 |

읽는 법:

- **같은 설정이면 두 커널의 사용량은 거의 같다.** 차이는 부팅 직후부터 있는 100~130 MB(Asterinas 커널 쪽)뿐이고 로드·생성 중에 벌어지지 않는다. `RssAnon`도 MB 단위까지 같다.
- **차이는 회수 가능 여부다.** 기본 mmap에서 리눅스의 회수 불가는 1807 MB, Asterinas는 3570 MB다. 차이 1763 MB 가운데 1266 MB가 재배열 원본 페이지, 나머지는 실제로 쓰는 매핑된 가중치 페이지다(리눅스도 이것을 내보내면 느려진다. 아래 2절).
- 재배열을 끄면(`repack=0`) 익명 메모리에서 1266 MB가 빠진다(1510 → 244). 파일 페이지(1866)는 그대로다. 생성 속도는 Asterinas에서 12.6 → 10.6 tok/s.
- 패딩한 direct는 파일 페이지를 남기지 않고(`RssFile` 32 = `beam.smp` 자체) 가중치를 익명 메모리 한 벌로만 든다. 메모리는 `repack=0`과 같고 재배열 커널을 그대로 쓰므로 속도는 기본보다 낫다. 로드도 Asterinas에서 25.1 → 13.9초로 빨라졌다.

## 2. 최소 게스트 메모리 (3B, 256 MB 간격)

| 설정 | Asterinas | 리눅스 |
|---|---|---|
| mmap (기본) | **3712 통과**(생성 13.8 tok/s), 3584 실패(커널 힙 할당 실패로 정지) | 2560부터 정상 속도(14.1 tok/s). 2304는 통과하지만 생성 10.9, 2048은 1.6 tok/s |
| mmap, `llmos.repack=0` | **2304 통과**(12.7 tok/s), 2048 SIGSEGV | 2304 통과(12.0). 2048은 0.5 tok/s |
| direct, 패딩 | **2560 통과**(15.2 tok/s), 2304·2048 SIGSEGV | 2304 통과(14.7), 2048 OOM 킬(SIGKILL) |

- 기본 설정에서 Asterinas는 리눅스(정상 속도 기준 2560)보다 **약 1.15 GB** 더 필요하다. 3B의 재배열 버퍼 1265.62 MiB와 맞는다.
- 리눅스는 모자라면 매핑된 가중치까지 내보냈다가 다시 읽으며 버틴다. 통과는 하지만 생성이 1/10로 느려진다(2048에서 1.6 tok/s). Asterinas는 버티지 못하고 죽는다. "통과"만 보면 리눅스의 최저치가 더 낮게 보이므로 표에 속도를 같이 적었다.
- 두 방법 모두 Asterinas의 최저치를 리눅스와 같은 수준(2.3~2.5 GB)으로 내린다. direct가 `repack=0`보다 256 MB 더 필요한 것은 로드 중의 일시적인 버퍼 때문으로 보인다(추정. 로드 후 사용량은 둘이 같다. 0.5초 표본이라 순간 최대치를 놓쳤다).

## 3. 원인 후보 하나씩

| 후보 | 판정 | 근거 |
|---|---|---|
| 페이지 캐시 회수 없음 | **원인** | Asterinas `MemAvailable` = `MemFree`(소스 주석이 회수 불가를 명시). `PageCache::evict_range`는 ktest 밖에서 쓰이지 않는다(`#[cfg_attr(not(ktest), expect(dead_code))]`). `fadvise64(POSIX_FADV_DONTNEED)`은 경고만 찍고 무시한다. 3B 기본 설정에서 리눅스는 `Cached` 1888 MB 가운데 대부분을 회수 가능으로 잡는다 |
| 모델 파일의 페이지 캐시 + 힙 이중 적재 | **원인(read, direct)** | read: 익명 사본(`RssAnon` 606 MB, 0.5B)에 더해 파일 전체가 페이지 캐시에 남는다(사용량 1217 vs mmap 697). 7B에서 read가 12 GB를 요구한 이유다(게이트 3). direct: 아래 EINVAL 때문에 같은 일이 생긴다 |
| llama.cpp 재배열 사본 | **원인(mmap 기본)** | 3B 1265.62 MiB, 7B 2976.75 MiB. 원본 파일 페이지가 매핑된 채 남는다(`RssFile` = 파일 전체). 리눅스에서도 같은 사본이 생기지만 원본을 회수한다 |
| mmap 미지원으로 인한 복사 | 아님 | Asterinas는 파일 mmap을 지원한다. `RssFile`이 파일 크기만큼(3B 1866 MB) 잡히고 익명 메모리는 리눅스와 같다. mmap 자체가 추가 사본을 만들지 않는다 |
| 할당기 단편화 | 증거 없음 | 같은 설정의 로드 후·생성 중 사용량이 리눅스와 100~130 MB 안에서 같고, 그 차이는 부팅 직후에 이미 있다. 단편화를 따로 재지는 않았다 |
| 스레드 스택 | 아님 | ggml 워커에 4 MB 스택을 주지만 `RssAnon`이 두 커널에서 같다. 2 vCPU 기준 워커 1개 |
| 커널 자체 | 작음 | 부팅 직후 100~130 MB 차이(게스트 2 GB 51 MB, 4 GB 104 MB로 게스트 크기에 따라 늘어남). 프레임 메타데이터 등으로 보인다(추정) |

### 죽는 방식

- 사용자 공간의 페이지 폴트가 프레임을 못 얻으면 `kernel/core/src/thread/exception.rs`가 그 오류를 그대로 SIGSEGV로 바꾼다. OOM 킬러가 없다. 콘솔에는 `[init] beam.smp killed by signal 11`만 남는다(`page fault handler failed` 경고는 `loglevel=error`라 안 보인다).
- 커널 쪽 할당이 먼저 실패하면 `ERROR : Failed to allocate a large slot` / `Heap allocation error, layout = Layout { size: 0xd00, … }`를 찍고 VM이 멈춘다(3B mmap 3584 MB). 패닉 메시지가 없어 `boot-test.sh`는 시간 초과까지 기다린다.

### ext2 O_DIRECT와 파일 끝

`kernel/core/src/fs/fs_impls/ext2/inode/file.rs`의 `Ext2Inode::read_direct_at`은 요청 길이가 블록(4096) 배수인지를 파일 끝 검사보다 먼저 본다. llama.cpp는 정렬된 길이로 읽다가 파일 끝에서 짧게 읽히면 남은(정렬 안 된) 길이로 한 번 더 `read`한다. 리눅스는 파일 끝에서 0을 돌려주고, Asterinas는 EINVAL을 돌려준다(추정. 실패한 호출 자체를 추적하지는 않았다. 관찰한 것은 패딩 전 EINVAL과 fallback 로그, 패딩 후 둘 다 사라짐, 리눅스는 패딩 전에도 fallback 없음이다). 4096으로 나눈 나머지가 0.5B 2912, 3B 2976, 7B 2752 B로 셋 다 정렬돼 있지 않고, 2026-12-13의 7B direct 로그에도 같은 fallback 줄이 있다. 게이트 3에서 `llmos.load=direct`가 Asterinas 8 GB에서 SIGSEGV였던 것도 이것으로 설명된다(direct가 사실상 read였다).

## 4. 바꾼 것

| 변경 | 내용 |
|---|---|
| `llmos.memlog=MS` | 위 `LLMOS mem` 줄. 꺼져 있으면 아무 일도 하지 않는다 (`LlmOs.MemLog`) |
| `llmos.repack=0` | llama.cpp `use_extra_bufts = false`. 재배열 사본을 만들지 않는다. NIF 인자는 그대로이고 `load_mode`에 `0x100` 비트를 더한다 |
| `scripts/mkmodel-volume.sh` | 볼륨에 넣는 GGUF를 4096의 배수로 늘린다(끝에 0). llama.cpp는 뒤의 바이트를 무시한다. 0.5B·3B·7B 모두 정상 생성 확인 |
| `llmos.load=direct` 보호 | 파일 크기가 4096의 배수가 아니면 `LLMOS load_warning …`을 찍고 mmap으로 로드한다. 예전 볼륨에서 direct가 조용히 read처럼 되는 것을 막는다 |

기본값(`llmos.load=mmap`, 재배열 켬)은 바꾸지 않았다. 메모리가 빠듯한 Asterinas 게스트에서는 **패딩한 볼륨 + `llmos.load=direct`**를 권한다. 3B에서 메모리는 1.3 GB 줄고 로드는 빨라지고 생성 속도는 같거나 낫다. 재배열 없는 커널이 느린 CPU에서 얼마나 느린지 모르므로 `llmos.repack=0`은 볼륨을 다시 만들 수 없을 때의 대안으로 둔다.

## 7B

이번에는 7B를 다시 재지 못했다. 작업 중 linux-builder의 `MemAvailable`이 4~5 GB(스왑은 가득)였고, 6 GB 게스트는 공용 장비를 스왑·OOM으로 밀어낼 수 있어 돌리지 않았다. 아래는 이전 실측과, 3B 결과에 근거한 추정이다.

이전 실측(2026-12-13, [게이트 3](gates/gate3-inference.md), 6 vCPU):

| 설정 | Asterinas | 리눅스 |
|---|---|---|
| mmap (기본) | 8 GB 로드 중 SIGSEGV, 9 GB 통과(RSS 7.7 GB) | 6 GB 통과(2 vCPU, 7.7 tok/s), 8 GB에서 `MemAvailable` 4.4 GB |
| read | 10 GB 실패, 12 GB 통과(RSS 4.9 GB) | |
| direct | 8 GB SIGSEGV. 로그에 `falling back to buffered I/O due to Invalid argument` | |
| CPU_REPACK 버퍼 | 2976.75 MiB (`llmos.verbose=1` 로그) | 같음 |

추정: 3B에서 두 방법이 줄인 양(1.15~1.4 GB)은 재배열 버퍼(1.24 GiB)와 맞았다. 같은 관계면 7B는 9 GB에서 약 2.9 GB가 빠져 **6 GB 안팎**이 된다(추정, 미측정). 리눅스 mmap에서 잰 가장 작은 게스트(6 GB)와 같은 수준이다. 재측정은 호스트에 7 GB 이상 여유가 있을 때 `MODEL_IMG=<패딩된 7B 볼륨> MEM=6G … llmos.load=direct`와 `llmos.repack=0`으로 한다.

## 재현

```sh
scripts/build.sh initramfs
scripts/mkmodel-volume.sh                     # 0.5B, 패딩된 볼륨
# 같은 설정을 두 커널에서 (memlog 줄과 llama.cpp 버퍼 크기)
KERNEL=asterinas MEM=4G SMP=2 MODEL_IMG=build/model-3b.raw scripts/boot-test.sh m3-a 300 "LLMOS selftest done" llmos.selftest=1 llmos.memlog=500 llmos.verbose=1
KERNEL=linux     MEM=4G SMP=2 MODEL_IMG=build/model-3b.raw scripts/boot-test.sh m3-l 300 "LLMOS selftest done" llmos.selftest=1 llmos.memlog=500 llmos.verbose=1
grep -a "LLMOS mem\|REPACK\|falling back\|model_ready\|selftest done" build/logs/m3-a.log
# 줄이는 방법
... llmos.load=direct      # 패딩된 볼륨에서
... llmos.repack=0
```

Asterinas 쪽 버그로 보이는 것의 재현 조건은 [Asterinas upstream validation notes](asterinas-upstream-validation.md)의 "Memory: page cache, O_DIRECT, /proc" 절에 정리했다(업스트림에 이슈는 올리지 않았다).
