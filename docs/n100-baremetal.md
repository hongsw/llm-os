# Intel N100 실물 USB 부팅 (NucBox G3)

목표: 가상머신 없이 NucBox G3(Intel N100)를 USB로 부팅해 llm-os를 키오스크로 쓰는 것. 이 문서는 1단계(실물 없이 할 수 있는 것)의 결과와 2단계(실물 부팅) 준비다. **2단계는 아직 하지 않았다.** 재부팅·USB 쓰기·펌웨어 설정 변경은 주인 승인 뒤에 한다.

각 항목에 **확인**(이번에 실행해서 본 것)과 **추정**(코드나 문서만 보고 판단한 것, 실물에서 확인해야 함)을 표시한다.

## 요약

| 장치 | Asterinas 지원(고정 `ec5bb9e` + 패치, 최신 main `5fecf53`) | 실물에서 쓰려면 |
|---|---|---|
| 부팅(UEFI, USB) | GRUB EFI → Multiboot2로 커널 진입. QEMU+OVMF에서 USB 장치로 부팅 **확인** | NucBox G3는 Secure Boot가 이미 꺼져 있고 BitLocker도 꺼져 있다(**확인**). 펌웨어 설정을 바꿀 필요 없이 일회성 부팅 메뉴에서 USB를 고르면 된다. 아래 [Secure Boot와 BitLocker](#secure-boot와-bitlocker) |
| 화면 | 펌웨어(GOP) 프레임버퍼 + 콘솔 미러(`9006`). QEMU+OVMF 화면 **확인** | 실물 GOP 해상도에서 되는지 **추정**(될 것) |
| 유선 랜(Intel I226-V, `8086:125C`) | **없음.** 네트워크 드라이버는 virtio-net과 ENA(AWS, 업스트림 패치)뿐. 최신 main도 같다 | `igc` 계열 드라이버를 새로 써야 함. 2~3주 추정 |
| Wi-Fi | 장치 자체가 없다(**확인**) | 해당 없음. 키오스크는 유선으로 |
| USB 키보드·터치(xHCI `8086:54ED`, `8086:464E`) | **없음.** xHCI·USB 코어·HID 모두 없다. 입력은 i8042(PS/2)와 virtio-input뿐 | xHCI + USB HID 드라이버. 3~6주 추정. 지금 붙은 입력은 Logitech 무선 수신기(키보드+터치패드) 하나이고 터치스크린은 없다(**확인**). 펌웨어의 USB 레거시(i8042 흉내)로 키보드가 될 가능성은 있음(**추정**, 실물 확인) |
| USB 저장장치 | **없음** | 그래서 모델을 initramfs에 넣는다(아래) |
| 오디오(HDA `8086:54C8` + HDMI/DP 코덱, USB 오디오) | **없음.** HDA 컨트롤러·코덱·USB 오디오 드라이버 없음 | 아날로그 코덱이 없어 HDA 경로는 모니터 스피커(HDMI/DP 오디오)뿐이다(**확인**). 지금 쓰는 스피커·마이크는 USB 오디오 장치다. 어느 쪽이든 2~4주 추정, USB 오디오는 xHCI가 먼저 |
| NVMe(내장 SSD, BIWIN AP443 512GB) | 있음 | **쓰지 않는다.** 내장 SSD는 Windows다 |

결론: **지금 상태로 실물에서 되는 것은 부팅, 화면, 0.5B 내장 추론까지다.** 랜 드라이버가 없어서 게이트웨이 모드도, 다른 기계에서 `/healthz`로 재는 것도, 채팅 페이지도 안 된다. USB 입력이 없어서 화면 앞의 사람도 입력할 수 없다. 실물에서 볼 수 있는 것은 화면에 찍히는 부팅 로그와 selftest(부팅 직후 한 번 생성) 결과다. 키오스크로 쓰려면 최소 **실물 랜 드라이버**와 **xHCI + USB HID**가 필요하다.

## 1. NucBox G3 장치 목록

2026-12-19 07:55(KST)에 DureClaw `builder@ci-win`(NucBoxG3)에서 PowerShell로 읽기만 해서 모았다(태스크 `n100-inv-1`, `n100-inv-2`, `n100-inv-3`). 데몬은 관리자 권한이 없다(`IsInRole(Administrator)` False). 그래서 `Confirm-SecureBootUEFI`, `manage-bde -status`, `Get-Tpm`은 "접근 거부"였고, 같은 정보를 관리자 없이 읽히는 곳(레지스트리, 셸 속성, `tpmtool`)에서 다시 읽었다. 아래는 모두 **확인**이다.

| 항목 | 값 | 어디서 읽었나 |
|---|---|---|
| 모델, 펌웨어 | GMKtec NucBox G3, AMI BIOS `GMK_G3`(2024-10-10) | `Win32_ComputerSystem`, `Win32_BIOS` |
| CPU, RAM | Intel N100 4코어 4스레드, 16,906,801,152바이트(15.7 GiB) | `Win32_Processor`, `Win32_ComputerSystem` |
| 부팅 모드 | UEFI | `$env:firmware_type` |
| Secure Boot | **꺼짐** | `HKLM\SYSTEM\CurrentControlSet\Control\SecureBoot\State` `UEFISecureBootEnabled=0` |
| BitLocker(C:) | **꺼짐** | 셸 속성 `System.Volume.BitLockerProtection=2`(2 = 꺼짐) |
| TPM | TPM 2.0, Intel(펌웨어 TPM), 초기화됨. `Bitlocker PCR7 Binding State: Binding Not Possible` | `tpmtool getdeviceinformation`, PnP `ACPI\MSFT0101` |
| 유선 랜 | Intel Ethernet Controller I226-V, `PCI\VEN_8086&DEV_125C`, 1 Gbps 링크 연결됨. 하나뿐 | `Get-NetAdapter`, `Get-PnpDevice` |
| Wi-Fi, 블루투스 | 장치 없음. 소프트웨어 `Bluetooth` 라디오 항목만 상태 Unknown으로 남아 있음 | `Get-PnpDevice` |
| GPU | Intel UHD Graphics, `8086:46D1`. Windows에서 1920x1080 | `Win32_VideoController` |
| 모니터 | LG HDR WFHD(`GSM7714`) | `WmiMonitorID` |
| 오디오 | HDA 컨트롤러 `8086:54C8`, 코덱은 HDMI/DP 디스플레이 오디오(`HDAUDIO …VEN_8086&DEV_281C`)뿐. USB 오디오+HID 장치 `0573:1573`(스피커·마이크) | `Get-PnpDevice`, `Win32_SoundDevice` |
| USB 컨트롤러 | xHCI 두 개: `8086:54ED`(PCH, USB 3.1), `8086:464E`(CPU 쪽 Type-C, USB 3.2) | `Get-PnpDevice` |
| 입력 | Logitech 무선 수신기 `046D:C548`(키보드, 마우스, 터치패드). 터치스크린 없음. ACPI `INTC1070`(Intel HID 이벤트 필터, 전원 등 버튼) | `Get-PnpDevice` |
| 저장장치 | 디스크 0: BIWIN AP443 512GB SSD, NVMe(`1DEE:5216`), GPT, 부팅·시스템 디스크. SATA AHCI 컨트롤러(`8086:54D3`)는 있지만 붙은 디스크 없음. USB 메모리 없음 | `Get-Disk`, `Get-PnpDevice` |
| 그 밖 | Hyper-V(WSL), VirtualBox Host-Only 어댑터, Tailscale | `Get-NetAdapter` |

부팅 이미지 쪽에서도 장치를 볼 수 있다. ENA 드라이버(업스트림 패치 `0005`)는 자기가 차지하지 못한 PCI 장치를 `ena:   00:1f.3 8086:2930 class 0c/05/00`처럼 전부 찍는다. 이 줄이 화면에 미러되므로, 실물 첫 부팅 사진에서 실물 랜·xHCI·HDA의 PCI ID를 그대로 읽을 수 있다.

## 2. Asterinas 지원 대조

대조한 소스:

- 고정 버전: `ASTERINAS_REF ?= ec5bb9e`(`upstream/elixir_unikernel/Makefile`), `ec5bb9ed` 2026-10-10. linux-builder의 패치 적용된 빌드 트리(`build/asterinas-src`)에서 `kernel/core/comps`, `kernel/comps`, 드라이버 이름으로 검색했다.
- 최신: GitHub `asterinas/asterinas` main `5fecf539`(2026-12-18). 파일 트리에서 같은 검색.

| | 고정 `ec5bb9e` + 패치 | 최신 main `5fecf53` |
|---|---|---|
| 드라이버 컴포넌트 | block, console, device, ena(업스트림 패치), framebuffer, input, network, nvme, pci, virtio, i8042, simpledrm, drm, uart 외 | 같음(ena 없음) |
| 네트워크 | virtio-net, ENA | virtio-net |
| USB(xHCI, HID, 저장장치) | 없음 | 없음 |
| SATA(AHCI) | 없음 | 없음 |
| 오디오(HDA) | 없음 | 없음 |
| GPU | GOP/Multiboot2 프레임버퍼, simpledrm | 같음 |
| 입력 | i8042(PS/2), virtio-input | 같음 |
| x86 부팅 | Multiboot, Multiboot2, Linux boot protocol, PVH. `linux-bzimage` EFI 스텁(`amd64_efi`)이 있음 | 같음 |

최신 main으로 올려도 이 문서의 문제는 하나도 풀리지 않는다(**확인**: 트리 검색). 버전을 올릴 이유는 아니다.

### 필요한 작업량(추정)

기준으로 삼을 수 있는 것은 업스트림 ENA 드라이버다. 관리 큐, MSI-X 하나, Tx/Rx 큐 한 쌍으로 시작한 패치 `0005`가 1,671줄, 멀티큐·오프로드·리셋을 더한 `0009`가 1,728줄(diff 기준)이다.

| 작업 | 규모 추정 | 기간 추정 | 개발 환경 |
|---|---|---|---|
| 실물 랜(Intel I226-V, Linux의 `igc`에 해당) | 1.5k~2.5k줄. 큐 한 쌍, MSI-X 또는 INTx, PHY 링크 대기 | 2~3주 | QEMU에 같은 칩 에뮬레이션이 없다(`igb`, `e1000e`, `rtl8139`만). **실물이 있어야 개발할 수 있다**. 실물 디버깅은 화면 로그뿐이라 더 느리다 |
| xHCI + USB 코어 + HID 키보드(부트 프로토콜) | 3k~5k줄 | 3~6주 | QEMU `qemu-xhci` + `usb-kbd`로 먼저 개발 가능 |
| HID 터치(멀티터치 리포트 디스크립터 파싱) | +1k줄 | +1~2주 | QEMU `usb-tablet`(절대 좌표) 일부 |
| USB 저장장치(BOT/SCSI) | +1k줄 | +1주 | QEMU `usb-storage`. 있으면 모델을 USB 파티션에 둘 수 있다 |
| HDA 오디오(컨트롤러 + 실제 코덱 + 출력 경로) | 2k~3k줄 | 2~4주 | QEMU `intel-hda` + `hda-duplex`로 컨트롤러까지. 코덱은 실물 |

## 3. UEFI USB 이미지

### 정한 것

- **형식: 하이브리드 ISO 하나.** `grub-mkrescue`로 `x86_64-efi`와 `i386-pc`를 함께 넣는다. 같은 파일이 UEFI와 레거시 BIOS에서 부팅되고, USB에 그대로 쓰거나(dd, Rufus "DD 이미지") 광학 디스크로 붙일 수 있다. 커널은 지금처럼 Multiboot2 ELF를 GRUB이 올린다. EFI 스텁(`linux-bzimage`) 경로는 OSDK 빌드 방식을 바꿔야 해서 쓰지 않았다.
- **모델: 같은 USB, initramfs 안.** 별도 파티션은 안 된다. Asterinas에 USB 저장장치 드라이버가 없어서, 커널이 뜬 뒤에는 부팅한 USB를 읽을 수 없다. GRUB이 펌웨어 드라이버로 커널과 initramfs를 메모리에 올리는 것이 유일한 경로다. 그래서 0.5B GGUF(398 MB)를 initramfs의 `/models`에 넣고 `llmos.models_dir=/models`로 가리킨다. 내장 NVMe는 Windows이므로 쓰지 않는다.
- **기존 경로는 그대로.** `scripts/run-virtualbox.ps1`의 BIOS `boot.iso`, `scripts/run.sh`의 QEMU `-kernel` 경로는 바꾸지 않았다. 새 스크립트만 추가했다.

### 스크립트

| 파일 | 하는 일 |
|---|---|
| `scripts/mkusb.sh [out.iso]` | 커널 ELF(`e_machine` 보정) + initramfs(+모델)로 하이브리드 ISO를 만든다. Docker(alpine)만 필요 |
| `scripts/run-usb.sh [image]` | QEMU에서 이미지를 xHCI 위의 `usb-storage`로 붙이고 펌웨어가 고르게 해서 부팅한다(`-kernel` 없음). `FIRMWARE=uefi`(OVMF, 기본) 또는 `bios` |
| `scripts/usb-boot-test.py [image] [n]` | 위 부팅을 n번 하며 호스트에서 `/healthz`를 100 ms마다 폴링하고 첫 토큰까지 잰다 |

GRUB 메뉴(기본 5초 뒤 0번):

| 번호 | 항목 | 커널 인자(공통 `console=ttyS0 ip=dhcp uniapp.mode=app uniapp.data=off` 외) |
|---|---|---|
| 0 | built-in(0.5B) | `llmos.models_dir=/models llmos.threads=$THREADS` |
| 1 | built-in, selftest on screen | 위 + `llmos.selftest=1 llmos.selftest_tokens=32` |
| 2 | gateway → `$UPSTREAM` | `llmos.upstream=… llmos.upstream_model=…` |
| 3 | gateway, selftest on screen | 위 + `llmos.selftest=1` |
| 4 | diagnostics(linux-min 커널일 때만) | 위 + `ignore_loglevel llmos.ui=off llmos.console=off llmos.hwinfo=1 llmos.selftest=1`. 커널 메시지와 `LLMOS hw_*` 장치 목록이 화면에 남는다 |
| 5 (linux-min) / 4 | Firmware setup | UEFI 설정 화면으로(UEFI에서만) |

`MODEL=`(빈 값)으로 만들면 모델 없이 게이트웨이 항목만 있는 33.8 MB 이미지가 된다. `DEFAULT=`, `TIMEOUT=`, `THREADS=`, `UPSTREAM=`, `UPSTREAM_MODEL=`, `API_KEY=`는 스크립트 머리말 참고. `THREADS`의 기본값은 1이다. 2로 하면 빠르지만, 화면(Flutter)이 켜진 부팅의 일부에서 답이 거의 멈춘다([측정](gates/release-0.4-image.md#usb-이미지-기본값-바꾸기-1스레드)).

```sh
scripts/build.sh all                      # 또는 initramfs만 + 릴리스 커널
scripts/fetch-model.sh 0.5b
scripts/mkusb.sh                          # build/usb/llmos-usb.iso
FIRMWARE=uefi scripts/usb-boot-test.py build/usb/llmos-usb.iso 3
FIRMWARE=bios scripts/usb-boot-test.py build/usb/llmos-usb.iso 1
```

### QEMU 확인 결과 (2026-12-18, **확인**)

linux-builder(Ryzen 5 7600, KVM), QEMU의 `qemu-xhci` + `usb-storage`, OVMF(`OVMF_CODE_4M.fd`, Debian trixie), 게스트 3 GB·3 vCPU, virtio-net(실물에는 없는 장치라 랜 경로의 대용일 뿐이다). 커널은 v0.2.0 릴리스 커널(`llmos-v0.2.0-asterinas-kernel.elf`, 패치 `9002`~`9010` 포함), initramfs는 이 브랜치(main `d13a64f` 기준) 빌드.

이미지: `llmos-usb.iso` 513,206,272바이트(0.5B 포함), `llmos-usb-gw.iso` 33,757,184바이트(모델 없음).

QEMU 시작부터 초, GRUB 메뉴 대기 5초 포함:

| | UEFI built-in (3회 중앙값) | BIOS built-in (1회) | UEFI gateway (3회 중앙값) |
|---|---:|---:|---:|
| 첫 시리얼 출력(펌웨어) | 0.63 | 0.27 | 0.69 |
| `LLMOS listening` | 15.76 | 18.33 | 9.08 |
| `/healthz` 200 | 16.02 | 18.49 | 9.17 |
| 준비(`engine.status=ready`) | 16.27 | 19.48 | 9.19 |
| 첫 토큰 | 16.57 | 19.88 | 9.21 |
| `[DONE]` | 17.59 | 21.18 | 9.21 |

- 게스트 uptime으로는 리스닝 4.6초, 모델 준비 5.1초(로드 518 ms, initramfs에서 읽음)다. 나머지 약 11초는 펌웨어, GRUB 메뉴 5초, 그리고 GRUB이 에뮬레이션된 USB에서 500 MB를 읽는 시간이다.
- UEFI 시리얼 로그: `BdsDxe: starting Boot0001 "UEFI QEMU QEMU USB HARDDRIVE …" from PciRoot(0x0)/Pci(0x2,0x0)/USB(0x0,0x0)` → GRUB 메뉴 → `[kernel] unpacking initramfs.cpio.gz` → `LLMOS model_ready uptime=5.09 load_ms=518`. OVMF의 USB 부팅 경로를 그대로 탔다.
- 게이트웨이 업스트림은 4090의 vLLM이 아니다. 게이트 5에서 쓴 vLLM(`127.0.0.1:8282`)이 이날 떠 있지 않아서, 고정 문장을 SSE로 보내는 가짜 OpenAI 호환 서버(Python 표준 라이브러리)를 호스트에 띄웠다. 그래서 게이트웨이 열은 **USB 부팅 → 게이트웨이 경로가 동작한다는 확인**이지 4090 첫 토큰 측정이 아니다.
- 0.5B 답은 세 번 모두 같은 영어 문장이었다(temperature 0).

### selftest 항목과 화면 (2026-12-19, **확인**)

같은 장비와 설정에서 `DEFAULT=1`(built-in, selftest on screen)로 만든 이미지를 UEFI로 한 번 부팅했다. 이 확인을 하다가 앱 버그를 찾아 이 PR에서 고쳤다: 서빙 큐가 들어온 뒤 `LlmOs.Engine.generate/2`는 `{:ok, ref, queue}`를 돌려주는데 `LlmOs.SelfTest`는 `{:ok, ref}`로 받아서, built-in selftest가 `MatchError`로 죽고 아무것도 찍지 않았다(`app/lib/llmos/self_test.ex`, `mix test` 57개 통과).

고친 뒤 시리얼과 화면에 찍힌 값(QEMU 시작부터 초 / 게스트 uptime 초):

| 줄 | QEMU 시작부터 | 게스트 uptime |
|---|---:|---:|
| `LLMOS model_ready … load_ms=648` | 16.57 | 4.80 |
| `LLMOS first_token` | 16.85 | 5.07 |
| `LLMOS selftest done … prompt_ms=265.3 gen_ms=624.1 gen_tps=44.86`(29토큰) | 17.50 | 5.73 |

화면 캡처는 QEMU 모니터 `screendump`다. 아래 GRUB 메뉴(OVMF GOP 1280x800)는 2026-12-18 빌드로, selftest 항목을 넣기 전의 메뉴다. 지금 메뉴는 위 GRUB 메뉴 표처럼 5개 항목이다. selftest 화면은 커널이 요청한 800x600 프레임버퍼에 미러된 콘솔이고, 실물에서 휴대폰으로 찍을 화면이 이것이다. 화면 글꼴에는 한글 글리프가 없어서 `echo="rust echo: 안녕 unikernel"`의 한글이 빈칸으로 나온다.

![QEMU+OVMF GRUB 메뉴(selftest 항목 추가 전)](images/n100-qemu-ovmf-grub.png)
![QEMU+OVMF built-in selftest 화면](images/n100-qemu-ovmf-selftest.png)

## 4. 실물 부팅 시간 측정 방법

실물에는 시리얼 포트가 없다.

| 상황 | 방법 |
|---|---|
| 랜이 될 때(실물 NIC 드라이버가 생긴 뒤) | 같은 망의 다른 기계에서 `scripts/usb-boot-test.py`와 같은 방식으로 `/healthz`를 100 ms마다 폴링. 시작 시각은 전원 버튼을 누른 순간을 사람이 신호(또는 영상)로 기록 |
| 랜이 안 될 때(**지금**) | GRUB 메뉴 1번(built-in, selftest on screen). 부팅 직후 한 번 생성하고 `LLMOS model_ready uptime=…`, `LLMOS first_token uptime=…`, `LLMOS selftest done … prompt_ms=… gen_ms=… uptime=…`을 찍는다(QEMU에서 **확인**, 위 화면). 패치 `9006`이 이것을 화면에 미러한다. 화면을 휴대폰으로 **영상** 촬영하면, 전원 버튼부터 커널 첫 줄까지(펌웨어+GRUB+USB 읽기)는 영상 시간으로, 그 뒤는 화면의 게스트 uptime으로 잰다 |

## 5. 2단계 준비: 실물 부팅

### Secure Boot와 BitLocker

`grub-mkrescue`의 EFI GRUB은 서명이 없어서 Secure Boot가 켜져 있으면 펌웨어가 거부한다. 배포판의 서명된 shim+GRUB은 Secure Boot에서 `multiboot2`를 막으므로 대안이 아니다.

NucBox G3는 **Secure Boot가 이미 꺼져 있고 BitLocker도 꺼져 있다**(1절, **확인**). 그래서 이번 시험에서는 펌웨어 설정을 바꾸지 않는다. BitLocker 복구 키를 요구받을 걱정도 없다. 둘 중 하나라도 나중에 켜지면 아래가 다시 필요하다.

- Secure Boot가 켜져 있으면 시험 동안 꺼야 한다.
- BitLocker(TPM)가 켜진 채로 Secure Boot 상태가 바뀌면 다음 Windows 부팅에서 복구 키를 요구한다. 주인이 복구 키를 들고 있거나 시험 전에 보호를 일시 중지(`manage-bde -protectors -disable C: -RebootCount 2`)해야 한다. 이 문서의 작업자는 하지 않는다.

시험 직전에 두 값을 한 번 더 읽어 그대로인지 확인한다(관리자 없이: 레지스트리 `UEFISecureBootEnabled`, 셸 속성 `System.Volume.BitLockerProtection`).

### 사람이 기계 앞에서 할 일(안)

1. Windows에서 USB 메모리(8 GB 이상, 지워도 되는 것)를 꽂는다. 쓰기 전에 `Get-Disk`로 **USB 버스(`BusType USB`)이고 크기가 맞는 디스크 번호**인지 확인한다. 지금 이 기계의 디스크는 0번 하나(BIWIN AP443 512GB, NVMe, 부팅 디스크)뿐이므로, USB를 꽂은 뒤 새로 생긴 번호가 그 USB다. **0번은 절대 고르지 않는다.**
2. `llmos-usb.iso`를 그 USB에 통째로 쓴다(Rufus "DD 이미지 모드" 또는 `dd`). 파티션 쓰기 아님.
3. 재부팅하며 일회성 부팅 메뉴(GMKtec AMI는 보통 `F7`, **추정**, 키는 실물에서 확인)에서 USB를 고른다. Secure Boot는 이미 꺼져 있으므로 펌웨어 설정과 부팅 순서는 **바꾸지 않는다.**
4. GRUB 메뉴에서 1번(built-in, selftest on screen)을 고르고 화면을 영상으로 찍는다. 이어서 0번으로도 한 번.
5. 점검: 화면(LG 모니터에 로그가 보이는지, 해상도), PCI 목록 줄(1절의 `8086:125C`, `8086:54ED`, `8086:464E`, `8086:54C8`이 미할당으로 찍히는지), Logitech 수신기 키보드 입력(레거시 흉내로 되는지), 랜(현재 드라이버가 없어 DHCP 실패가 정상).
6. 전원 버튼으로 끄고(ACPI S5, 업스트림 패치 `0008`), USB를 뺀 뒤 다시 켜서 Windows로 돌아오는지, `builder@ci-win`이 DureClaw에 다시 붙는지 확인한다.

랜과 USB 입력 드라이버가 없으므로 게이트웨이 첫 토큰(4090 vLLM), 다른 기계에서의 `/healthz`, 오디오는 이번 실물 시험에서 **측정할 수 없다.** 실물에서 잴 수 있는 것은 0.5B 내장 모드의 selftest(화면)뿐이다.

### linux-min 이미지 (2026-12-19)

기본 커널이 linux-min으로 바뀌면서([no-asterinas.md](no-asterinas.md)) 위 표의 드라이버 상황이 달라진다. linux-min에는 `igc`(I226-V), xHCI, USB HID(Logitech 포함), `usb-storage`, `simpledrm`(GOP 프레임버퍼)이 들어 있다(설정 `builder/linux-min/llmos.config`, 빌드 확인). 그래서 실물에서 랜·USB 키보드·Flutter 화면을 쓸 수 있을 것으로 본다(**추정**, 실물 미확인).

- 이미지: `MODEL=build/models/qwen2.5-0.5b-instruct-q4_k_m.gguf THREADS=3 CONSOLE="console=ttyS0 console=tty0" scripts/mkusb.sh build/usb/llmos-usb-linuxmin.iso` → 523,253,760바이트. `CONSOLE`은 `/init`·`LLMOS` 줄을 화면에 보내려는 것이다(실물에는 시리얼 포트가 없다). 커널은 GRUB의 `linux`/`initrd`로 올라간다.
- **확인**: linux-builder QEMU, OVMF, xHCI 위 `usb-storage`로 이 이미지를 부팅: `BdsDxe: starting Boot0001 "UEFI QEMU QEMU USB HARDDRIVE …"` → QEMU 시작 9초 뒤 `/healthz` 200, API 채팅(16토큰, 58 tok/s) 응답. 같은 커널의 BIOS 경로는 VirtualBox에서 확인했다.
- **2026-12-25 주인용 이미지와 절차.** 주인이 linux-min 이미지로 실물 확인을 하기로 했다. PR #37 브랜치(`e443c33`)로 다시 빌드한 `llmos-n100-linuxmin.iso`(523,397,120바이트, SHA256 `0D0EDC8B…C7B7545`)를 NucBox G3의 `C:\Users\hongb\Downloads`에 두었다(예전 Asterinas 이미지는 `llmos-n100-asterinas-20261219.iso`로 이름만 바꿔 남김). 굽기·F7 부팅·찍을 사진·Windows로 돌아가기는 [n100-usb-steps.ko.md](n100-usb-steps.ko.md). 이 이미지에는 linux-min 전용 GRUB 5번째 항목(4번, `diagnostics`)이 있다: Flutter·콘솔 없이 커널 메시지를 모두 화면에 보이고(`ignore_loglevel`), 시작 8초 뒤 sysfs·`/proc`에서 읽은 PCI(드라이버 포함)·USB·입력·네트워크 링크·프레임버퍼 목록을 `LLMOS hw_*` 줄로 찍는다(`llmos.hwinfo=1`). 시리얼 포트도 랜도 없이 사진 한 장으로 장치 상태를 읽으려는 것이다. QEMU(OVMF, xHCI 위 USB 저장장치와 USB 키보드)에서 이 이미지 그대로 0번(Flutter 첫 화면, 키 입력, 답)과 4번(`hw_*` 줄)을 확인했다.
- **실물은 아직 하지 않았다.** 2026-12-19에는 주인이 실물 부팅을 하지 않기로 했었다. 할 때의 순서는 위 "사람이 기계 앞에서 할 일"과 같고, 랜이 되므로 같은 LAN의 다른 기계에서 `http://<IP>:8080/healthz`를 100 ms마다 폴링해 시간을 잴 수 있다(NucBox G3는 192.168.219.0/24에 있다). 실물을 재부팅하면 NucBox에서 도는 VirtualBox VM도 꺼진다.

## 확인하지 못한 것

- 실물 GOP에서 화면 출력, 실물 USB 컨트롤러에서 GRUB이 500 MB를 읽는 시간, 펌웨어 USB 레거시의 i8042 흉내.
- 4090 vLLM을 업스트림으로 한 게이트웨이 첫 토큰(vLLM 미가동).
