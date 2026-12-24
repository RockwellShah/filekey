# FileKey and filekey.app with Windows Hello, on a computer with a TPM: the whole round, with the PIN that the first script set up.
using namespace System.Windows.Automation
$ErrorActionPreference = "Continue"
[Console]::OutputEncoding = [Text.Encoding]::UTF8
$try = "$PSScriptRoot/../try"
. "$try/see.ps1"
$pin = "271828"
Clear-Desktop
$place = (New-Item -ItemType Directory "C:\FileKey" -Force).FullName
$program = "$place\filekey.exe"
[void] (Until "FileKey" { Invoke-WebRequest "http://10.0.2.2:8000/filekey.exe" -OutFile $program; Test-Path $program } 600)
. "$try/round.ps1"
$site = "$PSScriptRoot\site.mjs"
function Use-Site([string] $What, [string[]] $Rest) {
    Get-Site
    $told = "$env:TEMP\site-$([Guid]::NewGuid()).txt"
    $going = Start-Process node (@("`"$site`"", "`"$folder`"") + $Rest) -PassThru -NoNewWindow -RedirectStandardOutput $told -RedirectStandardError "$told.err"
    [void] $going.Handle
    Answer $What $pin { $going.HasExited } 150
    if (-not $going.HasExited) { $going.Kill() }
    Get-Content $told, "$told.err" -ErrorAction Ignore | Out-String -Width 300 | Write-Host
}
Round-FromFileKey
exit 0
