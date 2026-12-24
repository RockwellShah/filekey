# A security key on a Windows whose passkey library is older (version 7): how does it say that a new passkey can do PRF?
using namespace System.Windows.Automation
$ErrorActionPreference = "Continue"
[Console]::OutputEncoding = [Text.Encoding]::UTF8
. "$PSScriptRoot/see.ps1"
Add-Type -Path "$PSScriptRoot/webauthn.cs"
$pin = "1234"
$v = Get-ItemProperty "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion"
Write-Host "$($v.ProductName) $($v.DisplayVersion) $($v.CurrentBuild).$($v.UBR), API $([Hello]::WebAuthNGetApiVersionNumber())"
$setup = "$env:TEMP\usbip-setup.exe"
Invoke-WebRequest "https://github.com/vadimgrn/usbip-win2/releases/download/v.0.9.8.1/USBip-0.9.8.1-x64.exe" -OutFile $setup
if ((Get-FileHash $setup).Hash -ne "38CAD6D4432B52D5BB9409D9AD03B72FDFFC4ADA4CD3A48FBECA1A2752A8518A") { Say "another file"; exit 0 }
$going = Start-Process $setup "/VERYSILENT", "/SUPPRESSMSGBOXES", "/NORESTART" -PassThru
[void] $going.Handle
[void] $going.WaitForExit(120000)
Clear-Desktop
$said = "$env:TEMP\key.txt"
$key = Start-Process "$PSScriptRoot/../../built/usb_key.exe" "pin" -PassThru -NoNewWindow -RedirectStandardOutput $said -RedirectStandardError "$said.err"
[void] $key.Handle
Start-Sleep 1
$usbip = "$env:ProgramFiles\USBip\usbip.exe"
& $usbip attach -r 127.0.0.1 -b 1-1 2>&1 | Out-String | Write-Host
[void] (Until "Windows to see the key" { Get-PnpDevice -PresentOnly | Where-Object { $_.FriendlyName -eq "HID-compliant fido" } })
Start-Sleep 1
. "$PSScriptRoot/asks.ps1"
$ways = [ordered] @{
    "as FileKey: v6, PRF and hmac-secret" = "-Version 6 -Enable -Extension"
    "v6, only PRF" = "-Version 6 -Enable"
    "v6, only hmac-secret" = "-Version 6 -Extension"
    "v5, hmac-secret" = "-Version 5 -Extension"
    "v7, PRF and hmac-secret" = "-Version 7 -Enable -Extension"
    "v7, only PRF" = "-Version 7 -Enable"
}
foreach ($way in $ways.Keys) {
    $id = @(Ask $way ("-Do create -Name key " + $ways[$way]).Split(" "))[-1]
    if ($id) { [void] (Ask "sign in for the key of: $way" @("-Do", "signin", "-Id", $id, "-Version", "6", "-Salted")) }
}
& $usbip detach -a 2>&1 | Out-String | Write-Host
if (-not $key.HasExited) { $key.Kill() }
Write-Host "THE KEY`n$(Get-Content $said, "$said.err" -Raw)"
exit 0
