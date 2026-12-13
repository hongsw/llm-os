# Windows VirtualBox validation

This path boots the x86-64 Asterinas guest in Oracle VirtualBox 7.2. It does not use QEMU. VirtualBox's boot device model is disk/optical/network; the repository's QEMU `-kernel` path is therefore wrapped in a small BIOS GRUB ISO that loads the Asterinas Multiboot2 ELF and initramfs. VirtualBox needs the `9002`–`9007` kernel patches in `builder/asterinas-patches/`.

## Requirements and outputs

- Windows 11 x64, Docker Desktop with its Linux/WSL2 engine, and Oracle VirtualBox 7.2.
- `build/asterinas/aster-nix-osdk-bin` and `build/initramfs.cpio.gz`, produced by `scripts/build.sh all` from Git Bash or an x86-64 Linux shell.
- Only Qwen2.5-0.5B-Instruct GGUF Q4_K_M is used. The launcher downloads the pinned Hugging Face revision if needed and verifies it against `models/SHA256SUMS`; it never selects the 7B model.

The launcher is `scripts/run-virtualbox.ps1`. It creates only the VM `llmos-nucboxg3-qwen05b-vbox` under `build/virtualbox-nucboxg3-qwen05b/`. Its defaults are 3 GiB RAM, 2 vCPUs, BIOS firmware, an ICH9 chipset, a GRUB boot ISO, and a separate NVMe model disk. NAT forwards only host loopback `127.0.0.1:18180` to guest port `8080`. Choose a different `-HttpPort` if 18180 is occupied. The script refuses to modify an existing VM unless its name, description, and local ownership marker identify this validation VM.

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

Verified on 2026-12-13 (Intel N100, 2 vCPUs): `/healthz` 200 after 27 s, model ready after about 60 s of loading.

## Boot stages

One boot on an Intel N100, timed on the host from the first serial output:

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

## Known limits

- The built-in chat page cannot send the API key.
- `-Threads 2` stalls while loading the model; the default is 1.
