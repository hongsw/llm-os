# Intel N100 실물 USB 부팅 (NucBox G3)

목표: 가상머신 없이 NucBox G3(Intel N100)를 USB로 부팅해 llm-os를 키오스크로 쓰는 것. 이 문서는 1단계(실물 없이 할 수 있는 것)의 결과와 2단계(실물 부팅) 준비다. **2단계는 아직 하지 않았다.** 재부팅·USB 쓰기·펌웨어 설정 변경은 주인 승인 뒤에 한다.

각 항목에 **확인**(이번에 실행해서 본 것)과 **추정**(코드나 문서만 보고 판단한 것, 실물에서 확인해야 함)을 표시한다.

## 요약

| 장치 | Asterinas 지원(고정 `ec5bb9e` + 패치, 최신 main `5fecf53`) | 실물에서 쓰려면 |
|---|---|---|
| 부팅(UEFI, USB) | GRUB EFI → Multiboot2로 커널 진입. QEMU+OVMF에서 USB 장치로 부팅 **확인** | 펌웨어에서 Secure Boot 끄기(서명 없는 GRUB). 아래 [Secure Boot와 BitLocker](#secure-boot와-bitlocker) |
| 화면 | 펌웨어(GOP) 프레임버퍼 + 콘솔 미러(`9006`). QEMU+OVMF 화면 **확인** | 실물 GOP 해상도에서 되는지 **추정**(될 것) |
| 유선 랜 | **없음.** 네트워크 드라이버는 virtio-net과 ENA(AWS, 업스트림 패치)뿐. 최신 main도 같다 | 실물 NIC 드라이버를 새로 써야 함. 2~3주 추정 |
| Wi-Fi | **없음** | 범위 밖(펌웨어 로딩·802.11 스택). 키오스크는 유선으로 |
| USB 키보드·터치 | **없음.** xHCI·USB 코어·HID 모두 없다. 입력은 i8042(PS/2)와 virtio-input뿐 | xHCI + USB HID 드라이버. 3~6주 추정. 펌웨어의 USB 레거시(i8042 흉내)로 키보드가 될 가능성은 있음(**추정**, 실물 확인) |
| USB 저장장치 | **없음** | 그래서 모델을 initramfs에 넣는다(아래) |
| 오디오 | **없음.** HDA 컨트롤러·코덱 드라이버 없음 | HDA + 코덱 + 출력 경로. 2~4주 추정 |
| NVMe(내장 SSD) | 있음 | **쓰지 않는다.** 내장 SSD는 Windows다 |

결론: **지금 상태로 실물에서 되는 것은 부팅, 화면, 0.5B 내장 추론까지다.** 랜 드라이버가 없어서 게이트웨이 모드도, 다른 기계에서 `/healthz`로 재는 것도, 채팅 페이지도 안 된다. USB 입력이 없어서 화면 앞의 사람도 입력할 수 없다. 실물에서 볼 수 있는 것은 화면에 찍히는 부팅 로그와 selftest(부팅 직후 한 번 생성) 결과다. 키오스크로 쓰려면 최소 **실물 랜 드라이버**와 **xHCI + USB HID**가 필요하다.

## 1. NucBox G3 장치 목록

**미수집.** Windows에서 읽기 전용으로 모으는 PowerShell(`Get-PnpDevice`, `Get-NetAdapter`, 펌웨어 모드, Secure Boot, BitLocker, TPM, 디스크)을 DureClaw `builder@ci-win` 앞으로 큐에 넣었지만, 2026-12-18 작업 시간 동안 NucBoxG3 노드가 서버에 접속하지 않아 실행되지 않았다(태스크 `n100-inv-1`, `n100-inv-2`). 노드가 붙으면 결과로 아래 표를 채운다.

| 항목 | 값 | 출처 |
|---|---|---|
| 모델, CPU, RAM | GMKtec NucBox G3, Intel N100 4코어 4스레드, 15.7 GiB | [virtualbox.md](virtualbox.md) 2026-12-18 WMI(**확인**, 이전 측정) |
| GPU | Intel UHD Graphics | 같음 |
| 유선 랜 칩 | 미수집 | |
| Wi-Fi | 미수집 | |
| 오디오 코덱 | 미수집 | |
| USB 컨트롤러 | 미수집(N100 PCH의 xHCI로 **추정**) | |
| 저장장치 | 미수집(내장 NVMe SSD 1개로 **추정**) | |
| 펌웨어 모드, Secure Boot | 미수집(Windows 11이므로 UEFI, Secure Boot 켜짐으로 **추정**) | |
| BitLocker | 미수집 | |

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
| 실물 랜(Intel I226 `igc` 또는 Realtek RTL8125 계열 중 실제 칩) | 1.5k~2.5k줄. 큐 한 쌍, MSI-X 또는 INTx, PHY 링크 대기 | 2~3주 | QEMU에 같은 칩 에뮬레이션이 없다(`igb`, `e1000e`, `rtl8139`만). **실물이 있어야 개발할 수 있다**. 실물 디버깅은 화면 로그뿐이라 더 느리다 |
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
| 4 | Firmware setup | UEFI 설정 화면으로(UEFI에서만) |

`MODEL=`(빈 값)으로 만들면 모델 없이 게이트웨이 항목만 있는 33.8 MB 이미지가 된다. `DEFAULT=`, `TIMEOUT=`, `THREADS=`, `UPSTREAM=`, `UPSTREAM_MODEL=`, `API_KEY=`는 스크립트 머리말 참고.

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

`grub-mkrescue`의 EFI GRUB은 서명이 없어서 Secure Boot가 켜져 있으면 펌웨어가 거부한다. 배포판의 서명된 shim+GRUB은 Secure Boot에서 `multiboot2`를 막으므로 대안이 아니다. 따라서 **Secure Boot를 잠시 꺼야 한다.**

Windows가 BitLocker(TPM)를 쓰면, Secure Boot 상태가 바뀐 채로 Windows를 부팅할 때 **BitLocker 복구 키를 요구한다.** 그래서 순서가 중요하다.

1. 장치 목록 수집 결과로 BitLocker 보호 상태를 먼저 확인한다(`manage-bde -status C:`, 읽기 전용).
2. BitLocker가 켜져 있으면 주인이 **복구 키를 손에 들고 있어야** 하고, 시험 전에 주인이 `manage-bde -protectors -disable C: -RebootCount 2`(보호 일시 중지)를 할지 결정한다. 이 문서의 작업자는 하지 않는다.
3. 시험 뒤 Secure Boot를 다시 켜고 Windows가 복구 키 없이 부팅되는지 확인한다.

### 사람이 기계 앞에서 할 일(안)

1. Windows에서 USB 메모리(8 GB 이상, 지워도 되는 것)를 꽂는다. 쓰기 전에 `Get-Disk`로 **USB 버스(`BusType USB`)이고 크기가 맞는 디스크 번호**인지 확인한다. 내장 SSD(`BusType NVMe`, `IsBoot True`)는 절대 고르지 않는다.
2. `llmos-usb.iso`를 그 USB에 통째로 쓴다(Rufus "DD 이미지 모드" 또는 `dd`). 파티션 쓰기 아님.
3. 재부팅하며 펌웨어 설정(GMKtec AMI는 보통 `Del`)에서 Secure Boot를 끈다. 부팅 순서는 **바꾸지 않고**, 일회성 부팅 메뉴(보통 `F7`)에서 USB를 고른다(**추정**, 키는 실물에서 확인).
4. GRUB 메뉴에서 1번(built-in, selftest on screen)을 고르고 화면을 영상으로 찍는다. 이어서 0번으로도 한 번.
5. 점검: 화면(로그가 보이는지, 해상도), PCI 목록 줄(랜·xHCI·HDA ID), USB 키보드 입력(레거시 흉내로 되는지), 랜(현재 드라이버가 없어 DHCP 실패가 정상).
6. 전원 버튼으로 끄고(ACPI S5, 업스트림 패치 `0008`), USB를 뺀 뒤 펌웨어에서 Secure Boot를 다시 켜고 Windows로 돌아오는지 확인한다.

랜과 USB 입력 드라이버가 없으므로 게이트웨이 첫 토큰(4090 vLLM), 다른 기계에서의 `/healthz`, 오디오는 이번 실물 시험에서 **측정할 수 없다.** 실물에서 잴 수 있는 것은 0.5B 내장 모드의 selftest(화면)뿐이다.

## 확인하지 못한 것

- NucBox G3의 실제 장치 목록(노드 미접속).
- 실물 GOP에서 화면 출력, 실물 USB 컨트롤러에서 GRUB이 500 MB를 읽는 시간, 펌웨어 USB 레거시의 i8042 흉내.
- 4090 vLLM을 업스트림으로 한 게이트웨이 첫 토큰(vLLM 미가동).
