# 아래 층 후보 3: Nerves(x86_64)로 llm-os 띄우기

작성 2026-12-19. **기본 커널은 바꾸지 않았다.** 이 문서는 2026-12-19 주인 결정(아래 층 네 가지를 모두 해 보고 비교: 1 linux-min, 2 Asterinas, 3 Nerves, 4 Tyn)의 3번 결과다. 위 층(`app/`의 Elixir 앱, OpenAI 호환 API, llama.cpp NIF, 0.5B 모델)은 그대로 썼다.

표시 규칙은 [no-asterinas.md](no-asterinas.md)와 같다. **실측**은 이번에 돌려서 본 값, **추정**은 문서·소스만 보고 판단한 값, **미확인**은 확인하지 못한 것이다.

## 결론

- **된다(실측).** 공식 `nerves_system_x86_64` 1.35.5(리눅스 6.18.66, OTP 29) 위에 `app/`을 **한 줄도 바꾸지 않고** Nerves 펌웨어로 만들어 QEMU/KVM에서 부팅했다. llama.cpp NIF는 Nerves 툴체인(gcc 15.3, musl)으로 **소스 수정 없이** 빌드됐다. 0.5B 채팅은 15회 부팅 모두 정답이었다.
- **QEMU 시작 → 첫 토큰 중앙값 6.53초**(2 GB, 2 vCPU, 5회). 같은 시간대에 같은 장비에서 잰 linux-min은 3.99초, Asterinas는 6.30초였다. Nerves가 느린 2.5초는 llm-os가 아니라 그 앞, **디스크 부팅(SeaBIOS→GRUB→XZ 커널) 약 1.3초와 Nerves 사용자 공간(erlinit, BEAM 부팅, `nerves_pack`) 약 1.3초**다. llm-os 시작 → 첫 토큰은 셋 다 2.3초 안팎이다.
- **회수할 수 없는 메모리는 셋 중 가장 작다**: 0.5B 생성 중 250 MB(linux-min 307 MB, Asterinas 696 MB). 사용량은 743 MB로 비슷하다. 정상 속도 최저 게스트 메모리는 768 MB로 linux-min·Asterinas와 같고, 그 아래로는 리눅스처럼 느려지며 버틴다(384 MB까지 통과, 1회씩).
- 이미지는 `.fw` 하나 **40.0 MB**(커널 5.6 MB + 시스템 + BEAM 릴리스 + NIF 13.9 MB, A/B 업데이트 포함). linux-min(커널 3.15 MB + initramfs 16.0 MB)의 두 배 남짓이다.
- **Flutter 화면은 공식 시스템으로는 안 된다.** 커널에 `CONFIG_FB`, fbdev 에뮬레이션, `simpledrm`이 없어 `/dev/fb0`이 생기지 않는다(실측). 우리 Flutter 임베더(`flutter_fb`)는 fbdev 전용이다. 커스텀 Nerves 시스템(Buildroot 재빌드)이 필요하다.
- **VirtualBox(NucBoxG3, 3072 MB, 2 vCPU)에서도 된다(실측).** 공식 시스템에 있는 장치(virtio-scsi 디스크, virtio-net)로 바꿔 붙여야 한다. 그대로(2스레드)는 5회 중 2회 추론 중에 멈췄고, 커널 인자 `isolcpus=1` + `llmos.threads=1`(Asterinas `9009` 패치와 같은 배치, 커널 패치 없이)로 5/5 정상이었다. 그때 VM 시작 → `/healthz` 18.0초, 첫 토큰 25.4초, 생성 10 tok/s. → [6절](#6-virtualbox-nucboxg3)
- 실물 N100 드라이버(I226-V 랜 `igc`, AHCI, NVMe, `i915`, HDA)는 공식 시스템에 **하나도 없다**(실측, `/proc/config.gz`). 실물·Flutter 모두 커스텀 시스템이 전제다.

## 1. 무엇을 만들었나

| 부분 | 내용 |
|---|---|
| 시스템 | `nerves_system_x86_64` 1.35.5(공식, 사전 빌드 아티팩트). 리눅스 6.18.66, Erlang/OTP 29(ERTS 17.1.2), musl, GRUB(BIOS), squashfs 루트 + A/B 파티션 + ext4 `/root` |
| 툴체인 | `nerves_toolchain_x86_64_nerves_linux_musl` 15.3.1(gcc 15.3.0) |
| 호스트 도구 | [`nerves/Dockerfile`](../nerves/Dockerfile): Elixir 1.20.5 + OTP 29.1.3, fwup 1.15.0, Rust. `nerves` 1.15.2, `nerves_pack` 0.7.2 |
| 펌웨어 프로젝트 | [`nerves/llmos_fw`](../nerves/llmos_fw): `mix nerves.new`로 만든 뼈대 + `{:llmos, path: "../../app"}` |
| NIF | [`nerves/build-nif.sh`](../nerves/build-nif.sh): `native/llmos_nif` + llama.cpp(같은 커밋 `e73bdeb`) + `native/llama_shim`을 Nerves 툴체인으로 공유 객체(`llmos_nif.so`, 13.9 MB)로 빌드 |
| 측정 | [`scripts/nerves-boot-test.py`](../scripts/nerves-boot-test.py) |

### 위 층과 맞춘 방법 (app/ 수정 0)

llm-os 이미지에서는 `/init`(정적 C 프로그램)이 하는 일이 셋이다: 모델 볼륨 마운트, 커널 인자를 `KERNEL_CMDLINE`으로 넘기기, `beam.smp` 실행. Nerves에서는 `erlinit`이 BEAM을 띄우고 나머지 둘은 펌웨어 프로젝트의 작은 앱(`LlmosFw.Application`, 90줄)이 맡는다.

1. 모델 볼륨(`mkmodel-volume.sh`가 만든 ext2, 레이블 `llmos-models`)을 **장치 이름이 아니라 레이블로** 찾아 `/root/llmos-models`에 읽기 전용으로 마운트한다. 그래서 virtio(`vdb`)와 virtio-scsi·SATA(`sdb`)에서 같은 펌웨어가 돈다(둘 다 실측).
2. `/proc/cmdline` + `llmos.models_dir=…` + 빌드 때 정한 `LLMOS_CMDLINE`을 `KERNEL_CMDLINE`으로 둔다. 앱의 `LlmOs.Cmdline`이 원래 읽는 곳이다.
3. 그 다음 `:llmos`를 시작한다. 릴리스에는 `llmos: :load`로만 넣어 Nerves가 먼저 띄우지 않게 했다.

NIF는 `app/lib/llmos/native.ex`의 `:erlang.load_nif(~c"llmos_nif", 0)`을 그대로 쓴다. llm-os 이미지에서 이 이름은 정적 NIF 표를 찾는 이름표일 뿐이지만, Nerves의 `beam.smp`는 동적 링크라 같은 호출이 `dlopen("llmos_nif.so")`가 되고 기본 라이브러리 경로를 찾는다. 그래서 `.so`를 `rootfs_overlay/usr/lib/`에 두기만 하면 됐다. 부팅 로그: `LLMOS nif loaded add(40,2)=42 echo=ok llama=true avx2=true threads=2`.

네트워크는 Nerves 기본(`nerves_pack`의 VintageNet, eth0 DHCP)을 그대로 썼다. `nerves_pack`에는 SSH(키 없음)·mDNS도 같이 뜬다.

### 막힌 곳과 푼 방법

| 지점 | 무슨 일 | 결과 |
|---|---|---|
| OTP 버전 | 시스템 1.35.5는 OTP 29. 호스트 OTP 28로는 `mix firmware`가 "Major version mismatch"로 거부 | 호스트 이미지를 OTP 29로. 위 층(OTP 29.1.1로 빌드하던 앱)과 같은 메이저 |
| llama.cpp를 Nerves 툴체인으로 | `cmake`에 `CMAKE_C(XX)_COMPILER`·`CMAKE_SYSROOT`만 주면 **그대로 빌드**(gcc 15, AVX2/FMA/F16C/BMI2, OpenMP 끔) | 막힘 없음 |
| Rust NIF를 `.so`로 | `Cargo.toml`은 `staticlib`. `cargo rustc --crate-type cdylib`로 바꾸고 `-C target-feature=-crt-static`, 링커는 Nerves gcc, llama.cpp 정적 라이브러리 + `-lstdc++`(시스템에 `libstdc++.so.6` 있음) | 됨. `--no-undefined`를 줬더니 `enif_*`(로드 때 `beam.smp`가 채움)가 미해결로 실패해 뺐다. rustler는 `nif_init`과 `llmos_nif_nif_init` 둘 다 내보낸다 |
| 앱 시작 | 펌웨어 앱에서 실행 중에 `Mix.target()`을 불러 죽음(타깃에는 Mix가 없다) | 컴파일 때 값으로 바꿈(내 실수) |

## 2. 실측: linux-builder, QEMU/KVM, 0.5B

### 환경

- 호스트: linux-builder(Ryzen 5 7600, RAM 30 GB 공유, 다른 워커와 같이 씀), KVM, QEMU(`llmos-qemu` 컨테이너), SeaBIOS. 측정 중 load average 11~16, 호스트 `MemAvailable` 4~7 GB. 게스트는 하나씩 띄우고 끝나면 내렸다.
- 모델: Qwen2.5-0.5B-Instruct Q4_K_M, 4096 패딩한 ext2 볼륨(`model.raw`, 1·2번 비교와 같은 파일), 기본 로드(mmap, 재배열 켬).
- Nerves: `disk.img`(fwup으로 쓴 823 MB raw)를 virtio-blk로, `snapshot=on`. 첫 부팅에서 `/root`를 포맷해 둔 상태에서 시작한다. 모델 볼륨은 두 번째 virtio-blk(읽기 전용). 펌웨어는 `LLMOS_CMDLINE="llmos.selftest=1 llmos.memlog=500"`로 빌드.
- 기준선: 같은 시간대에 같은 장비에서 [`kernel-compare.sh`](../scripts/kernel-compare.sh)로 linux-min(`vmlinuz-min` 6.18.68)과 Asterinas(`ec5bb9e` + 패치)를 5회씩. initramfs는 no-asterinas.md와 같은 15,991,808 B 파일. 이 둘은 `-kernel`/`-initrd`로 부팅하므로 **디스크에서 커널을 읽는 단계가 없다**. Nerves는 실제 배포처럼 디스크의 GRUB으로 부팅한다.
- 시각은 모두 **QEMU 시작부터 호스트 초**, 해당 줄이 시리얼에 나온 때다. `/healthz`는 호스트에서 0.1초 간격으로 물었다. 첫 토큰은 부팅 직후 selftest(41토큰 프롬프트)의 `LLMOS first_token`. 메모리는 `selftest done` 직전 `LLMOS mem` 줄의 사용량(`MemTotal−MemFree`)과 회수 불가(`MemTotal−MemAvailable`). 정답 여부는 selftest 뒤 "What is the capital of France? Answer with one word."(temperature 0)에 `Paris`가 있는가.

### 세 후보 비교 (2 GB, 2 vCPU, 5회 중앙값)

| | 커널 시작 → `/init` | **첫 토큰** (범위) | 사용량 / **회수 불가** | 호스트 QEMU RSS | 정답 |
|---|---:|---:|---:|---:|---|
| 3. **Nerves** | 2.75 s (`Run /sbin/init`) | **6.53 s** (6.08~6.69) | 743 / **250 MB** | 825 MB | 5/5 |
| 1. linux-min | 1.65 s | **3.99 s** (3.72~5.42) | 715 / 307 MB | 813 MB | (selftest 5/5 통과) |
| 2. Asterinas | 1.33 s | **6.30 s** (5.97~8.39) | 696 / 696 MB | 758 MB | (selftest 5/5 통과) |

linux-min·Asterinas의 정답 칸은 selftest 생성이 끝났다는 뜻이다. `kernel-compare.sh`는 채팅 질문을 하지 않는다.

### Nerves 단계별 (2 GB 5회, 3072 MB 5회 중앙값)

| 단계(QEMU 시작부터) | 2 GB | 3072 MB |
|---|---:|---:|
| GRUB "Booting partition A" | 0.54 s | 0.61 s |
| 커널 `Run /sbin/init` | 2.75 s | 2.86 s |
| `[llmos_fw]` (Nerves 앱 다 뜸, llm-os 시작 직전) | 4.20 s | 4.05 s |
| `LLMOS listening` | 4.45 s | 4.33 s |
| **`/healthz` 200**(호스트에서) | **4.89 s** | **4.78 s** |
| `LLMOS model_ready` | 6.20 s | 5.78 s |
| **첫 토큰**(selftest) | **6.53 s** | **6.06 s** |
| 채팅 첫 토큰(selftest 뒤 바로) | 7.47 s | 6.88 s |
| 모델 로드 `load_ms` | 1666~1900 ms | 1348~1560 ms |
| 생성 속도 | 38.4~44.3 tok/s | 40.5~49.1 tok/s |
| 사용량 / 회수 불가 | 743 / 250 MB | 742 / 262 MB |
| 호스트 QEMU RSS | 825 MB | 938 MB |
| 정답(`Paris`) | 5/5 | 5/5 |

읽는 법:

- GRUB에서 커널 첫 줄(`Linux version`)까지 약 1초다(3072 MB 3번째 부팅: 0.47 → 1.55 s). GRUB이 FAT/squashfs에서 XZ 압축 커널 5.6 MB를 읽고 푸는 시간이다. linux-min 비교는 QEMU가 커널을 메모리에 바로 넣어 이 단계가 없다. 실물·VirtualBox에서는 linux-min도 부트로더를 거치므로 이 차이는 줄어든다(추정).
- `/sbin/init`에서 `[llmos_fw]`까지 1.2~1.4초는 Nerves 사용자 공간이다: `erlinit`, `/root` 마운트, BEAM 부팅, `shoehorn`이 `nerves_runtime`·`nerves_pack`(VintageNet, SSH, mDNS, 시간 동기)을 먼저 띄운다. llm-os 이미지의 `/init`은 이 일을 거의 하지 않는다. `nerves_pack`을 빼고 필요한 것만 남기면 줄일 수 있다(추정, 재지 않음).
- **llm-os 자체 시간은 같다.** `[llmos_fw]` → 첫 토큰 2.33초, linux-min `/init` → 첫 토큰 2.34초.
- **회수 불가가 linux-min보다 57 MB 작다.** linux-min은 initramfs를 RAM(tmpfs)에 풀어 두고, Nerves는 루트가 디스크의 squashfs라 그 페이지를 회수할 수 있기 때문으로 보인다(추정, 따로 재지 않음).

### 최저 게스트 메모리 (각 1회, 2 vCPU)

| 게스트 | 결과 | selftest 생성 | 사용량 / 회수 불가 | 첫 토큰 |
|---|---|---:|---:|---:|
| 1024 MB | 통과, 정답 | 44.5 tok/s | 742 / 239 MB | 5.54 s |
| 768 MB | 통과, 정답 | 47.4 tok/s | 723 / 225 MB | 5.30 s |
| 640 MB | 통과, 정답 | 35.3 tok/s | 594 / 220 MB | 5.72 s |
| 512 MB | 통과, 정답 | **3.3 tok/s** | 478 / 219 MB | 6.08 s |
| 448 MB | 통과, 정답 | 3.1 tok/s | 407 / 227 MB | 6.15 s |
| 384 MB | 통과, 정답 | 2.7 tok/s | 345 / 223 MB | 6.44 s |

정상 속도 최저치는 768 MB로 1·2번과 같다. 그 아래에서는 linux-min처럼 가중치 페이지를 내보냈다 다시 읽으며 느리게 버틴다(no-asterinas.md: linux-min 640 MB 3.1 tok/s, Asterinas 640 MB SIGSEGV). 640 MB에서 Nerves가 35 tok/s로 덜 느려진 것은 회수 불가가 작은 것과 맞지만 1회 측정이라 단정하지 않는다.

## 3. 이미지 크기

| | 크기(실측) |
|---|---:|
| `llmos_fw.fw`(배포 단위, zip) | **40,001,589 B** |
| 그 안의 `rootfs.img`(squashfs: 커널 + 시스템 + 릴리스 + NIF) | 40,038,400 B |
| 공식 시스템만의 `rootfs.squashfs` / `bzImage` | 22,609,920 B / 5,555,200 B |
| `llmos_nif.so`(strip) | 13,913,448 B |
| BEAM 릴리스(압축 전, ERTS 포함 앱 50개) | 78 MB |
| 디스크 이미지(fwup `complete`, 부트 + 루트 A/B 각 256 MiB + `/root` 256 MiB) | 823 MB(희소 파일) |
| 비교: linux-min 커널 + initramfs | 3.15 + 16.0 MB |
| 비교: Asterinas 커널 + initramfs | 6.08 + 16.0 MB |

Nerves 쪽이 큰 것은 시스템(BusyBox, 동적 musl·libstdc++, Erlang 전체), 동적 NIF에 같이 들어간 llama.cpp, `nerves_pack`의 의존성 때문이다. 대신 A/B 펌웨어 업데이트(`fwup`, SSH 업로드), 하트비트 감시(`heart`), 커널 워치독(`softdog`)이 따라온다.

## 4. Flutter 화면

**공식 `nerves_system_x86_64`로는 띄울 수 없다(실측).** QEMU `-vga virtio`로 부팅해 확인했다.

- `/dev/dri/card0`, `/dev/dri/renderD128`(virtio-gpu DRM)는 있다. **`/dev/fb0`은 없다.**
- `/proc/config.gz`: `# CONFIG_FB is not set`, `# CONFIG_DRM_FBDEV_EMULATION is not set`, `# CONFIG_DRM_SIMPLEDRM is not set`, `# CONFIG_DRM_BOCHS is not set`, `# CONFIG_DRM_I915 is not set`, `# CONFIG_DRM_VMWGFX is not set`. 있는 그래픽 드라이버는 `CONFIG_DRM_VIRTIO_GPU=y` 하나다.
- 우리 Flutter 임베더 `native/flutter_fb`는 fbdev(`/dev/fb0`)에만 그린다. 앱의 `LlmOs.Display`는 프레임버퍼가 없으면 Flutter를 띄우지 않는다. 그래서 이번 펌웨어에는 Flutter 번들을 넣지 않았다.

되게 하는 길(모두 추정, 해 보지 않음):

1. **커스텀 Nerves 시스템**: `nerves_system_x86_64`를 복제해 커널 설정에 `CONFIG_FB`, `CONFIG_DRM_FBDEV_EMULATION`, `CONFIG_DRM_SIMPLEDRM`(실물·VirtualBox의 펌웨어 프레임버퍼), 필요하면 `DRM_VMWGFX`·`DRM_I915`를 켜고 Buildroot로 다시 빌드한다. 시스템 빌드는 처음 한 번 수십 분~몇 시간이 걸린다(Nerves 문서 기준, 이 장비에서 재지 않음).
2. **DRM dumb buffer 임베더**: PR #33이 남은 일로 둔 방향. virtio-gpu에도 dumb buffer는 있으므로 공식 시스템 그대로 QEMU에서는 그릴 수 있다. 다만 실물에서는 결국 드라이버(1번)가 필요하다.
3. Flutter 엔진 번들이 glibc 로더를 같이 싣고 다니는 구조라 musl인 Nerves 루트에서도 돌 것으로 보이지만 미확인이다.

## 5. 장치 지원 (공식 시스템, `/proc/config.gz` 실측)

| 장치 | 있음 | 없음 |
|---|---|---|
| 디스크 | virtio-blk, virtio-scsi, USB 저장장치, `sd` | **AHCI(SATA), NVMe**, `ata_piix` |
| 랜 | virtio-net | **e1000, e1000e, I226-V(`igc`), r8169** |
| 그래픽 | virtio-gpu(DRM), VGA 텍스트 콘솔 | fbdev, simpledrm, bochs, vmwgfx, i915 |
| 입력 | evdev, AT 키보드, USB HID, xHCI | |
| 소리 | ALSA 코어 | HDA(`snd_hda_intel`) |

`CONFIG_MODULES=y`이고 `/lib/modules/6.18.66`이 있지만 이번에 필요한 드라이버 모듈이 들어 있는지는 확인하지 않았다. QEMU에서 virtio-scsi로 루트·모델 디스크를 붙여도(`sda`/`sdb`) 그대로 부팅해 첫 토큰까지 갔다(실측, 3072 MB).

## 6. VirtualBox (NucBoxG3)

NucBoxG3(Intel N100, Windows, VirtualBox 7.2.22, Hyper-V NEM 위)에서 기준 구성과 같은 크기로 실제로 부팅했다. 장치만 Nerves 공식 시스템에 있는 것으로 골랐다.

| 설정 | 값 |
|---|---|
| 메모리 / CPU | 3072 MB / 2 vCPU, ICH9, BIOS |
| 디스크 | **VirtIO(virtio-scsi) 컨트롤러**에 펌웨어 디스크(`fwup` raw → `VBoxManage convertfromraw` VDI)와 모델 볼륨 |
| 랜 | NAT, **virtio-net**, `127.0.0.1:18181 → 8080` |
| 시리얼 | 파일 |

기준 VM의 SATA(AHCI)·NVMe는 공식 시스템에 드라이버가 없어 쓸 수 없다. VirtualBox BIOS가 virtio-scsi 디스크에서 GRUB을 바로 부팅했다(실측).

결과 (부팅 시각은 `VBoxManage startvm`을 부른 때부터 Windows 쪽 초, 0.1초 간격으로 시리얼 파일과 `/healthz`를 봤다):

| 구성 | 부팅 | 결과 | 커널 `/sbin/init` | `/healthz` | 모델 준비 | **첫 토큰** | 생성 | 채팅(`Paris`) |
|---|---:|---|---:|---:|---:|---:|---:|---|
| A. 공식 그대로, 2스레드 | 5 | **2회 정지** | 15.2~15.8 s | 18.3~19.1 s | 22.3~23.1 s | 23.2~29.1 s(잰 3회) | 21.8~22.3 tok/s | 답한 3회 모두 정답 |
| B. `isolcpus=1` + `llmos.threads=1` | 5 | **5/5 정상** | 15.16 s | **18.00 s** | 23.55 s | **25.41 s** (25.34~26.33) | 9.9~10.9 tok/s | 5/5 정답, 0.95 s |

(B는 중앙값. 사용량 / 회수 불가는 둘 다 738~744 / 255~261 MB로 QEMU와 같다.)

- **A의 정지**: 한 번은 모델 준비 직후 시리얼 출력(0.5초마다 찍는 `LLMOS mem`까지)이 멈췄고, 한 번은 selftest는 끝났지만 이어진 채팅 요청이 60~120초 안에 답하지 않았다. 두 번째 경우는 그 뒤 게스트가 스스로 다시 부팅돼(시리얼에 두 번째 부팅이 이어서 찍힘) 다시 뜬 쪽은 채팅에 1.0초 만에 `Paris`로 답했다. Nerves 커널의 `softdog`(60초, `nowayout`)이나 BEAM `heart`(30초)가 재부팅시킨 것으로 보인다(추정, 어느 쪽인지 가리지 않았다).
- **원인은 Asterinas가 [virtualbox.md](virtualbox.md) "Threads and vCPUs" 2번으로 기록한 VirtualBox(Hyper-V NEM) 현상과 같다고 본다(추정).** VirtualBox가 게스트 타이머를 마지막 vCPU의 호스트 스레드에서 돌리는데, ggml이 그 vCPU에서 `PAUSE`로 기다리며 돌면 VM exit가 없어 모든 타이머가 멈춘다. Asterinas는 커널 패치 `9009`(`spare_cpu=last`)로 그 vCPU를 비웠다. 리눅스에는 같은 일을 하는 커널 인자 `isolcpus=1`(2 vCPU에서 마지막 CPU)이 이미 있어 **커널 패치 없이** B로 같은 배치를 만들었다. Nerves의 GRUB 설정은 시스템 이미지에 있지만, 펌웨어 프로젝트가 `fwup.conf`를 바꿀 수 있어 시스템을 다시 빌드하지 않고 넣었다(`LLMOS_KARGS`, `nerves/run.sh`).
- B는 추론 스레드가 하나라 생성이 A의 절반(10 tok/s)이다. 기준 VM(Asterinas, `-Threads 1`, 2 vCPU)과 같은 배치다.
- 시작 → `/sbin/init` 15초 가운데 `startvm`이 돌아오기까지 6.3초, 그 뒤 BIOS·GRUB·커널이 약 9초다. VirtualBox BIOS는 시리얼로 GRUB 메시지를 내보내지 않아 더 나누지 못했다. QEMU(SeaBIOS)의 2.8초보다 훨씬 길다. virtio-scsi 디스크를 BIOS로 읽는 속도 때문으로 보인다(추정).
- 비교로, Asterinas 기준 VM은 "`/healthz` 200 약 24초, 모델 로드 약 11초"(virtualbox.md, 3 vCPU·2스레드, 측정 조건 다름)다. Nerves B는 `/healthz` 18.0초, 모델 로드(`load_ms`) 6.0~6.2초였다.

VM `llmos-nerves-vbox`는 꺼 둔 채로 NucBoxG3에 남겨 두었다(`%USERPROFILE%\llmos-nerves-vbox`, 디스크 VDI·로그 포함). 다른 VM은 건드리지 않았다. 스크립트는 [`nerves/virtualbox.ps1`](../nerves/virtualbox.ps1).

## 7. 다른 후보와 놓고 보면

| 기준 | 1. linux-min | 2. Asterinas | 3. Nerves |
|---|---|---|---|
| 위 층 수정 | 0 | 0 | **0**(펌웨어 프로젝트·NIF 빌드 스크립트만 추가) |
| NIF 방식 | 정적 링크(`beam.smp`) | 정적 링크 | 동적 `.so`(`dlopen`) |
| 첫 토큰, 0.5B, QEMU/KVM, 같은 시간대 | **3.99 s** | 6.30 s | 6.53 s |
| `/healthz` | 미측정(`kernel-compare.sh`) | 미측정 | 4.89 s |
| 회수 불가, 0.5B | 307 MB | 696 MB | **250 MB** |
| 이미지 | **19.2 MB** | 22.1 MB | 40.0 MB |
| Flutter | fbdev로 됨, 패치 0 | 됨, 커널 패치 2개 | **안 됨**(공식 시스템에 fbdev 없음, 커스텀 시스템 필요) |
| VirtualBox | 미확인(no-asterinas.md 작성 시) | 됨(패치 9개) | 됨. virtio-scsi·virtio-net으로, `isolcpus=1` + 1스레드에서 5/5(6절) |
| N100 실물 드라이버 | 설정에 넣음 | 없음 | 없음(커스텀 시스템이면 메인라인 그대로 켤 수 있음, 추정) |
| 업데이트·감시 | 없음 | 없음 | **A/B `fwup`, `heart`, `softdog` 기본** |
| 유지보수 | 커널 설정 1개 | 고정 커밋 + 패치 다수 | 공식 시스템 버전만 따라가면 됨. 커스텀 시스템을 만들면 Buildroot 트리를 우리가 관리 |

정리하면 Nerves는 "리눅스 + BEAM을 펌웨어 단위로 관리"하는 틀로서 가치가 있다(A/B 업데이트, 워치독, 사전 빌드 시스템). 하지만 llm-os의 지금 목표인 **Flutter 화면과 N100 실물**에는 공식 시스템이 맞지 않아 커스텀 시스템이 필요하고, 그렇게 되면 linux-min의 커널 설정 하나보다 관리할 것이 훨씬 많다(추정). 부팅 시간도 Nerves 사용자 공간 1.3초만큼 linux-min보다 늦다.

## 재현

linux-builder(x86-64 리눅스, Docker, KVM)에서:

```sh
nerves/run.sh image          # 호스트 도구 이미지 (Elixir 1.20 + OTP 29, fwup, Rust)
nerves/run.sh nif            # llama.cpp + Rust NIF, Nerves 툴체인 -> rootfs_overlay/usr/lib/llmos_nif.so
nerves/run.sh firmware       # mix firmware (LLMOS_CMDLINE 기본 "llmos.selftest=1 llmos.memlog=500")
nerves/run.sh disk           # build/nerves/disk.img, 첫 부팅으로 /root 포맷
scripts/mkmodel-volume.sh    # build/model.raw (0.5B)
python3 scripts/nerves-boot-test.py build/nerves/disk.img 5            # 2 GB (기본 MEM=2G)
MEM=3072M python3 scripts/nerves-boot-test.py build/nerves/disk.img 5  # VirtualBox 크기
# 기준선 (같은 시간대)
DISK=virtio MEM=2G SMP=2 scripts/kernel-compare.sh linux-min 5
MEM=2G SMP=2 scripts/kernel-compare.sh asterinas 5
```

VirtualBox용(6절 B):

```sh
LLMOS_KARGS="isolcpus=1" LLMOS_CMDLINE="llmos.selftest=1 llmos.memlog=500 llmos.threads=1" nerves/run.sh firmware
# fwup으로 raw 디스크를 만든 뒤(nerves/run.sh disk), Windows에서:
#   nerves/virtualbox.ps1 -Boots 5 -Disk nerves-disk-iso   (디스크 .img와 model.raw를 같은 폴더에)
```

Nerves 아티팩트(시스템·툴체인, 약 400 MB)와 Hex 캐시는 저장소의 `.home/`에 받는다(`.gitignore`). 측정 로그는 `build/logs/nerves-*.log`.
