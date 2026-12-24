# Windows 11 as GitHub has it: what becomes of Windows' passkey window when the program that asked gives up, on each of its pages?
using namespace System.Windows.Automation
$ErrorActionPreference = "Continue"
[Console]::OutputEncoding = [Text.Encoding]::UTF8
. "$PSScriptRoot/see.ps1"
Add-Type -Path "$PSScriptRoot/webauthn.cs"
. "$PSScriptRoot/pin.ps1"
New-Item -ItemType Junction C:\pwsh -Target (Split-Path (Get-Command pwsh).Source) | Out-Null
$live = "$PSScriptRoot/../live"
(Get-Content "$live/53-stop.ps1" -Raw).Replace(". `"`$try/see.ps1`"", "") | Set-Content "$live/53-here.ps1"
. "$live/53-here.ps1"
exit 0
