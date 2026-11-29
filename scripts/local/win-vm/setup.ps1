# Windows の VM(just win-vm)の最初のログインで、autounattend.xml の FirstLogonCommands から動く(管理者の権限)。
# OpenSSH サーバーを入れて鍵でつなげるようにし、眠らないようにする。終わったら C:\agent-host\setup.done を置く。
# 何度動かしてもよい(手で直したあとに、ssh でなく画面から動かしなおせる)。
$ErrorActionPreference = 'Stop'
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$dest = 'C:\agent-host'
New-Item -ItemType Directory -Force $dest | Out-Null
Start-Transcript -Append "$dest\setup.log" | Out-Null

# 画面を消さない・眠らない(画面を撮って確かめるため)
powercfg /change standby-timeout-ac 0
powercfg /change monitor-timeout-ac 0
powercfg /hibernate off

# 更新で勝手に再起動しない(試験の途中で落ちないように。更新そのものは止めない)
$au = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate\AU'
New-Item -Force $au | Out-Null
Set-ItemProperty $au NoAutoRebootWithLoggedOnUsers 1 -Type DWord

# OpenSSH サーバー。win-vm.sh が置いた Win32-OpenSSH の MSI で入れる(サーバーだけ。クライアントは Windows に元からある)。
# MSI がなければ機能の追加で入れる(Windows Update から取る。入れたばかりの VM では 100 分かかった)
$msi = Get-ChildItem "$here\OpenSSH-Win64-*.msi" -ErrorAction SilentlyContinue | Select-Object -First 1
if ($msi) {
    if (-not (Get-Service sshd -ErrorAction SilentlyContinue)) {
        $p = Start-Process msiexec.exe -Wait -PassThru -ArgumentList '/i', "`"$($msi.FullName)`"", '/qn', '/norestart', 'ADDLOCAL=Server'
        if ($p.ExitCode -ne 0) { throw "msiexec が $($p.ExitCode) で終わった" }
    }
} else {
    $cap = Get-WindowsCapability -Online -Name 'OpenSSH.Server*' | Select-Object -First 1
    if ($cap.State -ne 'Installed') { Add-WindowsCapability -Online -Name $cap.Name | Out-Null }
}
New-Item -Force 'HKLM:\SOFTWARE\OpenSSH' | Out-Null
Set-ItemProperty 'HKLM:\SOFTWARE\OpenSSH' DefaultShell 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe'
# 管理者の鍵は administrators_authorized_keys に置き、Administrators と SYSTEM だけが読めるようにする(sshd が求める)
$keys = 'C:\ProgramData\ssh\administrators_authorized_keys'
New-Item -ItemType Directory -Force 'C:\ProgramData\ssh' | Out-Null
Copy-Item -Force "$here\authorized_keys" $keys
icacls $keys /inheritance:r /grant '*S-1-5-32-544:F' /grant '*S-1-5-18:F' | Out-Null
Set-Service sshd -StartupType Automatic
Start-Service sshd
# QEMU の NAT は公衆のネットワークに見えることがあるので、どのプロファイルでも 22 を開ける
if (Get-NetFirewallRule -Name 'OpenSSH-Server-In-TCP' -ErrorAction SilentlyContinue) {
    Set-NetFirewallRule -Name 'OpenSSH-Server-In-TCP' -Enabled True -Profile Any
} else {
    New-NetFirewallRule -Name 'OpenSSH-Server-In-TCP' -DisplayName 'OpenSSH Server (sshd)' -Direction Inbound `
        -Protocol TCP -LocalPort 22 -Action Allow -Profile Any | Out-Null
}

Set-Content "$dest\setup.done" (Get-Date -Format o)
Stop-Transcript | Out-Null
