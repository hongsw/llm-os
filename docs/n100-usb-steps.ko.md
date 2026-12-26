# NucBox G3에서 llm-os USB 부팅하기 (주인용 절차, linux-min 이미지)

[n100-baremetal.md](n100-baremetal.md) 2단계를 사람이 기계 앞에서 하는 순서다. 커널은 기본 커널이 된 linux-min(PR #37)이다. BIOS 설정과 부팅 순서는 바꾸지 않는다. Windows가 든 내장 SSD(디스크 0번)에는 아무것도 쓰지 않는다.

준비된 것(2026-12-25, PR #37 브랜치 `linux-min-default`의 `e443c33`으로 빌드):

| 파일(`C:\Users\hongb\Downloads`) | 크기 | SHA256 |
|---|---:|---|
| `llmos-n100-linuxmin.iso` | 523,397,120바이트 | `0D0EDC8B61DD2E5306E92BC4A43135A5BB57103874CB43A2AE6F8E86FC7B7545` |
| `llmos-n100-linuxmin.iso.sha256` | 해시 한 줄 | |
| `llmos-n100-asterinas-20261219.iso` | 513,232,896바이트 | 예전 Asterinas 이미지(전 이름 `llmos-n100.iso`). 쓰지 않는다 |

이미지 안: linux-min 6.18.68 커널, initramfs(앱 + Flutter 화면 + Qwen2.5-0.5B Q4_K_M), GRUB(UEFI·레거시 BIOS 겸용). 만든 명령은 아래 [이미지 만들기](#이미지-만들기)에 있다.

굽기 전에 해시를 확인하려면 PowerShell에서:

```powershell
(Get-FileHash $HOME\Downloads\llmos-n100-linuxmin.iso -Algorithm SHA256).Hash
Get-Content $HOME\Downloads\llmos-n100-linuxmin.iso.sha256
```

두 줄의 해시가 같아야 한다.

## 1. USB에 굽기 (Rufus, DD 이미지 모드)

1. 지워도 되는 USB 메모리(1 GB 이상)를 꽂는다. **안의 내용은 모두 지워진다.**
2. 공식 사이트 <https://rufus.ie> 에서 Rufus를 받는다(설치 없는 "Portable" 판이면 충분). 실행할 때 관리자 권한을 묻는다.
3. **장치**: 꽂은 USB를 고른다. 이름 옆 용량이 그 USB와 같은지 본다. 목록에 USB가 안 보이면 멈춘다(내장 SSD는 기본으로 목록에 나오지 않는다. "USB 외장 하드 표시" 같은 고급 옵션은 켜지 않는다).
4. **부트 선택**: `선택` 버튼으로 `llmos-n100-linuxmin.iso`를 고른다(예전 `llmos-n100-asterinas-20261219.iso`가 아님).
5. **시작**을 누르면 "ISOHybrid 이미지 감지" 창이 뜬다. **"DD 이미지 모드로 쓰기"** 를 고르고 확인한다(ISO 이미지 모드가 아님).
6. "장치의 모든 데이터가 삭제됩니다" 경고에서 장치 이름과 용량을 한 번 더 보고 확인한다.
7. 끝나면(`준비`) Rufus를 닫는다. Windows가 "드라이브를 포맷하시겠습니까?"라고 물으면 **취소**한다.

## 2. USB로 부팅 (F7 일회성 부팅 메뉴)

랜선은 꽂아 둔다(유선 랜 Intel I226-V 확인용). Logitech 무선 수신기도 그대로 둔다.

1. USB를 꽂은 채로 Windows에서 **다시 시작**을 누른다. (이때 NucBox에서 도는 VirtualBox VM도 같이 꺼진다.)
2. GMKtec 로고가 뜨기 전부터 **F7** 을 여러 번 누른다. 부팅 장치 목록이 나오면 `UEFI: <USB 이름>` 항목을 고르고 Enter.
   - F7로 목록이 안 나오면 다시 시작해서 **Del**(또는 Esc)로 설정 화면에 들어가 `Save & Exit` 탭의 **Boot Override**에서 USB를 고른다. 다른 설정은 건드리지 말고, 나올 때 **저장하지 않는다**.
3. GRUB 메뉴(검은 바탕에 회색 글자 6줄)가 뜬다. 아무 키도 안 누르면 **10초 뒤 첫 줄**이 시작된다. 화살표 키를 누르면 자동 시작이 멈추고 고를 수 있다.

| 순서 | 메뉴 줄 | 이번 시험에서 |
|---|---|---|
| 0 | `llm-os built-in qwen2.5-0.5b-instruct-q4_k_m.gguf` | **A. 키오스크 화면**(첫 부팅) |
| 1 | `llm-os built-in, selftest on screen` | 안 씀 |
| 2 | `llm-os gateway -> http://192.168.0.10:8282/v1` | 안 씀(이 주소는 이 집 랜에 없다) |
| 3 | `llm-os gateway, selftest on screen` | 안 씀 |
| 4 | `llm-os diagnostics: kernel device log on screen, selftest` | **B. 장치 목록**(두 번째 부팅) |
| 5 | `Firmware setup (UEFI only)` | 누르지 않는다 |

![QEMU+OVMF에서 본 이 이미지의 GRUB 메뉴(4번을 고른 상태)](images/n100-linuxmin-qemu-grub.png)

## 3. 시험과 사진

휴대폰으로 찍는다. **2단계 1번(다시 시작)부터 영상**으로 찍으면 부팅 시간도 잴 수 있다. 사진은 화면 전체가 들어가고 글자가 읽히게.

### A. 키오스크 화면 (메뉴 0번, 그냥 기다리면 됨)

1. **사진 1 — 로고 화면.** 메뉴 뒤에 `llm-os` 글자 로고와 `[init] ...` 줄이 잠깐 나온다. 특히 `[init] net  eth0 192.168.219.x/24 ... (dhcp)` 줄이 보이면 랜이 된 것이다. 금방 지나가므로 영상이 낫다.
2. **사진 2 — 채팅 첫 화면.** 몇 초 뒤 화면이 바뀌어 **"Who should answer? / 누가 답할까요?"** 와 `1 Model on this machine`, `2 External API (gateway)` 두 칸이 나온다. 위 막대에 `ready qwen2.5-0.5b-instruct`가 보일 때까지 기다린 뒤 찍는다(아래 그림은 QEMU에서 찍은 것).
3. **키보드 시험.** Logitech 키보드로 `Enter`를 누른다(1번 선택). 채팅 화면으로 바뀌면 `hello`를 치고 `Enter`. 몇 초 안에 영어 답이 나온다. 한글은 `Shift+Space`로 바꾼 뒤 `안녕` 같은 짧은 말을 쳐 본다.
4. **사진 3 — 질문과 답이 보이는 화면.** 키보드가 안 먹으면(화면이 그대로면) 그 상태를 찍는다. 그것도 결과다.
5. (되면) 같은 집 랜의 다른 PC 브라우저에서 `http://<사진 1의 IP>:8080/` 을 열어 본다. 채팅 페이지가 열리면 랜이 된 것이다. 안 해도 된다.

![QEMU+OVMF에서 본 채팅 첫 화면](images/n100-linuxmin-qemu-first-screen.png)

### B. 장치 목록 (메뉴 4번)

1. 전원 버튼을 짧게 눌러 끈다(안 꺼지면 4초 이상 길게). USB는 꽂아 둔다.
2. 다시 켜서 F7 → USB → GRUB 메뉴에서 **아래 화살표 4번**으로 `llm-os diagnostics ...`를 고르고 Enter.
3. 커널 메시지가 빠르게 지나간 뒤 로고와 `LLMOS ...` 줄이 나온다. **약 20초 기다리면** 아래처럼 `LLMOS hw_...` 줄이 나온다. Flutter 화면은 뜨지 않는다(이 메뉴는 원래 그렇다).
4. **사진 4 — 장치 목록.** `LLMOS hw_pci`, `hw_usb`, `hw_input`, `hw_net`, `hw_fb` 줄이 다 보이게 찍는다. 화면이 길어 위가 잘리면 두 장으로.
   - `hw_pci`: 그래픽(`class=0300`), 랜(`8086:125c class=0200 driver=igc`가 기대값), USB 컨트롤러(`class=0c03 driver=xhci_hcd`), 오디오(`0403`), 저장장치(`0106`, `0108`). `driver=-`는 그 장치를 맡은 드라이버가 없다는 뜻이다(그래픽·오디오는 `-`가 정상).
   - `hw_usb`: `046d:c548 "USB Receiver"`(Logitech 수신기), USB 메모리, USB 스피커(`0573:1573`) 등.
   - `hw_input`: Logitech 키보드·마우스가 이름으로 나와야 한다.
   - `hw_net`: `eth0 up carrier=1 speed=1000 driver=igc`가 기대값. `down`이나 `carrier=0`이면 링크가 안 올라온 것이다.
5. **사진 5 — selftest.** 조금 더 기다리면 `LLMOS selftest done ... gen_tps=...` 줄이 나온다(0.5B 생성 속도). 나오면 한 장 더 찍는다.

![QEMU+OVMF에서 본 진단 화면(장치는 QEMU 것이다. 실물은 위 기대값처럼 나와야 한다)](images/n100-linuxmin-qemu-diagnostics.png)

## 4. Windows로 돌아가기

1. 전원 버튼을 한 번 짧게 누른다. 30초 안에 꺼지지 않으면 **4초 이상 길게** 눌러 끈다.
2. **USB를 뺀다.**
3. 전원을 켜서 Windows 로그인 화면까지 오는지 본다. 로그인 뒤 Tailscale·DureClaw가 다시 붙으면 원격에서 확인한다.

문제가 생기면(화면이 검게 멈춤, 계속 재부팅, GRUB 메뉴가 안 나옴 등) 그 화면을 찍고 4번으로 Windows로 돌아오면 된다. 내장 SSD와 BIOS 설정에는 바뀐 것이 없다. USB를 빼고 켜면 늘 Windows로 부팅된다.

## 사진을 보낼 때

사진 1~5(또는 영상)와 함께 한 줄씩: 키보드가 됐는지, 다른 PC에서 채팅 페이지가 열렸는지, 이상했던 점. 받은 결과는 [n100-baremetal.md](n100-baremetal.md)의 linux-min 절과 PR #37에 적는다.

## 이미지 만들기

linux-builder(x86-64, Docker)에서 PR #37 브랜치로:

```sh
scripts/build.sh all                     # initramfs(앱 + Flutter, release 엔진) + build/vmlinuz-min
MODEL=build/models/qwen2.5-0.5b-instruct-q4_k_m.gguf THREADS=3 TIMEOUT=10 DEFAULT=0 \
  CONSOLE="console=ttyS0 console=tty0" scripts/mkusb.sh build/usb/llmos-n100-linuxmin.iso
```

- `CONSOLE`의 마지막이 `tty0`이라서 `[init]`·`LLMOS` 줄이 화면으로 간다(실물에는 시리얼 포트가 없다).
- `THREADS=3`: N100 4코어 중 3개로 추론한다.
- 4번 진단 메뉴는 linux-min 이미지에만 생긴다. 커널 명령줄에 `ignore_loglevel llmos.ui=off llmos.console=off llmos.hwinfo=1 llmos.selftest=1`을 더한다. `llmos.hwinfo=1`은 시작 8초 뒤(`llmos.hwinfo_ms`) sysfs와 `/proc`에서 읽은 장치 목록을 `LLMOS hw_*` 줄로 한 번 찍는다(`app/lib/llmos/hw_info.ex`).
- 4번에는 이미지를 만들 때 뽑은 무작위 `llmos.api_key=`도 들어간다(`API_KEY=`를 주지 않았을 때). 아무도 모르는 값이라 이 메뉴의 네트워크 API는 닫혀 있고, 첫 부팅 키 화면(#90)이 장치 목록을 덮지 않는다. 위 표의 `e443c33` 이미지에는 아직 없다.

**확인(2026-12-25, linux-builder QEMU, TCG, OVMF, xHCI 위 `usb-storage` + `usb-kbd`)**: 이 이미지 그대로 UEFI USB 부팅. 0번은 QEMU 시작 25초 뒤 `/healthz` 200, Flutter 첫 화면, `Enter` → `hi there` 입력 → 0.5B 답. 4번은 위 진단 화면(`hw_*` 줄, selftest). TCG(가상 CPU 흉내)라서 생성 속도(0.62 tok/s)는 실물 값이 아니다. 같은 커널·initramfs의 BIOS 경로는 NucBox G3의 VirtualBox 기준 VM에서 다시 확인했다([virtualbox.md](virtualbox.md#linux-min-the-default-kernel-2026-12-19)).
