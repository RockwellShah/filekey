# A USB security key in software, plugged into Windows: does Windows' passkey window take it, and do FileKey and filekey.app work with it?
using namespace System.Windows.Automation
$ErrorActionPreference = "Continue"
. "$PSScriptRoot/see.ps1"
Add-Type -Path "$PSScriptRoot/webauthn.cs"
$pin = "1234"
$setup = "$env:TEMP\usbip-setup.exe"
Invoke-WebRequest "https://github.com/vadimgrn/usbip-win2/releases/download/v.0.9.8.1/USBip-0.9.8.1-arm64.exe" -OutFile $setup
if ((Get-FileHash $setup).Hash -ne "CAB7FF97F79275EEB5C5B8BB2EB3111FF6B6C4EEAD07D9BEC9BE5BD1E3A35800") { throw "another file" }
$going = Start-Process $setup "/VERYSILENT", "/SUPPRESSMSGBOXES", "/NORESTART" -PassThru
[void] $going.Handle
Push-Location "$PSScriptRoot/../../desktop"
git apply --ignore-whitespace "$PSScriptRoot/desktop.patch"
cargo build -p filekey-passkeys --features soft-key --example usb_key --locked 2>&1 | Select-Object -Last 3 | Out-String | Write-Host
cargo build -p filekey --locked 2>&1 | Select-Object -Last 3 | Out-String | Write-Host
$built = "$PWD\target\debug"
Pop-Location
[void] $going.WaitForExit(120000)
Say "the drivers: $($going.ExitCode)"
Clear-Desktop

$usbip = "$env:ProgramFiles\USBip\usbip.exe"
$log = "Microsoft-Windows-WebAuthN/Operational"
$n = 0
# A new key each time, with nothing on it.
function Connect-Key([string] $Kind) {
    $script:said = "$env:TEMP\key-$($script:n++).txt"
    $script:key = Start-Process "$built\examples\usb_key.exe" $Kind -PassThru -NoNewWindow -RedirectStandardOutput $said -RedirectStandardError "$said.err"
    [void] $key.Handle
    Start-Sleep 1
    & $usbip attach -r 127.0.0.1 -b 1-1 2>&1 | Out-String | Write-Host
    [void] (Until "Windows to see the key" { Get-PnpDevice -PresentOnly | Where-Object { $_.FriendlyName -eq "HID-compliant fido" } })
    Start-Sleep 1
}
function Disconnect-Key {
    & $usbip detach -a 2>&1 | Out-String | Write-Host
    if (-not $key.HasExited) { $key.Kill() }
    Write-Host "THE KEY`n$(Get-Content $said, "$said.err" -Raw)"
}
function Ask([string] $What, [string[]] $Rest) {
    $told = "$env:TEMP\told-$($script:n++).txt"
    $before = Get-Date
    $asking = Start-Process pwsh (@("-NoProfile", "-File", "`"$PSScriptRoot\ask.ps1`"", "-Told", "`"$told`"") + $Rest) -PassThru -WindowStyle Hidden
    [void] $asking.Handle
    Answer $What $pin { $asking.HasExited } 60
    if (-not $asking.HasExited) { $asking.Kill() }
    $text = Get-Content $told -Raw -ErrorAction Ignore
    Write-Host "RESULT $What`n$text"
    Get-WinEvent -FilterHashtable @{ LogName = $log; StartTime = $before } -Oldest -ErrorAction Ignore | Where-Object { $_.LevelDisplayName -in "Error", "Warning" } |
        ForEach-Object { Write-Host "  EVENT $($_.Id) $($_.LevelDisplayName): $(($_.Message -replace "\s+", " ") -replace "^(.{1500}).*", '$1')" }
    if ($text -cmatch "(?m)^ID (\S+)") { $Matches[1] }
}
Connect-Key "pin"
$id = @(Ask "create on the key" "-Do create -Name key -Version 8 -Enable -Extension -Eval".Split(" "))[-1]
if ($id) { [void] (Ask "sign in with the key" @("-Do", "signin", "-Id", $id, "-Version", "6", "-Salted")) }
Disconnect-Key

$program = "$built\filekey.exe"
. "$PSScriptRoot/round.ps1"
Connect-Key "pin"
Round-FromFileKey
Disconnect-Key
Connect-Key "pin"
Round-FromSite
Disconnect-Key
Get-Content "$settings\*.log" -ErrorAction Ignore | Select-Object -Last 60 | Out-String -Width 250 | Write-Host
exit 0
