# Windows VirtualBox validation

This path boots the x86-64 llm-os guest in Oracle VirtualBox 7.2. It does not use QEMU. VirtualBox's boot device model is disk/optical/network; the repository's QEMU `-kernel` path is therefore wrapped in a small BIOS GRUB ISO that loads the kernel and initramfs.

Since 2026-12-19 the launcher's default kernel is **linux-min** (`build/vmlinuz-min`, loaded with GRUB's `linux`/`initrd`; results in [linux-min, the default kernel](#linux-min-the-default-kernel-2026-12-19)). `-Kernel asterinas` boots the Asterinas Multiboot2 ELF as before; it needs the `9002`–`9010` kernel patches in `builder/asterinas-patches/`. Everything below that section was measured with Asterinas.

## 기준 구성 (reference configuration)

The owner's VM `llmos-nucboxg3-qwen05b-vbox-v020` on the NucBox G3 (Windows, VirtualBox 7.2) is the reference for VirtualBox checks. New VirtualBox results are compared against this configuration:

| Setting | Value |
|---|---|
| OS type | Other/Unknown (64-bit) |
| Memory | 3072 MB |
| Processors | 2 (1 inference thread + 1 spare, `spare_cpu=last`) |
| Chipset | ICH9, BIOS firmware |
| Boot order | Optical disk (`boot.iso` on a SATA controller) |
| Data disk | NVMe, `/dev/nvme0n1`, ext2, label `llmos-qwen05b` (model, saved console choice, keys) |
| Acceleration | Nested paging, PAE/NX |
| Display | 800x600x32 (`gfxpayload`), 100 x 75 text cells with the 8x8 console font |
| Hardware clock | **UTC** (`--rtc-use-utc on`). The reference VM had it off (2026-12-25, host time zone Korea Standard Time), so its guest clock ran 9 hours ahead and every fresh signed admin token was refused as expired; turn it on in System → Motherboard |

![Reference VM settings](images/virtualbox-reference-config.png)

`run-virtualbox.ps1 -Threads 1` gives this layout (2 vCPUs). Its default is still `-Threads 2` (3 vCPUs), which the boot-stage tables below were measured with.

## Requirements and outputs

- Windows 11 x64, Docker Desktop with its Linux/WSL2 engine, and Oracle VirtualBox 7.2.
- `build/vmlinuz-min` and `build/initramfs.cpio.gz`, produced by `scripts/build.sh all` from Git Bash or an x86-64 Linux shell. For `-Kernel asterinas`, also `build/asterinas/aster-nix-osdk-bin` (`scripts/build.sh kernel-asterinas`).
- Only Qwen2.5-0.5B-Instruct GGUF Q4_K_M is used. The launcher downloads the pinned Hugging Face revision if needed and verifies it against `models/SHA256SUMS`; it never selects the 7B model.

The launcher is `scripts/run-virtualbox.ps1`. It creates only the VM `llmos-nucboxg3-qwen05b-vbox` under `build/virtualbox-nucboxg3-qwen05b/`. Its defaults are 3 GiB RAM, 2 inference threads (`-Threads`), the same number of vCPUs for the guest to run on (`-Cpus`) plus one that stays idle (3 in total by default, see [Threads and vCPUs](#threads-and-vcpus)), BIOS firmware, an ICH9 chipset, a GRUB boot ISO, and a separate NVMe model disk. NAT forwards only host loopback `127.0.0.1:18180` to guest port `8080`. Choose a different `-HttpPort` if 18180 is occupied. The script refuses to modify an existing VM unless its name, description, and local ownership marker identify this validation VM.

The VM's serial console is recorded to `build/virtualbox-nucboxg3-qwen05b/serial.log`. VirtualBox display captures are saved as `boot-first.png`, `boot-after.png` and `screenshots/`. On a health timeout, the script also writes the VBox log to `vbox.log`. All build, model, disk, and screenshot artifacts stay under the ignored `build/` directory.

## Build and start

```powershell
# In Git Bash at the repository root:
JOBS=4 scripts/build.sh all

# In PowerShell at the repository root:
./scripts/run-virtualbox.ps1 -Action Start
```

The launcher waits up to ten minutes for `http://127.0.0.1:18180/healthz`, then captures the guest display. It does not change Windows virtualization settings, install drivers, create a host-only network, or touch other registered VMs.

```powershell
./scripts/run-virtualbox.ps1 -Action Status
./scripts/run-virtualbox.ps1 -Action Stop
```

`Stop` sends an ACPI shutdown to this named VM; it does not force power-off.

## Chat and SSE check

The launcher generates an API key in `<state dir>/api-key.txt` and every `/v1/*` route requires it as a Bearer token. The built-in chat page at `http://127.0.0.1:18180/` has no field for the key, so in a plain browser its requests get 401. To inspect an OpenAI-compatible Korean SSE response from PowerShell:

```powershell
$body = @{
  model = 'qwen2.5-0.5b-instruct'
  messages = @(@{ role = 'user'; content = '안녕하세요. 0.5B CPU 모델이 실행 중입니다. 한국어로 짧게 답해 주세요.' })
  stream = $true
  max_tokens = 64
  temperature = 0
} | ConvertTo-Json -Depth 5 -Compress
$key = (Get-Content build/virtualbox-nucboxg3-qwen05b/api-key.txt).Trim()
curl.exe --no-buffer -sS -H "Authorization: Bearer $key" -H 'content-type: application/json' --data-binary $body `
  http://127.0.0.1:18180/v1/chat/completions
```

The response should contain multiple `data: {"choices":...}` chunks followed by `data: [DONE]`. The host-side API is loopback-only through VirtualBox NAT; no public interface or user network is modified.

## Why this uses GRUB and BIOS

VirtualBox boots a configured device and has no QEMU-style `-kernel`/`-initrd` options. The launcher copies the kernel, restores the ELF `e_machine` field GRUB expects, and builds a `grub-mkrescue` ISO. UEFI firmware is not used: on VirtualBox 7.2 running under Hyper-V (NEM) it crashed before showing anything. Delete `boot.iso` in the state directory to rebuild it after changing the kernel or initramfs.

Verified on 2026-12-13 (Intel N100) with the defaults (2 threads on 2+1 vCPUs): `/healthz` 200 after about 24 s, model loaded in about 11 s ([load time](perf-nucboxg3.md#model-load-time)), chat answered; 14 of 14 boots with 2 or 4 threads reached model ready.

## Threads and vCPUs

The VM gets `-Cpus + 1` vCPUs and the kernel is booted with `spare_cpu=last`, which keeps every thread off the vCPU with the highest APIC ID. Unless `-Cpus` is given, the launcher now sets it to `-Threads`: one inference thread gets two vCPUs total (one worker and one spare), and two inference threads get three. This avoids paying for a second worker vCPU that one-thread inference does not use. Up to v0.1.0, `llmos.threads=2` never finished loading the model and HTTP stopped answering. There were two causes:

1. **No timer on the second vCPU.** Asterinas wrote the APIC timer's initial count before selecting periodic mode. On the second CPU the count ran out as a one-shot first, so that CPU never got a timer interrupt and never preempted (patch `9008`). `VBoxManage debugvm <vm> info activetimers` showed only `APIC Timer 0`.
2. **All guest timers stop while the last vCPU spins.** On Hyper-V (NEM), VirtualBox runs the guest's virtual-time timers on the host thread of the last vCPU, between VM exits. ggml waits for its other threads by spinning on `PAUSE`, which does not exit, so a spinner on that vCPU froze every timer in the guest and the thread it was waiting for could stay unscheduled. Pausing and resuming the VM unfroze it briefly. `9009` leaves that vCPU idle.

A freeze longer than 100 s also made `beam.smp` abort and the guest reboot (the kernel clocksource clamps such a gap, the vDSO does not). It does not happen once the timers keep running.

## Boot stages

v0.2.0 with the defaults, median of 6 boots on the same Intel N100, timed on the host from the first serial output (which appears about 10 s after `VBoxManage startvm`). Serial output reaches the log in chunks, so neighbouring stages can show the same time.

| Stage | Seconds |
|---|---:|
| Kernel (`OSTD initialized`) | 8.9 |
| `/init` | 10.3 |
| `/data` mounted | 10.3 |
| `beam.smp` started | 10.3 |
| NIF loaded | 13.9 |
| Bandit on `:8080` | 14.1 |
| Model ready | 27.4 |

The first chat response comes 38.4 s after `startvm`. These include GRUB's 5-second menu timeout.

![v0.2.0 model ready](images/virtualbox-v020-ready.png)
![v0.2.0 chat](images/virtualbox-v020-chat.png)

## Window captures (2026-12-18)

The two images at the top of [README.md](../README.md) and [README.ko.md](../README.ko.md) are screen captures of the host, taken while one boot ran, with no editing. They show three windows side by side: the VirtualBox window of the VM (started with `VBoxManage startvm --type gui`), Chrome showing the built-in chat page, and a PowerShell window that printed what it read on the host and the times it measured. Every value in those windows comes from the same boot as the image:

- Host model, CPU and RAM from WMI (`Win32_ComputerSystem`, `Win32_Processor`, `Win32_VideoController`); VirtualBox version from `VBoxManage --version`.
- Guest vCPUs, RAM, display and PCI passthrough from `VBoxManage showvminfo --machinereadable`; the thread count from the kernel command line in `boot.iso`.
- ISO size and SHA256 from the file the VM booted. The hash equals the release asset `llmos-v0.2.0-boot.iso`.
- Times are host wall-clock from the `VBoxManage startvm` call, polled every 100 ms: the serial log file appearing, `/healthz` returning 200, `/v1/llmos/status` reporting `ready`, the question being sent, and the first and last token of the first answer appearing on the page. The last line is the guest's own `model_ready` line from the serial log.

Chrome reached the page through the VM's NAT port with the `Authorization` header added over the DevTools protocol, because the page has no field for the key. The VM was set to the v0.2.0 defaults (3 vCPUs, `boot.iso`) for these boots and put back afterwards.

These boots are slower than the headless boots above: the first serial output came about 20 s after `startvm` instead of about 10 s, and the first answer about 50 s after instead of 38.4 s. The GUI window and Chrome ran on the same 4-core host. This is one boot each, not a median.

English image ([virtualbox-v020-window-en.png](images/virtualbox-v020-window-en.png)):

```text
llm-os v0.2.0 boot measurement - 2026-12-18 13:02 (values read in this run)

Host       GMKtec NucBox G3
CPU        Intel(R) N100 (4 cores, 4 threads)
RAM        15.7 GiB   host GPU: Intel(R) UHD Graphics
VirtualBox 7.2.22r175245
Guest VM   3 vCPUs, 3072 MB RAM, display vboxvga 16 MB VRAM
           PCI passthrough: none -> inference on CPU only (llmos.threads=2)
Boot image boot.iso 26,996,736 bytes (25.7 MiB)
           sha256 597a069d1c6d2844e149c4c8b619072d623ebc3d08ab7074b1a65d971761ed5f
           (= release asset llmos-v0.2.0-boot.iso)
Model      Qwen2.5-0.5B-Instruct Q4_K_M on a separate disk, model.vdi 480 MiB

Time from power-on (VBoxManage startvm):
    20.3 s  first serial output
    33.9 s  HTTP /healthz 200
    49.2 s  model ready (/v1/llmos/status)
    49.5 s  question sent
    51.3 s  first answer token on screen
    52.1 s  first answer complete
  (includes the 5 s GRUB menu timeout)
  guest serial: LLMOS model_ready uptime=18.44 load_ms=14559
```

Korean image ([virtualbox-v020-window-ko.png](images/virtualbox-v020-window-ko.png)):

```text
llm-os v0.2.0 부팅 측정 — 2026-12-18 13:09 (이번 실행에서 읽은 값)

호스트   GMKtec NucBox G3
CPU      Intel(R) N100 (4코어 4스레드)
RAM      15.7 GiB   호스트 GPU: Intel(R) UHD Graphics
VirtualBox 7.2.22r175245
게스트   vCPU 3개, RAM 3072 MB, 화면 vboxvga VRAM 16 MB
         PCI 패스스루 없음 -> 추론은 CPU만 사용 (llmos.threads=2)
부팅 ISO boot.iso 26,996,736 바이트 (25.7 MiB)
         sha256 597a069d1c6d2844e149c4c8b619072d623ebc3d08ab7074b1a65d971761ed5f
         (= 릴리스 llmos-v0.2.0-boot.iso)
모델     Qwen2.5-0.5B-Instruct Q4_K_M, 별도 디스크 model.vdi 480 MiB

전원 투입(VBoxManage startvm)부터 시간:
    20.2 s  첫 시리얼 출력
    33.3 s  HTTP /healthz 200
    48.2 s  모델 준비 완료 (/v1/llmos/status)
    48.5 s  질문 전송
    50.3 s  첫 답 토큰 표시
    51.2 s  첫 답 완료
  (GRUB 메뉴 대기 5초 포함)
  게스트 시리얼: LLMOS model_ready uptime=17.02 load_ms=13202
```

The page samples its answers, so they differ from boot to boot. The script was run until the windows were laid out right and the answers were correct: six boots for the English image (two failed to capture because of script bugs, two had the VirtualBox window out of place or the page lost its key header, one gave a wrong first answer) and two for the Korean one (the first gave a wrong answer to a Korean second question, so the second question became the English one, as in the older Korean image). The images and the logs above are from the last boot of each.

One boot of v0.1.0 (1 thread, 2 vCPUs) on an Intel N100, timed on the host from the first serial output:

| Stage | Seconds |
|---|---:|
| Kernel (`OSTD initialized`) | 6.9 |
| `/init` | 9.0 |
| `/data` mounted | 9.1 |
| `beam.smp` started | 10.9 |
| NIF loaded | 11.9 |
| Bandit on `:8080` | 12.1 |
| Model ready | 76.6 |

The first six rows include GRUB's 5-second menu timeout.

`/healthz` returns 200 without a key; `/v1/*` returns 401 without one. A streamed Korean question was answered correctly (10 tokens at 11.5 tok/s, 2.3 s prompt processing). CPU and GPU throughput: [perf-nucboxg3.md](perf-nucboxg3.md).

## Screens

![GRUB menu](images/virtualbox-grub.png)
![Booting](images/virtualbox-booting.png)
![Model ready](images/virtualbox-ready.png)
![Built-in chat](images/virtualbox-chat-ui.png)

The chat screenshot was taken with a headless browser that added the `Authorization` header, because the page has no field for the key.

## Console, keyboard and first screen (2026-12-19)

Checked on the NucBox G3 in a separate VM, `llmos-console-602`, created with the reference configuration above (2 vCPUs, 3072 MB, ICH9, BIOS, PAE, nested paging, PS/2 keyboard, SATA DVD, NVMe data disk converted from `build/model.raw` with label `llmos-models`). The existing VMs were not changed. The ISO was `scripts/mkusb.sh` with `MODEL= DATA=auto THREADS=1 EXTRA=spare_cpu=last`; keys were typed with `VBoxManage controlvm <vm> keyboardputstring` and `keyboardputscancode 1c 9c` (Enter), which go through the emulated i8042 PS/2 controller.

- The PS/2 keyboard reaches the console. The serial log shows `LLMOS keyboard     /dev/tty1  raw  echo=console`, and the typed menu choice, URL, key and questions were all read.
- First boot: logo, stage logs, then the first screen (`hi.` and the two choices). `2` saved the local model and the 0.5B answered on the console (`The capital of France is Paris.`, 7 tokens, 10.1 tok/s with 1 thread).
- `/setup`, `1`, an OpenAI-compatible URL (another llm-os with the built-in 0.5B on the Linux builder, reached over the host network) and its API key: the key was shown as `*`, the model list came from `GET /models`, Enter took the first, and the answer streamed (`Red, Yellow, Blue`, 5 pieces in 0.4 s).
- After `VBoxManage controlvm <vm> reset` the guest said `hi again.` and went straight to the API chat. The key did not appear in `serial.log`.

| First screen | Local model | API | Next boot |
|---|---|---|---|
| ![](images/console-vbox-first-screen.png) | ![](images/console-vbox-chat-local.png) | ![](images/console-vbox-chat-api.png) | ![](images/console-vbox-second-boot.png) |

How the console works and how to drive it: [console.md](console.md).

## linux-min, the default kernel (2026-12-19)

Checked on the NucBox G3 (Intel N100, VirtualBox 7.2.22, Windows) with the reference configuration. The kernel is linux-min 6.18.68 (`scripts/build-linux-min.sh`, `bzImage` 3,154,944 bytes, sha256 `6a61b562…`), the initramfs is main `14e06f5` with the release AOT Flutter engine (27,779,838 bytes, sha256 `0c9f69cd…`). No kernel patches.

**How.** `scripts/run-virtualbox.ps1 -Threads 1 -HttpPort 18195 -VmName llmos-linuxmin-vbox -StateSubDir virtualbox-linuxmin`, the changed script of this branch run as is on the NucBox. It built the model disk and the BIOS GRUB ISO (34.3 MiB) in Docker, created the VM and booted it headless: `/healthz` 200 **25.7 s** after `startvm` (one boot). `VBoxManage showvminfo` of that VM: 3072 MB, 2 vCPUs, ICH9, BIOS, `boot1=dvd`, NVMe data disk, virtio NIC, VBoxVGA 16 MB, PAE and nested paging on, paravirt provider `default`. Then the same VM was booted three times with the GUI (`startvm --type gui`) by a measuring script that polled the serial log and `/healthz` every 100 ms, pressed keys with `VBoxManage controlvm keyboardputscancode`/`keyboardputstring` (the i8042 PS/2 path) and read `/v1/llmos/status` with the VM's API key. The owner's VM `llmos-nucboxg3-qwen05b-vbox-v020` kept running on the same 4-core host the whole time and was not touched.

| | Boot 1 | Boot 2 | Boot 3 |
|---|---:|---:|---:|
| First serial output (GRUB) | 20.62 | 23.28 | 19.39 |
| `/init` | 31.79 | 34.38 | 31.59 |
| `/healthz` 200 | 33.97 | 35.95 | 33.05 |
| **Flutter first frame** | **34.19** | **36.09** | **33.18** |
| **Model ready** | **40.33** | **42.27** | **39.83** |
| guest uptime: first frame / model ready | 5.41 / 10.91 | 5.40 / 11.10 | 4.63 / 11.39 |
| model load (`load_ms`) | 6069 | 6233 | 7496 |

Seconds from the `VBoxManage startvm` call, host clock. They include GRUB's 5 s menu wait; `startvm --type gui` itself took 16–20 s to return. For comparison (not the same run, so only a rough one): the Asterinas release-engine Flutter boot on the same configuration had its first frame at uptime 4.38 / 4.86 s ([flutter-ui.md](flutter-ui.md)), and Asterinas v0.2.0 loaded the same model in 13.2–14.6 s ([Window captures](#window-captures-2026-12-18)).

**Chat.** On the first screen Enter chose the built-in model (saved to the data disk, so boots 2 and 3 went straight to the chat). Then one English and one Korean question were typed into the Flutter chat (Korean with Shift+Space and 2-beolsik keys). All six answers were right: `The capital of France is Paris.` and `한국의 수도는 서울입니다.`

| Question in the Flutter chat | Boot 1 | Boot 2 | Boot 3 |
|---|---:|---:|---:|
| Enter → engine busy (host) | 1.70 s | 0.06 s | 0.04 s |
| first token after engine start (`prompt_ms`, guest), English, 36 tokens | 0.25 s | 0.30 s | 2.17 s |
| English answer complete after Enter (host) | 2.45 s | 2.74 s | 2.92 s |
| Korean (`prompt_ms`, 25 new tokens) / complete after Enter | 0.16 s / 1.90 s | 1.11 s / 1.93 s | 1.21 s / 2.10 s |

`prompt_ms` swings by a factor of 8 between boots while the total stays at 2–3 s; we did not find out why. Boot to first token is therefore given in parts and not as one number: the script waited about 1.2 s after model ready, 2 s after choosing and typed for about 1.5 s, so the first token came 5–7 s after model ready (47.2 / 47.5 / 46.9 s after `startvm`, script waits included).

Memory after the two questions (`/v1/llmos/status`): `beam.smp` RSS 685 MB, used 752–760 MB, not reclaimable 344–351 MB of 3005 MB; the Flutter process 28 MB RSS.

| First screen (boot 1) | English | Korean |
|---|---|---|
| ![](images/linux-min-vbox-1-home.png) | ![](images/linux-min-vbox-2-english.png) | ![](images/linux-min-vbox-3-korean.png) |

<sub>Captures of the VirtualBox window on the host screen (boot 1, nothing edited). Window captures of boots 2 and 3 failed (`CopyFromScreen`: the handle is invalid, the host screen had locked); their guest-display captures (`controlvm screenshotpng`) show the same screens.</sub>

**Re-check after the rebase onto v0.4.0-dev (2026-12-25).** Same NucBox G3 and VM (`llmos-linuxmin-vbox`, 3072 MB, 2 vCPUs, ICH9, BIOS, `rtcuseutc=on`), `run-virtualbox.ps1` of this branch (now with `--rtc-use-utc on`), `-Threads 1 -HttpPort 18195 -VmName llmos-linuxmin-vbox -StateSubDir virtualbox-linuxmin`. Kernel and initramfs rebuilt from this branch (`e443c33`) on linux-builder: `vmlinuz-min` 3,150,848 bytes (sha256 `6c2c5468…`), initramfs 27,909,940 bytes (sha256 `e1232824…`); `boot.iso` rebuilt (34.4 MiB). One headless boot: `/healthz` 200 **24.8 s** after `startvm`; guest uptime: listening 3.64 s, Flutter first frame 3.89 s, model ready 10.02 s (`load_ms=6598`); `clock=` on the boot line was the host's UTC time. One API chat (`What is the capital of France? One word.`, temperature 0) answered `Paris.` in 2.24 s. A guest-display capture showed the Flutter first screen with `ready qwen2.5-0.5b-instruct`. The VM was then switched off; no other VM was running.

### The guest clock under Hyper-V: `clocksource=acpi_pm`

Without a fix, linux-min's clock ran about 30 times too fast in some boots. On this host VirtualBox runs on Hyper-V (NEM). The kernel could not calibrate the TSC against the PIT and fell back to the HPET, which gave 25–37 MHz instead of the N100's 806.4 MHz (`tsc: Detected 25.227 MHz processor`, `37.446`, `28.157`, `27.843` in four boots with `ignore_loglevel`). Guest uptime and every duration then came out about 30 times too long: `model_ready uptime=292.63 load_ms=215979` and a chat answer with `prompt_ms` 53,667 that the host saw finish in 2.5 s. The first test boot happened to be right (uptime matched the host); the next one was not.

Tried once each, each with the chat check:

| Change | TSC | clocksource | Result |
|---|---|---|---|
| none | 25–37 MHz | `tsc-early` | wrong times in 3 of 4 boots |
| kernel `clocksource=acpi_pm` | 28 MHz | `acpi_pm` | times match the host |
| kernel `tsc=unstable` | 28 MHz | `hpet` | times match the host |
| VM `--paravirt-provider kvm` | 806.400 MHz | `kvm-clock` → `tsc` | times match the host |

The KVM paravirtual interface is the cleanest (right TSC frequency, fast vDSO clock), but it changes the reference VM's settings. The launcher therefore adds `clocksource=acpi_pm` to the linux-min command line and leaves the VM alone. The TSC frequency stays wrong with it, so the kernel's TSC-based short delays (`udelay`) are about 30 times too short (estimate from the kernel source, nothing failed because of it). The reported uptimes and `prompt_ms`/`gen_ms` of the three boots above are with `acpi_pm` and agree with the host clock. Real hardware calibrates its TSC normally, so `mkusb.sh` does not add it.

### Other differences from Asterinas

- Up to the Flutter first frame the screen is black with a cursor: the `/init` and `LLMOS` lines go to `/dev/console`, which is the serial port (the last `console=`). Asterinas mirrored them to the screen (patch `9006`). `mkusb.sh` has `CONSOLE=` to put them on the screen instead.
- `spare_cpu=last` is still used: the timer stall it avoids is in VirtualBox on Hyper-V, not in the kernel (not re-tested on linux-min).

## Known limits

- The built-in chat page cannot send the API key.
- The guest has no NTP and reads the hardware clock as UTC. `run-virtualbox.ps1` sets `--rtc-use-utc on` (also on an existing VM it starts); a VM made by hand must too, or signed admin tokens expire early (host east of UTC) or are accepted after they expired (west of UTC). The boot line `LLMOS listening ... clock=` shows the guest's clock ([admin-token](admin-token.ko.md) 5절).
- One vCPU is spent on the VirtualBox timer workaround. Without `spare_cpu=last`, more than one thread can hang (seen on Asterinas).
- linux-min needs `clocksource=acpi_pm` on VirtualBox under Hyper-V (above); the launcher adds it.
- `-Cpus` applies when a powered-off VM is started and defaults to `-Threads`; pass it explicitly to override the inference vCPU count. `-Threads` and `-Kernel` are written into `boot.iso`; delete `boot.iso` to change them or to pick up a new kernel.
