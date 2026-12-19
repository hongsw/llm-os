# nerves/virtualbox.ps1 -Boots N -Disk <name> [-BaseUrl http://host:port]
# Boots the llm-os Nerves disk (docs/base-nerves.md) in VirtualBox with the
# reference VM's size (3072 MB, 2 vCPU, ICH9, BIOS), but with the devices the
# official Nerves system has drivers for: a VirtIO (virtio-scsi) controller
# and a virtio-net NIC. Needs <Disk>.img (fwup raw disk) and model.raw (the
# ext2 model volume) in C:\Users\<you>\llmos-nerves-vbox, or a tarball of
# them (-Tgz) at -BaseUrl. Creates only the VM llmos-nerves-vbox. Per boot it
# logs, in seconds since `startvm`, the same serial milestones as
# scripts/nerves-boot-test.py, the first /healthz 200, then one chat request.
param([int]$Boots = 3, [string]$Disk = 'nerves-disk', [string]$Tgz = 'nerves-vbox.tgz', [string]$BaseUrl = '')
$ErrorActionPreference = 'Continue'
$VB = 'C:\Program Files\Oracle\VirtualBox\VBoxManage.exe'
$D = Join-Path $env:USERPROFILE 'llmos-nerves-vbox'; $VM = 'llmos-nerves-vbox'; $Port = 18181
New-Item -ItemType Directory -Force $D | Out-Null; Set-Location $D
$log = "$D\run.log"; function L($m) { "$(Get-Date -Format o) $m" | Tee-Object -Append $log }
L "vbox $(& $VB --version)"
if (-not (Test-Path "$Disk.img") -and -not (Test-Path "$Disk.vdi")) {
  if (-not $BaseUrl) { throw "no $Disk.img here; give -BaseUrl" }
  curl.exe -s -o $Tgz "$BaseUrl/$Tgz"; tar xzf $Tgz; Remove-Item $Tgz }
if (-not (Test-Path "$Disk.vdi")) { & $VB convertfromraw "$Disk.img" "$Disk.vdi" --format VDI 2>&1 | ForEach-Object { L $_ } }
if (-not (Test-Path model.vdi)) { & $VB convertfromraw model.raw model.vdi --format VDI 2>&1 | ForEach-Object { L $_ } }
& $VB list runningvms | ForEach-Object { L "running: $_" }
if (-not ((& $VB list vms) -match "`"$VM`"")) {
  & $VB createvm --name $VM --ostype Linux_64 --register --basefolder $D 2>&1 | ForEach-Object { L $_ }
  & $VB modifyvm $VM --description 'llm-os Nerves comparison (docs/base-nerves.md)' --memory 3072 --cpus 2 --chipset ich9 --firmware bios `
    --ioapic on --nic1 nat --nictype1 virtio --natpf1 "http,tcp,127.0.0.1,$Port,,8080" `
    --uart1 0x3F8 4 --uartmode1 file "$D\serial.log" --boot1 disk --boot2 none --boot3 none --boot4 none --audio-enabled off 2>&1 | ForEach-Object { L $_ }
  & $VB storagectl $VM --name vio --add virtio --controller VirtIO --bootable on 2>&1 | ForEach-Object { L $_ }
  & $VB storageattach $VM --storagectl vio --port 0 --device 0 --type hdd --medium "$D\nerves-disk.vdi" 2>&1 | ForEach-Object { L $_ }
  & $VB storageattach $VM --storagectl vio --port 1 --device 0 --type hdd --medium "$D\model.vdi" 2>&1 | ForEach-Object { L $_ }
}
& $VB storageattach $VM --storagectl vio --port 0 --device 0 --type hdd --medium "$D\$Disk.vdi" 2>&1 | ForEach-Object { L $_ }
L "disk $Disk"
for ($i = 1; $i -le $Boots; $i++) {
  Remove-Item "$D\serial.log" -ErrorAction SilentlyContinue
  $t0 = Get-Date; $sw = [Diagnostics.Stopwatch]::StartNew(); $r = [ordered]@{ boot = $i }
  & $VB startvm $VM --type headless 2>&1 | ForEach-Object { L $_ }
  $r.startvm_returned = $sw.Elapsed.TotalSeconds
  $marks = [ordered]@{ grub = 'Booting partition A'; kernel = 'Run /sbin/init'; fw = '\[llmos_fw\] uptime'; listening = 'LLMOS listening';
    ready = 'LLMOS model_ready'; first_token = 'LLMOS first_token'; selftest = 'LLMOS selftest\s+done' }
  while ($sw.Elapsed.TotalSeconds -lt 300 -and -not $r.Contains('selftest')) {
    if (-not $r.Contains('healthz')) { try { if ((Invoke-WebRequest -UseBasicParsing -TimeoutSec 1 "http://127.0.0.1:$Port/healthz").StatusCode -eq 200) { $r.healthz = $sw.Elapsed.TotalSeconds } } catch {} }
    if (Test-Path "$D\serial.log") { $s = Get-Content -Raw "$D\serial.log" -ErrorAction SilentlyContinue
      foreach ($k in $marks.Keys) { if (-not $r.Contains($k) -and $s -match $marks[$k]) { $r[$k] = $sw.Elapsed.TotalSeconds } } }
    Start-Sleep -Milliseconds 100
  }
  try {
    $body = '{"stream":false,"max_tokens":16,"temperature":0,"messages":[{"role":"user","content":"What is the capital of France? Answer with one word."}]}'
    $t = $sw.Elapsed.TotalSeconds
    $res = Invoke-RestMethod -Method Post -ContentType 'application/json' -Body $body -TimeoutSec 60 "http://127.0.0.1:$Port/v1/chat/completions"
    $r.chat_s = $sw.Elapsed.TotalSeconds - $t; $r.answer = $res.choices[0].message.content
    $st = Invoke-RestMethod -TimeoutSec 5 "http://127.0.0.1:$Port/v1/llmos/status"
    $m = $st.memory.meminfo_kb; $r.used_mb = [int](($m.MemTotal - $m.MemFree) / 1024); $r.nonreclaim_mb = [int](($m.MemTotal - $m.MemAvailable) / 1024)
    $r.gen_tps = $st.engine.last_generation.completion_tokens_per_s
  } catch { $r.error = "$_"; try { $r.status_after_error = (Invoke-RestMethod -TimeoutSec 5 "http://127.0.0.1:$Port/v1/llmos/status").engine | ConvertTo-Json -Compress -Depth 3 } catch { $r.status_after_error = "$_" } }
  L ("RESULT " + ($r | ConvertTo-Json -Compress))
  Copy-Item "$D\serial.log" "$D\serial-$Disk-$i.log" -ErrorAction SilentlyContinue
  $j = Start-Job -ArgumentList $VB, $VM { param($vb, $vm) & $vb controlvm $vm poweroff 2>&1 }
  if (-not (Wait-Job $j -Timeout 30)) {
    L "poweroff hung; stopping VBoxHeadless started by this boot"
    Get-Process VBoxHeadless -ErrorAction SilentlyContinue | Where-Object { $_.StartTime -ge $t0 } | Stop-Process -Force
  }
  Start-Sleep -Seconds 5; L ("state " + (& $VB showvminfo $VM --machinereadable | Select-String 'VMState='))
}
L 'DONE'
