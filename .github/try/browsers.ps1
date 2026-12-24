# The website and Windows Hello, in the browsers that this computer has.
using namespace System.Windows.Automation
$ErrorActionPreference = "Continue"
. "$PSScriptRoot/see.ps1"
Add-Type -Path "$PSScriptRoot/webauthn.cs"
. "$PSScriptRoot/pin.ps1"
Push-Location "$PSScriptRoot/../../reference/e2e"
npm ci --no-audit --no-fund 2>&1 | Select-Object -Last 3 | Out-String | Write-Host
Pop-Location
$folder = (New-Item -ItemType Directory "$env:TEMP\files").FullName
[IO.File]::WriteAllBytes("$folder\secret.bin", [byte[]] (1..200))
foreach ($browser in "msedge", "chrome") {
    $told = "$env:TEMP\$browser.txt"
    $site = Start-Process node "`"$PSScriptRoot\browsers.mjs`"", $browser, "`"$folder`"" -PassThru -NoNewWindow -RedirectStandardOutput $told -RedirectStandardError "$told.err"
    [void] $site.Handle
    Answer $browser $pin { $site.HasExited } 300
    Get-Content $told, "$told.err" -ErrorAction Ignore | Out-String | Write-Host
    if (-not $site.HasExited) { $site.Kill() }
}
exit 0
