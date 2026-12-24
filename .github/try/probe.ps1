# A passkey of Windows Hello is saved with its key, but signing in for the key fails. What do Windows' other logs say about it?
using namespace System.Windows.Automation
$ErrorActionPreference = "Continue"
. "$PSScriptRoot/see.ps1"
Add-Type -Path "$PSScriptRoot/webauthn.cs"
. "$PSScriptRoot/pin.ps1"
$all = @(wevtutil el) | Where-Object { $_ -match "NGC|NCrypt|DPAPI|Hello|Passport|WebAuth|Credential|TPM|KeyIso|Crypto|Vsm|IsolatedUser|AAD|LSA|Kernel-Boot|Biometric|CAPI" }
foreach ($one in $all) { wevtutil sl $one /e:true /q:true 2>&1 | Out-Null }
Write-Host "logs: $($all -join ", ")"
$n = 0
function Ask([string] $What, [string[]] $Rest) {
    $told = "$env:TEMP\told-$($script:n++).txt"
    $asking = Start-Process pwsh (@("-NoProfile", "-File", "`"$PSScriptRoot\ask.ps1`"", "-Told", "`"$told`"") + $Rest) -PassThru -WindowStyle Hidden
    [void] $asking.Handle
    Answer $What $pin { $asking.HasExited } 60
    if (-not $asking.HasExited) { $asking.Kill() }
    $text = Get-Content $told -Raw -ErrorAction Ignore
    Write-Host "RESULT $What`n$text"
    if ($text -cmatch "(?m)^ID (\S+)") { $Matches[1] }
}
function Show-Logs([datetime] $Since, [string] $What) {
    foreach ($one in $all) { if ($one -match "Debug|Analytic|Diagnostic|Performance|Trace") { wevtutil sl $one /e:false /q:true 2>&1 | Out-Null } }
    foreach ($one in $all) {
        $events = @(Get-WinEvent -FilterHashtable @{ LogName = $one; StartTime = $Since } -Oldest -ErrorAction Ignore)
        if (-not $events) { continue }
        Write-Host "LOG $What $one ($($events.Count))"
        $events | Select-Object -First 80 | ForEach-Object {
            $text = $_.Message
            if (-not $text) { $text = ($_.Properties | ForEach-Object { "$($_.Value)" }) -join "; " }
            Write-Host "  $($_.TimeCreated.ToString("HH:mm:ss.fff")) $($_.Id) $($_.LevelDisplayName) p$($_.ProcessId): $(($text -replace "\s+", " ") -replace "^(.{600}).*", '$1')"
        }
    }
    foreach ($one in $all) { wevtutil sl $one /e:true /q:true 2>&1 | Out-Null }
}
$since = Get-Date
$id = @(Ask "create" "-Do create -Name here -Version 8 -Enable -Extension -Eval -Rsa".Split(" "))[-1]
Show-Logs $since "create"
certutil -user -csp "Microsoft Passport Key Storage Provider" -key 2>&1 | Out-String -Width 250 | Write-Host
certutil -user -csp "Microsoft Passport Key Storage Provider" -key -v 2>&1 | Select-Object -First 200 | Out-String -Width 250 | Write-Host
$since = Get-Date
[void] (Ask "sign in for the key" @("-Do", "signin", "-Id", $id, "-Version", "6", "-Salted"))
Show-Logs $since "sign in for the key"
$since = Get-Date
[void] (Ask "sign in without the key" @("-Do", "signin", "-Id", $id, "-Version", "6"))
Show-Logs $since "sign in without the key"
dsregcmd /status 2>&1 | Out-String -Width 200 | Write-Host
Get-ChildItem "HKLM:\SOFTWARE\Policies\Microsoft\PassportForWork", "HKLM:\SOFTWARE\Microsoft\Policies\PassportForWork", "HKLM:\SYSTEM\CurrentControlSet\Control\DeviceGuard", "HKLM:\SYSTEM\CurrentControlSet\Control\Lsa" -Recurse -ErrorAction Ignore | Out-String -Width 200 | Write-Host
exit 0
