# The security key in software, plugged into this Windows by USB/IP. What does Windows ask it for, when it saves a passkey and wants its key?
using namespace System.Windows.Automation
$ErrorActionPreference = "Continue"
[Console]::OutputEncoding = [Text.Encoding]::UTF8
$try = "$PSScriptRoot/../try"
. "$try/see.ps1"
Add-Type -Path "$try/webauthn.cs"
. "$try/asks.ps1"
Clear-Desktop
$setup = "$env:TEMP\usbip-setup.exe"
Invoke-WebRequest "https://github.com/vadimgrn/usbip-win2/releases/download/v.0.9.8.1/USBip-0.9.8.1-x64.exe" -OutFile $setup
if ((Get-FileHash $setup).Hash -ne "38CAD6D4432B52D5BB9409D9AD03B72FDFFC4ADA4CD3A48FBECA1A2752A8518A") { Say "another file"; exit 0 }
$going = Start-Process $setup "/VERYSILENT", "/SUPPRESSMSGBOXES", "/NORESTART" -PassThru
[void] $going.Handle
[void] $going.WaitForExit(120000)
Say "the drivers: $($going.HasExited) $($going.ExitCode)"
Photo "drivers"
Tree "Security|Setup"
$folder = (New-Item -ItemType Directory "C:\FileKey" -Force).FullName
[void] (Until "the key's program" { Invoke-WebRequest "http://10.0.2.2:8000/usb_key.exe" -OutFile "$folder\usb_key.exe"; Test-Path "$folder\usb_key.exe" } 60)
$said = "$env:TEMP\key.txt"
$key = Start-Process "$folder\usb_key.exe" "pin" -PassThru -NoNewWindow -RedirectStandardOutput $said -RedirectStandardError "$said.err"
[void] $key.Handle
Start-Sleep 1
$usbip = "$env:ProgramFiles\USBip\usbip.exe"
& $usbip attach -r 127.0.0.1 -b 1-1 2>&1 | Out-String | Write-Host
[void] (Until "Windows to see the key" { Get-PnpDevice -PresentOnly | Where-Object { $_.FriendlyName -eq "HID-compliant fido" } })
Start-Sleep 1
$pin = "1234"
$since = Get-Date
$id = @(Ask "create on the key" "-Do create -Name key -Version 8 -Enable -Extension -Eval".Split(" "))[-1]
if ($id) { [void] (Ask "sign in with the key" @("-Do", "signin", "-Id", $id, "-Version", "6", "-Salted")) }
Get-WinEvent -FilterHashtable @{ LogName = "Microsoft-Windows-WebAuthN/Operational"; StartTime = $since } -Oldest -ErrorAction Ignore |
    Where-Object { $_.Message -match "Cbor|Request|Usb" } | ForEach-Object { Write-Host "  EVENT $($_.Id): $(($_.Message -replace "\s+", " ") -replace "^(.{1200}).*", '$1')" }
& $usbip detach -a 2>&1 | Out-String | Write-Host
if (-not $key.HasExited) { $key.Kill() }
Write-Host "THE KEY`n$(Get-Content $said, "$said.err" -Raw)"
exit 0
