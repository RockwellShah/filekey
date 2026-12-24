# Does a passkey of Windows Hello give its key at a sign-in, too? And does it matter that the account's password was set just now?
using namespace System.Windows.Automation
$ErrorActionPreference = "Continue"
. "$PSScriptRoot/see.ps1"
Add-Type -Path "$PSScriptRoot/webauthn.cs"
Get-CimInstance -Namespace root/cimv2/security/microsofttpm -ClassName Win32_Tpm -ErrorAction Ignore | Format-List | Out-String | Write-Host
Get-CimInstance -Namespace root/Microsoft/Windows/DeviceGuard -ClassName Win32_DeviceGuard -ErrorAction Ignore | Select-Object VirtualizationBasedSecurityStatus, SecurityServicesRunning, AvailableSecurityProperties | Format-List | Out-String | Write-Host
. "$PSScriptRoot/pin.ps1"
$log = "Microsoft-Windows-WebAuthN/Operational"
$credential = [pscredential]::new($env:USERNAME, (ConvertTo-SecureString $password -AsPlainText -Force))
$n = 0
$share = (New-Item -ItemType Directory "$env:PUBLIC\told" -Force).FullName
function Ask([string] $What, [string[]] $Rest, [switch] $Anew) {
    $told = "$share\told-$($script:n++).txt"
    $before = Get-Date
    $arguments = @("-NoProfile", "-File", "`"$PSScriptRoot\ask.ps1`"", "-Told", "`"$told`"") + $Rest
    # With the password it's a logon of its own.
    $asking = if ($Anew) { Start-Process pwsh $arguments -PassThru -Credential $credential -WorkingDirectory $env:PUBLIC } else { Start-Process pwsh $arguments -PassThru -WindowStyle Hidden }
    if (-not $asking) { return }
    [void] $asking.Handle
    Answer $What $pin { $asking.HasExited } 60
    if (-not $asking.HasExited) { $asking.Kill() }
    $text = Get-Content $told -Raw -ErrorAction Ignore
    Write-Host "RESULT $What`n$text"
    Get-WinEvent -FilterHashtable @{ LogName = $log; StartTime = $before } -Oldest -ErrorAction Ignore | Where-Object { $_.LevelDisplayName -in "Error", "Warning" } |
        ForEach-Object { Write-Host "  EVENT $($_.Id) $($_.LevelDisplayName): $($_.Message -replace "\s+", " ")" }
    if ($text -cmatch "(?m)^ID (\S+)") { $Matches[1] }
}
$create = "-Version 8 -Enable -Extension -Eval -Rsa".Split(" ")
$here = @(Ask "create here" (@("-Do", "create", "-Name", "here") + $create))[-1]
[void] (Ask "here, sign in here" @("-Do", "signin", "-Id", $here, "-Version", "6", "-Salted"))
[void] (Ask "here, sign in anew" @("-Do", "signin", "-Id", $here, "-Version", "6", "-Salted") -Anew)
$anew = @(Ask "create anew" (@("-Do", "create", "-Name", "anew") + $create) -Anew)[-1]
if ($anew) {
    [void] (Ask "anew, sign in anew" @("-Do", "signin", "-Id", $anew, "-Version", "6", "-Salted") -Anew)
    [void] (Ask "anew, sign in here" @("-Do", "signin", "-Id", $anew, "-Version", "6", "-Salted"))
}
[void] (Ask "here, sign in here with version 9" @("-Do", "signin", "-Id", $here, "-Version", "9", "-Salted"))
exit 0
