# A USB security key in software, plugged into Windows: does Windows' passkey window take it?
using namespace System.Windows.Automation
$ErrorActionPreference = "Continue"
. "$PSScriptRoot/see.ps1"
Add-Type -Path "$PSScriptRoot/webauthn.cs"
$setup = "$env:TEMP\usbip-setup.exe"
Invoke-WebRequest "https://github.com/vadimgrn/usbip-win2/releases/download/v.0.9.8.1/USBip-0.9.8.1-arm64.exe" -OutFile $setup
if ((Get-FileHash $setup).Hash -ne "CAB7FF97F79275EEB5C5B8BB2EB3111FF6B6C4EEAD07D9BEC9BE5BD1E3A35800") { throw "another file" }
$going = Start-Process $setup "/VERYSILENT", "/SUPPRESSMSGBOXES", "/NORESTART" -PassThru
[void] $going.Handle
Push-Location "$PSScriptRoot/../../desktop"
git apply --ignore-whitespace "$PSScriptRoot/desktop.patch"
cargo build -p filekey-passkeys --features soft-key --example usb_key --locked 2>&1 | Select-Object -Last 5 | Out-String | Write-Host
Pop-Location
[void] $going.WaitForExit(120000)
Say "the drivers: $($going.ExitCode)"
Clear-Desktop
$said = "$env:TEMP\key.txt"
$key = Start-Process "$PSScriptRoot/../../desktop/target/debug/examples/usb_key.exe" "pin" -PassThru -NoNewWindow -RedirectStandardOutput $said -RedirectStandardError "$said.err"
[void] $key.Handle
Start-Sleep 1
$usbip = "$env:ProgramFiles\USBip\usbip.exe"
& $usbip list -r 127.0.0.1 2>&1 | Out-String | Write-Host
& $usbip attach -r 127.0.0.1 -b 1-1 2>&1 | Out-String | Write-Host
Start-Sleep 5
& $usbip port 2>&1 | Out-String | Write-Host
Get-PnpDevice -PresentOnly | Where-Object { "$($_.InstanceId) $($_.FriendlyName)" -match "1209|fido|usbip" } | Format-Table Status, Class, FriendlyName, InstanceId -AutoSize | Out-String -Width 250 | Write-Host
Get-Content $said, "$said.err" | Out-String | Write-Host
$log = "Microsoft-Windows-WebAuthN/Operational"
$n = 0
function Ask([string] $What, [string[]] $Rest) {
    $told = "$env:TEMP\told-$($script:n++).txt"
    $before = Get-Date
    $asking = Start-Process pwsh (@("-NoProfile", "-File", "`"$PSScriptRoot\ask.ps1`"", "-Told", "`"$told`"") + $Rest) -PassThru -WindowStyle Hidden
    [void] $asking.Handle
    Answer $What "1234" { $asking.HasExited } 60
    if (-not $asking.HasExited) { $asking.Kill() }
    $text = Get-Content $told -Raw -ErrorAction Ignore
    Write-Host "RESULT $What`n$text"
    Write-Host "THE KEY`n$(Get-Content $said -Raw)"
    Get-WinEvent -FilterHashtable @{ LogName = $log; StartTime = $before } -Oldest -ErrorAction Ignore | Where-Object { $_.Id -notin 1070, 1071 } |
        ForEach-Object { Write-Host "  EVENT $($_.Id) $($_.LevelDisplayName): $(($_.Message -replace "\s+", " ") -replace "^(.{1500}).*", '$1')" }
    if ($text -cmatch "(?m)^ID (\S+)") { $Matches[1] }
}
$id = @(Ask "create on the key" "-Do create -Name key -Version 8 -Enable -Extension -Eval".Split(" "))[-1]
if ($id) { [void] (Ask "sign in with the key" @("-Do", "signin", "-Id", $id, "-Version", "6", "-Salted")) }
[void] (Ask "sign in with any passkey" @("-Do", "signin", "-Version", "6", "-Salted"))
& $usbip detach -a 2>&1 | Out-String | Write-Host
if (-not $key.HasExited) { $key.Kill() }
exit 0
