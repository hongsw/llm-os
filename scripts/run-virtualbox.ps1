[CmdletBinding()]
param(
    [ValidateSet('Start', 'Stop', 'Status')]
    [string]$Action = 'Start',
    [ValidateRange(1024, 65535)]
    [int]$HttpPort = 18180,
    [string]$BuildDir = 'build',
    [string]$VmName = 'llmos-nucboxg3-qwen05b-vbox',
    [string]$StateSubDir = 'virtualbox-nucboxg3-qwen05b',
    # llama.cpp threads in the guest (llmos.threads). Used when boot.iso is built.
    # -Threads 1 matches the reference VM in docs/virtualbox.md (2 vCPUs, 3072 MB,
    # ICH9, BIOS, NVMe data disk); the default 2 gives 3 vCPUs.
    [ValidateRange(1, 4)]
    [int]$Threads = 2,
    # Inference vCPUs. Defaults to -Threads; pass -Cpus to override. The VM gets
    # one more, kept idle by spare_cpu=last (see builder/asterinas-patches/9009).
    # Applied when a powered-off VM is started.
    [ValidateRange(1, 4)]
    [int]$Cpus = 2,
    # Extra kernel command line words (e.g. llmos.load=read). Written into boot.iso.
    [string]$ExtraCmdline = '',
    # linux-min (default): build/vmlinuz-min from scripts/build-linux-min.sh.
    # asterinas: build/asterinas/aster-nix-osdk-bin (patches 9002-9010).
    # Written into boot.iso; delete it to switch.
    [ValidateSet('linux-min', 'asterinas')]
    [string]$Kernel = 'linux-min'
)

$ErrorActionPreference = 'Stop'
$EffectiveCpus = if ($PSBoundParameters.ContainsKey('Cpus')) { $Cpus } else { $Threads }
$RepoRoot = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..'))
if ([System.IO.Path]::IsPathRooted($BuildDir)) {
    $BuildRoot = [System.IO.Path]::GetFullPath($BuildDir)
} else {
    $BuildRoot = [System.IO.Path]::GetFullPath((Join-Path $RepoRoot $BuildDir))
}

$OwnerMarker = 'llm-os VirtualBox small-model test, v1'
$StateDir = Join-Path $BuildRoot $StateSubDir
$OwnerFile = Join-Path $StateDir '.llmos-vbox-owner'
$ModelFileName = 'qwen2.5-0.5b-instruct-q4_k_m.gguf'
$ModelDir = Join-Path $BuildRoot 'models'
$ModelFile = Join-Path $ModelDir $ModelFileName
$ModelUrl = 'https://huggingface.co/Qwen/Qwen2.5-0.5B-Instruct-GGUF/resolve/9217f5db79a29953eb74d5343926648285ec7e67/qwen2.5-0.5b-instruct-q4_k_m.gguf'
$ModelHashFile = Join-Path $RepoRoot 'models/SHA256SUMS'
$ModelRaw = Join-Path $StateDir 'model.raw'
$ModelVdi = Join-Path $StateDir 'model.vdi'
$BootIso = Join-Path $StateDir 'boot.iso'
$SerialLog = Join-Path $StateDir 'serial.log'
$ApiKeyFile = Join-Path $StateDir 'api-key.txt'
$BootFirstPng = Join-Path $StateDir 'boot-first.png'
$BootAfterPng = Join-Path $StateDir 'boot-after.png'
$ScreenDir = Join-Path $StateDir 'screenshots'

$VBoxManage = (Get-Command VBoxManage.exe -ErrorAction SilentlyContinue).Source
if (-not $VBoxManage) {
    $candidate = Join-Path $env:ProgramFiles 'Oracle/VirtualBox/VBoxManage.exe'
    if (Test-Path -LiteralPath $candidate) { $VBoxManage = $candidate }
}
if (-not $VBoxManage) { throw 'VBoxManage.exe was not found; install Oracle VirtualBox 7.2 first.' }
$Docker = (Get-Command docker.exe -ErrorAction SilentlyContinue).Source
if (-not $Docker) { throw 'docker.exe was not found; start Docker Desktop with its Linux engine first.' }

function Invoke-VBox {
    param([string[]]$CliArgs)
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $output = & $VBoxManage @CliArgs 2>&1
        $code = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $prev
    }
    if ($code -ne 0) {
        throw "VBoxManage $($CliArgs -join ' ') failed with exit code $code.`n$($output -join "`n")"
    }
    return $output
}

function Invoke-Docker {
    param([string[]]$CliArgs)
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $output = & $Docker @CliArgs 2>&1
        $code = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $prev
    }
    if ($code -ne 0) {
        throw "docker $($CliArgs -join ' ') failed with exit code $code.`n$($output -join "`n")"
    }
    return $output
}

function Get-VmInfo {
    Invoke-VBox @('showvminfo', $VmName, '--machinereadable')
}

function Get-VmState {
    $info = Get-VmInfo
    $line = $info | Where-Object { $_ -match '^VMState=' } | Select-Object -First 1
    if (-not $line) { throw "VBoxManage did not report VMState for $VmName." }
    return ($line -replace '^VMState="?', '' -replace '"$', '')
}

function Assert-OwnedVm {
    if (-not (Test-Path -LiteralPath $OwnerFile)) {
        throw "Refusing to modify existing VM '$VmName': the dedicated ownership marker is missing at $OwnerFile."
    }
    if ((Get-Content -LiteralPath $OwnerFile -Raw).Trim() -ne $OwnerMarker) {
        throw "Refusing to modify existing VM '$VmName': the ownership marker does not match."
    }
    $info = Get-VmInfo
    $description = $info | Where-Object { $_ -match '^description=' } | Select-Object -First 1
    if (-not $description -or $description -notmatch [regex]::Escape($OwnerMarker)) {
        throw "Refusing to modify existing VM '$VmName': its VirtualBox description does not match the test marker."
    }
}

function Save-VBoxLog {
    $logPath = Join-Path $StateDir 'vbox.log'
    $log = & $VBoxManage showvminfo $VmName --log 0 2>&1
    $log | Set-Content -LiteralPath $logPath -Encoding UTF8
    Write-Host "VirtualBox log: $logPath"
    Get-Content -LiteralPath $logPath -Tail 35 | Write-Host
}

function Capture-Screenshot {
    param(
        [string]$Name,
        [string]$OutputPath = '',
        [int]$Retries = 10
    )
    if ($OutputPath) {
        $path = $OutputPath
        $dir = Split-Path -Parent $path
        if ($dir -and -not (Test-Path -LiteralPath $dir)) {
            New-Item -ItemType Directory -Force -Path $dir | Out-Null
        }
    } else {
        if (-not (Test-Path -LiteralPath $ScreenDir)) {
            New-Item -ItemType Directory -Path $ScreenDir | Out-Null
        }
        $path = Join-Path $ScreenDir $Name
    }
    $lastErr = $null
    for ($i = 0; $i -lt $Retries; $i++) {
        try {
            Invoke-VBox @('controlvm', $VmName, 'screenshotpng', $path, '0') | Out-Null
            if (Test-Path -LiteralPath $path) {
                Write-Host "VBox display screenshot: $path"
                return $path
            }
        } catch {
            $lastErr = $_
            Start-Sleep -Milliseconds 700
        }
    }
    throw $lastErr
}

function Ensure-ApiKey {
    if (-not (Test-Path -LiteralPath $ApiKeyFile)) {
        $bytes = New-Object byte[] 32
        $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
        try {
            $rng.GetBytes($bytes)
        } finally {
            $rng.Dispose()
        }
        $token = ([System.BitConverter]::ToString($bytes) -replace '-', '').ToLowerInvariant()
        [System.IO.File]::WriteAllText($ApiKeyFile, "$token`n", [System.Text.UTF8Encoding]::new($false))
        Write-Host "Generated Bearer API key file: $ApiKeyFile (secret not printed)"
    } else {
        Write-Host "Reusing Bearer API key file: $ApiKeyFile"
    }
}

function Ensure-ModelFile {
    if (-not (Test-Path -LiteralPath $ModelFile)) {
        New-Item -ItemType Directory -Force -Path $ModelDir | Out-Null
        $part = "$ModelFile.part"
        Write-Host "Downloading the pinned Qwen2.5-0.5B-Instruct Q4_K_M model."
        Invoke-WebRequest -UseBasicParsing -Uri $ModelUrl -OutFile $part
        Move-Item -LiteralPath $part -Destination $ModelFile
    }
    $line = Get-Content -LiteralPath $ModelHashFile | Where-Object { $_ -match ([regex]::Escape($ModelFileName) + '\s*$') } | Select-Object -First 1
    if (-not $line) { throw "No SHA-256 entry for $ModelFileName in $ModelHashFile." }
    $expected = ($line -split '\s+')[0].ToLowerInvariant()
    $actual = (Get-FileHash -LiteralPath $ModelFile -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($actual -ne $expected) { throw "Q4 model SHA-256 mismatch: expected $expected, got $actual." }
    Write-Host "Model SHA-256 verified: $actual"
}

function Ensure-ModelDisk {
    if (Test-Path -LiteralPath $ModelVdi) { return }
    Ensure-ApiKey
    if (-not (Test-Path -LiteralPath $ModelRaw)) {
        $pack = @'
set -eu
apk add --no-cache e2fsprogs e2fsprogs-extra >/dev/null 2>&1
mkdir -p /stage/models /stage/llmos
cp /src/qwen2.5-0.5b-instruct-q4_k_m.gguf /stage/models/
cp /api_key /stage/llmos/api_key
chmod 600 /stage/llmos/api_key
SIZE_MB=$(( $(du -sm /src | cut -f1) + 96 ))
OUT=/out/model.partial.raw
rm -f "$OUT"
truncate -s "${SIZE_MB}M" "$OUT"
mkfs.ext2 -q -F -b 4096 -L llmos-qwen05b -O ^dir_index,^resize_inode,^ext_attr -d /stage "$OUT"
dumpe2fs -h "$OUT" 2>/dev/null | grep -E 'volume name|Block count|Free blocks|features'
'@
        $pack = $pack -replace "`r`n", "`n"
        $packScript = Join-Path $StateDir 'pack-model.sh'
        [System.IO.File]::WriteAllText($packScript, $pack, [System.Text.UTF8Encoding]::new($false))
        $dockerArgs = @(
            'run', '--rm', '--platform', 'linux/amd64',
            '--mount', "type=bind,source=$ModelDir,target=/src,readonly",
            '--mount', "type=bind,source=$ApiKeyFile,target=/api_key,readonly",
            '--mount', "type=bind,source=$StateDir,target=/out",
            'alpine:3.22', 'sh', '/out/pack-model.sh'
        )
        Invoke-Docker $dockerArgs | Write-Host
        $partial = Join-Path $StateDir 'model.partial.raw'
        if (-not (Test-Path -LiteralPath $partial)) { throw 'Model disk packer completed without model.partial.raw.' }
        Move-Item -LiteralPath $partial -Destination $ModelRaw
    }
    $partialVdi = Join-Path $StateDir 'model.partial.vdi'
    if (Test-Path -LiteralPath $partialVdi) { Remove-Item -LiteralPath $partialVdi }
    Invoke-VBox @('convertfromraw', $ModelRaw, $partialVdi, '--format=VDI') | Write-Host
    Move-Item -LiteralPath $partialVdi -Destination $ModelVdi
}

function Ensure-BootDisk {
    if (Test-Path -LiteralPath $BootIso) { return }
    if ($Kernel -eq 'asterinas') {
        $kernelFile = Join-Path $BuildRoot 'asterinas/aster-nix-osdk-bin'
        $buildHint = 'scripts/build.sh kernel-asterinas'
    } else {
        $kernelFile = Join-Path $BuildRoot 'vmlinuz-min'
        $buildHint = 'scripts/build-linux-min.sh'
    }
    $initramfs = Join-Path $BuildRoot 'initramfs.cpio.gz'
    foreach ($file in @($kernelFile, $initramfs)) {
        if (-not (Test-Path -LiteralPath $file)) { throw "Missing $file; build it first with scripts/build.sh initramfs and $buildHint." }
    }

    $stage = Join-Path $StateDir 'boot-stage'
    $isoRoot = Join-Path $stage 'iso'
    New-Item -ItemType Directory -Force -Path (Join-Path $isoRoot 'boot/grub') | Out-Null
    $kernelCopy = Join-Path $isoRoot 'kernel'
    Copy-Item -LiteralPath $kernelFile -Destination $kernelCopy -Force
    Copy-Item -LiteralPath $initramfs -Destination (Join-Path $isoRoot 'initramfs.cpio.gz') -Force
    [byte[]]$header = [System.IO.File]::ReadAllBytes($kernelCopy)
    if ($Kernel -eq 'asterinas') {
        if ($header.Length -lt 20 -or $header[0] -ne 0x7f -or $header[1] -ne 0x45 -or $header[2] -ne 0x4c -or $header[3] -ne 0x46) {
            throw 'The Asterinas kernel artifact is not an ELF image.'
        }
        $machine = [int]$header[18] -bor ([int]$header[19] -shl 8)
        if ($machine -eq 3) {
            $header[18] = 62
            $header[19] = 0
            [System.IO.File]::WriteAllBytes($kernelCopy, $header)
        } elseif ($machine -ne 62) {
            throw "Unexpected ELF e_machine=$machine; expected EM_386 (3) or EM_X86_64 (62)."
        }
        $load = @'
    echo 'Loading Asterinas kernel (multiboot2)...'
    multiboot2 /kernel console=ttyS0 earlycon loglevel=error ip=dhcp uniapp.mode=app uniapp.data=auto spare_cpu=last llmos.threads=__THREADS__ __EXTRA__
    echo 'Loading initramfs.cpio.gz...'
    module2 --nounzip /initramfs.cpio.gz
'@
    } else {
        # bzImage: "HdrS" at offset 514.
        if ($header.Length -lt 520 -or [System.Text.Encoding]::ASCII.GetString($header, 514, 4) -ne 'HdrS') {
            throw "$kernelFile is not a Linux bzImage."
        }
        # clocksource=acpi_pm: under Hyper-V (NEM) the kernel's TSC calibration
        # against the emulated PIT/HPET fails and lands at 25-40 MHz instead of
        # the N100's 806 MHz, so guest time runs ~30x fast (docs/virtualbox.md).
        $load = @'
    echo 'Loading linux-min kernel...'
    linux /kernel console=tty0 console=ttyS0 quiet loglevel=3 rdinit=/init clocksource=acpi_pm ip=dhcp uniapp.mode=app uniapp.data=auto spare_cpu=last llmos.threads=__THREADS__ __EXTRA__
    echo 'Loading initramfs.cpio.gz...'
    initrd /initramfs.cpio.gz
'@
    }

    $grubCfg = @'
serial --unit=0 --speed=115200
terminal_input serial console
terminal_output serial console
set timeout=5
set default=0
insmod all_video
menuentry 'llm-os Qwen2.5-0.5B' {
    set gfxpayload=800x600x32
__LOAD__
    echo 'Booting llm-os...'
    boot
}
'@
    $grubCfg = $grubCfg.Replace('__LOAD__', $load.TrimEnd())
    [System.IO.File]::WriteAllText((Join-Path $isoRoot 'boot/grub/grub.cfg'), ($grubCfg.Replace('__THREADS__', "$Threads").Replace('__EXTRA__', $ExtraCmdline) -replace "`r`n", "`n"), [System.Text.UTF8Encoding]::new($false))

    $image = @'
set -eu
apk add --no-cache grub grub-bios xorriso >/dev/null 2>&1
OUT=/out/boot.partial.iso
rm -f "$OUT"
grub-mkrescue -o "$OUT" /w/iso >/tmp/mkrescue.log 2>&1 || { cat /tmp/mkrescue.log; exit 1; }
ls -lh "$OUT"
'@
    $image = $image -replace "`r`n", "`n"
    $imageScript = Join-Path $stage 'build-boot.sh'
    [System.IO.File]::WriteAllText($imageScript, $image, [System.Text.UTF8Encoding]::new($false))
    $dockerArgs = @(
        'run', '--rm', '--platform', 'linux/amd64',
        '--mount', "type=bind,source=$stage,target=/w",
        '--mount', "type=bind,source=$StateDir,target=/out",
        'alpine:3.22', 'sh', '/w/build-boot.sh'
    )
    Invoke-Docker $dockerArgs | Write-Host
    $partial = Join-Path $StateDir 'boot.partial.iso'
    if (-not (Test-Path -LiteralPath $partial)) { throw 'BIOS GRUB ISO builder completed without boot.partial.iso.' }
    Move-Item -LiteralPath $partial -Destination $BootIso
}

function Ensure-OwnedStateDir {
    if (Test-Path -LiteralPath $StateDir) {
        if (-not (Test-Path -LiteralPath $OwnerFile)) {
            throw "Refusing to use existing directory without ownership marker: $StateDir"
        }
        if ((Get-Content -LiteralPath $OwnerFile -Raw).Trim() -ne $OwnerMarker) {
            throw "Refusing to use $StateDir because its ownership marker does not match."
        }
    } else {
        New-Item -ItemType Directory -Path $StateDir | Out-Null
        Set-Content -LiteralPath $OwnerFile -Value $OwnerMarker -Encoding ASCII
    }
}

function Start-ValidationVm {
    $registered = Invoke-VBox @('list', 'vms')
    $pattern = '^"' + [regex]::Escape($VmName) + '"'
    $exists = @($registered | Where-Object { $_ -match $pattern }).Count -gt 0

    if ($exists) {
        Assert-OwnedVm
        # Rebuild the boot ISO if it was removed to pick up a new kernel or -Kernel.
        if ((Get-VmState) -notin @('running', 'paused', 'saved')) {
            # A VM created before the spare vCPU existed needs the extra one,
            # and one created before the UTC hardware clock needs that too.
            Invoke-VBox @('modifyvm', $VmName, '--cpus', "$($EffectiveCpus + 1)", '--rtc-use-utc', 'on') | Write-Host
            Ensure-BootDisk
        }
    } else {
        Ensure-OwnedStateDir
        if (Get-NetTCPConnection -State Listen -LocalPort $HttpPort -ErrorAction SilentlyContinue) {
            throw "Host TCP port $HttpPort is already listening; choose another -HttpPort."
        }
        Ensure-ModelFile
        Ensure-ModelDisk
        Ensure-BootDisk

        $createArgs = @('createvm', '--name', $VmName, '--basefolder', $StateDir, '--ostype', 'Other_64', '--register')
        Invoke-VBox $createArgs | Write-Host
        $description = "$OwnerMarker; model=Qwen2.5-0.5B-Instruct-Q4_K_M; port=127.0.0.1:$HttpPort"
        $natRule = "llmos-chat,tcp,127.0.0.1,$HttpPort,,8080"
        $modifyArgs = @(
            'modifyvm', $VmName,
            '--description', $description,
            '--memory', '3072', '--cpus', "$($EffectiveCpus + 1)", '--vram', '16',
            '--chipset', 'ich9', '--firmware', 'bios', '--cpu-profile', 'host',
            '--boot1', 'dvd', '--boot2', 'none', '--boot3', 'none', '--boot4', 'none',
            '--acpi', 'on', '--ioapic', 'on', '--x86-long-mode', 'on', '--x86-pae', 'on',
            # The guest reads the hardware clock as UTC (no NTP, no time zone).
            # VirtualBox keeps it in host local time unless told otherwise, and
            # signed admin tokens then expire or start early by the zone offset
            # (docs/admin-token.ko.md 5절).
            '--rtc-use-utc', 'on',
            '--nic1', 'nat', '--nictype1', 'virtio', '--natpf1', $natRule,
            '--uart1', '0x3F8', '4', '--uartmode1', 'file', $SerialLog,
            '--audio-enabled', 'off', '--clipboard-mode', 'disabled', '--drag-and-drop', 'disabled'
        )
        Invoke-VBox $modifyArgs | Write-Host
        Invoke-VBox @('storagectl', $VmName, '--name', 'Boot SATA', '--add', 'sata', '--controller', 'IntelAhci', '--portcount', '1', '--bootable', 'on') | Write-Host
        Invoke-VBox @('storageattach', $VmName, '--storagectl', 'Boot SATA', '--port', '0', '--device', '0', '--type', 'dvddrive', '--medium', $BootIso) | Write-Host
        Invoke-VBox @('storagectl', $VmName, '--name', 'Model NVMe', '--add', 'pcie', '--controller', 'NVMe', '--portcount', '1', '--bootable', 'off') | Write-Host
        Invoke-VBox @('storageattach', $VmName, '--storagectl', 'Model NVMe', '--port', '0', '--device', '0', '--type', 'hdd', '--medium', $ModelVdi) | Write-Host
    }

    $state = Get-VmState
    if ($state -notin @('running', 'paused')) {
        $startedAt = [DateTime]::UtcNow
        Invoke-VBox @('startvm', $VmName, '--type', 'headless') | Write-Host
    } else {
        $startedAt = $null
    }
    if ((Get-VmState) -eq 'paused') { Invoke-VBox @('controlvm', $VmName, 'resume') | Out-Null }

    if (-not (Test-Path -LiteralPath $ScreenDir)) { New-Item -ItemType Directory -Path $ScreenDir | Out-Null }
    Start-Sleep -Seconds 2
    Capture-Screenshot -OutputPath $BootFirstPng | Out-Null
    Copy-Item -LiteralPath $BootFirstPng -Destination (Join-Path $ScreenDir 'boot-screen.png') -Force
    $firstHash = (Get-FileHash -LiteralPath $BootFirstPng -Algorithm SHA256).Hash
    $afterCaptured = $false

    $uri = "http://127.0.0.1:$HttpPort/healthz"
    $deadline = [DateTime]::UtcNow.AddMinutes(10)
    $ready = $false
    $polls = 0
    while ([DateTime]::UtcNow -lt $deadline) {
        if ((Get-VmState) -ne 'running') {
            Save-VBoxLog
            throw "VM '$VmName' stopped before $uri became healthy."
        }
        $polls++
        if (-not $afterCaptured -and $polls -ge 4) {
            $tmpPng = Join-Path $StateDir 'boot-probe.png'
            try {
                Capture-Screenshot -OutputPath $tmpPng | Out-Null
                $probeHash = (Get-FileHash -LiteralPath $tmpPng -Algorithm SHA256).Hash
                if ($probeHash -ne $firstHash -or $polls -ge 10) {
                    Move-Item -LiteralPath $tmpPng -Destination $BootAfterPng -Force
                    $afterCaptured = $true
                } else {
                    Remove-Item -LiteralPath $tmpPng -Force -ErrorAction SilentlyContinue
                }
            } catch { }
        }
        try {
            $response = Invoke-WebRequest -UseBasicParsing -Uri $uri -TimeoutSec 4
            if ($response.StatusCode -eq 200) { $ready = $true; break }
        } catch { }
        Start-Sleep -Seconds 2
    }
    if (-not $ready) {
        try { Capture-Screenshot -OutputPath $BootAfterPng | Out-Null } catch { }
        Save-VBoxLog
        throw "Timed out waiting for $uri. VM state: $(Get-VmState)."
    }

    Capture-Screenshot -OutputPath $BootAfterPng | Out-Null
    Copy-Item -LiteralPath $BootAfterPng -Destination (Join-Path $ScreenDir 'guest-ready.png') -Force
    $elapsed = if ($startedAt) { [math]::Round(([DateTime]::UtcNow - $startedAt).TotalSeconds, 1) } else { 'already running' }
    Write-Host "VM: $VmName ($Kernel kernel, VirtualBox BIOS, 3072 MiB, NAT 127.0.0.1:$HttpPort -> guest:8080)"
    Write-Host "Health: $uri = $($response.StatusCode); ready after $elapsed seconds."
    Write-Host "Built-in chat: http://127.0.0.1:$HttpPort/"
    Write-Host "Bearer API key file: $ApiKeyFile"
    Write-Host "Serial log: $SerialLog"
}

if ($Action -eq 'Status' -or $Action -eq 'Stop') {
    $registered = Invoke-VBox @('list', 'vms')
    $pattern = '^"' + [regex]::Escape($VmName) + '"'
    if (-not (@($registered | Where-Object { $_ -match $pattern }).Count)) {
        throw "Dedicated VM '$VmName' is not registered."
    }
    Assert-OwnedVm
    if ($Action -eq 'Status') {
        Invoke-VBox @('showvminfo', $VmName) | Write-Host
        exit 0
    }
    if ((Get-VmState) -eq 'running') {
        Invoke-VBox @('controlvm', $VmName, 'acpipowerbutton') | Write-Host
        Write-Host 'Sent ACPI shutdown to the dedicated validation VM; it is not force-powered off.'
    } else {
        Write-Host "VM '$VmName' is already $(Get-VmState)."
    }
    exit 0
}

if (-not (Test-Path -LiteralPath (Join-Path $BuildRoot 'initramfs.cpio.gz'))) {
    throw "Missing $BuildRoot/initramfs.cpio.gz; run scripts/build.sh initramfs first."
}
$dockerOs = (Invoke-Docker @('info', '--format', '{{.OSType}}') | Out-String).Trim()
if ($dockerOs -ne 'linux') { throw "Docker Desktop must use its Linux/WSL2 engine; docker info reported '$dockerOs'." }
Start-ValidationVm
