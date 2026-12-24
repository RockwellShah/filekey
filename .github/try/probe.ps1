# Which ways of asking Windows for a passkey give a key?
using namespace System.Windows.Automation
$ErrorActionPreference = "Continue"
. "$PSScriptRoot/see.ps1"
Add-Type -Path "$PSScriptRoot/webauthn.cs"
$header = Get-ChildItem "C:\Program Files (x86)\Windows Kits\10\Include\*\um\webauthn.h" -ErrorAction Ignore | Select-Object -Last 1
Write-Host "the header: $header"
if ($header) { Select-String -Path $header -Pattern "WEBAUTHN_API_VERSION_[789]|have been added in|pPRFGlobalEval|pHmacSecret|HMAC_SECRET_VALUES_FLAG|bThirdParty|bEnablePrf|bPrfEnabled" | ForEach-Object { Write-Host "  $($_.LineNumber): $($_.Line.Trim())" } }
. "$PSScriptRoot/pin.ps1"
$log = "Microsoft-Windows-WebAuthN/Operational"
wevtutil sl $log /e:true
$n = 0
function Ask([string] $What, [string[]] $Rest) {
    $told = "$env:TEMP\told-$($script:n++).txt"
    $before = Get-Date
    $asking = Start-Process pwsh (@("-NoProfile", "-File", "`"$PSScriptRoot\ask.ps1`"", "-Told", "`"$told`"") + $Rest) -PassThru -WindowStyle Hidden
    [void] $asking.Handle
    Answer $What $pin { $asking.HasExited } 60
    if (-not $asking.HasExited) { $asking.Kill() }
    $text = Get-Content $told -Raw -ErrorAction Ignore
    Write-Host "RESULT $What`n$text"
    Get-WinEvent -FilterHashtable @{ LogName = $log; StartTime = $before } -Oldest -ErrorAction Ignore | Where-Object { $_.LevelDisplayName -in "Error", "Warning" -or $_.Message -match "PRF|hmac|Hmac|fail|Error" } |
        ForEach-Object { Write-Host "  EVENT $($_.Id) $($_.LevelDisplayName): $($_.Message -replace "\s+", " ")" }
    if ($text -match "ID (\S+)") { $Matches[1] }
}
$ways = @(
    , @("as FileKey asks now", "-Version 6 -Enable -Extension")
    , @("with the input", "-Version 8 -Enable -Extension -Eval")
    , @("with only the input", "-Version 8 -Eval")
    , @("version 9 without the input", "-Version 9 -Enable -Extension")
    , @("with the input and only RS256", "-Version 8 -Enable -Extension -Eval -Rsa")
)
foreach ($way in $ways) {
    $id = @(Ask "create $($way[0])" (@("-Do", "create", "-Name", "`"$($way[0])`"") + $way[1].Split(" ")))[-1]
    if (-not $id) { continue }
    [void] (Ask "sign in $($way[0])" @("-Do", "signin", "-Id", $id, "-Version", "6", "-Salted"))
}
[void] (Ask "sign in without a key" @("-Do", "signin", "-Id", $id, "-Version", "6"))
Say "all that Windows logged"
Get-WinEvent -LogName $log -Oldest -ErrorAction Ignore | Select-Object -First 60 | ForEach-Object { Write-Host "  $($_.TimeCreated.ToString("HH:mm:ss")) $($_.Id) $($_.LevelDisplayName): $(($_.Message -replace "\s+", " ").Substring(0, [Math]::Min(700, ($_.Message -replace "\s+", " ").Length)))" }
exit 0
