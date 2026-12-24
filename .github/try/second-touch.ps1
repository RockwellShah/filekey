# Windows saves a passkey on a security key, and then asks the key for the PRF result as well, which takes another touch. What does it
# say if that never comes? The passkey is on the key by then.
using namespace System.Windows.Automation
param([string] $Program, [string] $Case)
$ErrorActionPreference = "Continue"
[Console]::OutputEncoding = [Text.Encoding]::UTF8
. "$PSScriptRoot/see.ps1"
Add-Type -Path "$PSScriptRoot/webauthn.cs"
$pin = "1234"
$v = Get-ItemProperty "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion"
Write-Host "$($v.ProductName) $($v.DisplayVersion) $($v.CurrentBuild).$($v.UBR), API $([Hello]::WebAuthNGetApiVersionNumber())"
$setup = "$env:TEMP\usbip-setup.exe"
Invoke-WebRequest "https://github.com/vadimgrn/usbip-win2/releases/download/v.0.9.8.1/USBip-0.9.8.1-arm64.exe" -OutFile $setup
if ((Get-FileHash $setup).Hash -ne "cab7ff97f79275eeb5c5b8bb2eb3111ff6b6c4eead07d9bec9be5bd1e3a35800") { throw "another file" }
$going = Start-Process $setup "/VERYSILENT", "/SUPPRESSMSGBOXES", "/NORESTART" -PassThru
[void] $going.Handle
[void] $going.WaitForExit(120000)
Clear-Desktop
$usbip = "$env:ProgramFiles\USBip\usbip.exe"

$n = 0
function Save-Passkey([string] $What, [string] $Kind, [string] $Then, [string[]] $How) {
    Say "TRIAL $What"
    $said = "$env:TEMP\key-$($script:n++).txt"
    $plugged = Start-Process $Program $Kind -PassThru -NoNewWindow -RedirectStandardOutput $said -RedirectStandardError "$said.err"
    [void] $plugged.Handle
    Start-Sleep 1
    & $usbip attach -r 127.0.0.1 -b 1-1 2>&1 | Out-String | Write-Host
    [void] (Until "Windows to see the key" { Get-PnpDevice -PresentOnly | Where-Object { $_.InstanceId -match "^HID\\VID_1209&PID_F1D0" -and $_.Status -eq "OK" } })
    Start-Sleep 1
    $told = "$said.told"
    $before = Get-Date
    $asking = Start-Process pwsh (@("-NoProfile", "-ExecutionPolicy", "Bypass", "-File", "`"$PSScriptRoot\ask.ps1`"", "-Told", "`"$told`"", "-Do", "create", "-Name", "key", "-Version", "8") + $How) -PassThru -WindowStyle Hidden
    [void] $asking.Handle
    $script:acted = $false
    Remove-Item "$env:TEMP\second-touch" -ErrorAction Ignore
    Answer $What $pin {
        if (-not $script:acted -and (Test-Path "$env:TEMP\second-touch")) {
            $script:acted = $true
            Start-Sleep 3
            Say "the key has been asked for its second touch"
            Photo "second-touch"
            Tree "CredentialUIBroker"
            if ($Then -eq "cancel") { Press (Find "CredentialUIBroker|Windows Security" "^Cancel$" "Button") }
            if ($Then -eq "pull it out") { Say "pulls the key out"; & $usbip detach -a 2>&1 | Out-String | Write-Host }
        }
        $asking.HasExited
    } 150
    if (-not $asking.HasExited) { $asking.Kill() }
    Write-Host "RESULT $What`n$(Get-Content $told -Raw -ErrorAction Ignore)"
    Get-WinEvent -FilterHashtable @{ LogName = "Microsoft-Windows-WebAuthN/Operational"; StartTime = $before } -Oldest -ErrorAction Ignore | Where-Object { $_.LevelDisplayName -in "Error", "Warning" } |
        ForEach-Object { Write-Host "  EVENT $($_.Id) $($_.LevelDisplayName): $(($_.Message -replace "\s+", " ") -replace "^(.{500}).*", '$1')" }
    & $usbip detach -a 2>&1 | Out-Null
    Start-Sleep 1
    if (-not $plugged.HasExited) { $plugged.Kill() }
    Get-Content $said, "$said.err" -ErrorAction Ignore | ForEach-Object { Write-Host "  THE KEY: $_" }
    Start-Sleep 2
}

$with = "-Enable", "-Extension", "-Eval"
switch ($Case) {
    "both" { Save-Passkey "touched both times" "pin" "" $with }
    "before" { Save-Passkey "without the input, as before" "denies" "" @("-Enable", "-Extension") }
    "denies" { Save-Passkey "the key says that the second was denied" "denies" "" $with }
    "gives-up" { Save-Passkey "the key gives up on the second after 12 s" "gives-up" "" $with }
    "cancels" { Save-Passkey "the person cancels at the second" "waits" "cancel" $with }
    "pulls-out" { Save-Passkey "the person pulls the key out at the second" "waits" "pull it out" $with }
    "nobody" { Save-Passkey "nobody does anything at the second" "waits" "" $with }
}
exit 0
