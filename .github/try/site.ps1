# The website in a browser on Windows 11, with a security key in software: as it is live, and as it is going to be.
using namespace System.Windows.Automation
param([string] $Program, [string] $Browser, [string] $Site)
$ErrorActionPreference = "Continue"
[Console]::OutputEncoding = [Text.Encoding]::UTF8
. "$PSScriptRoot/see.ps1"
$pin = "1234"
$setup = "$env:TEMP\usbip-setup.exe"
Invoke-WebRequest "https://github.com/vadimgrn/usbip-win2/releases/download/v.0.9.8.1/USBip-0.9.8.1-arm64.exe" -OutFile $setup
if ((Get-FileHash $setup).Hash -ne "cab7ff97f79275eeb5c5b8bb2eb3111ff6b6c4eead07d9bec9be5bd1e3a35800") { throw "another file" }
$going = Start-Process $setup "/VERYSILENT", "/SUPPRESSMSGBOXES", "/NORESTART" -PassThru
[void] $going.Handle
Push-Location "$PSScriptRoot/../../reference/e2e"
npm ci --no-audit --no-fund 2>&1 | Select-Object -Last 3 | Out-String | Write-Host
Pop-Location
$gecko = "none"
if ($Browser -eq "firefox") {
    $gecko = Get-ChildItem "$env:GeckoWebDriver", "C:\SeleniumWebDrivers", "C:\ProgramData\chocolatey\bin" -Filter geckodriver.exe -Recurse -ErrorAction Ignore | Select-Object -First 1 -ExpandProperty FullName
}
[void] $going.WaitForExit(120000)
Clear-Desktop
$usbip = "$env:ProgramFiles\USBip\usbip.exe"
$n = 0
foreach ($case in "live pin", "new pin", "new no-prf", "new pin") {
    $where, $kind = $case -split " "
    if ($where -eq "new" -and -not $server) {
        certutil -f -addstore Root "$Site\trial\root.crt" | Out-String | Write-Host
        Add-Content "$env:SystemRoot\System32\drivers\etc\hosts" "`r`n127.0.0.1 filekey.app"
        ipconfig /flushdns | Out-Null
        $server = Start-Process node "`"$PSScriptRoot\serve.mjs`"", "`"$Site\web`"", "`"$Site\trial\site.key`"", "`"$Site\trial\site.crt`"" -PassThru -NoNewWindow
        [void] $server.Handle
        Start-Sleep 2
        curl.exe -sS --ssl-no-revoke -I https://filekey.app/web/ 2>&1 | Out-String | Write-Host
    }
    Say "TRIAL $Browser, the $where site, a key that's `"$kind`""
    $said = "$env:TEMP\key-$($n++).txt"
    $plugged = Start-Process $Program $kind -PassThru -NoNewWindow -RedirectStandardOutput $said -RedirectStandardError "$said.err"
    [void] $plugged.Handle
    Start-Sleep 1
    & $usbip attach -r 127.0.0.1 -b 1-1 2>&1 | Out-String | Write-Host
    [void] (Until "Windows to see the key" { Get-PnpDevice -PresentOnly | Where-Object { $_.InstanceId -match "^HID\\VID_1209&PID_F1D0" -and $_.Status -eq "OK" } })
    Start-Sleep 1
    $told = "$said.told"
    $env:PHOTO_NAME = "90$n-$Browser-$where-$kind"
    $asking = Start-Process node "`"$PSScriptRoot\site.mjs`"", $Browser, "`"$gecko`"" -PassThru -NoNewWindow -RedirectStandardOutput $told -RedirectStandardError "$told.err"
    [void] $asking.Handle
    Answer "$Browser $case" $pin { $asking.HasExited } 150
    if (-not $asking.HasExited) { $asking.Kill() }
    Get-Content $told, "$told.err" -ErrorAction Ignore | ForEach-Object { Write-Host $_ }
    & $usbip detach -a 2>&1 | Out-Null
    Start-Sleep 1
    if (-not $plugged.HasExited) { $plugged.Kill() }
    Get-Content $said, "$said.err" -ErrorAction Ignore | ForEach-Object { Write-Host "  THE KEY: $_" }
    Get-Process msedge, chrome, firefox, geckodriver -ErrorAction Ignore | Stop-Process -Force -ErrorAction Ignore
    Start-Sleep 2
}
exit 0
