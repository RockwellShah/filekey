# The live filekey.app turns down a new Windows Hello passkey. Does that one work with Unlock, there and in FileKey?
using namespace System.Windows.Automation
$ErrorActionPreference = "Continue"
[Console]::OutputEncoding = [Text.Encoding]::UTF8
$try = "$PSScriptRoot/../try"
. "$try/see.ps1"
Add-Type -Path "$PSScriptRoot/passkeys.cs"
$pin = "271828"
Clear-Desktop
$program = "C:\FileKey\filekey.exe"
Copy-Item "$PSScriptRoot/turned-down.mjs" "$try/site.mjs" -Force
. "$try/round.ps1"
& $program --quit | Out-Null
Write-Host "deletes $([Passkeys]::DeleteAll("filekey.app"))"
if (Test-Path $settings) { Remove-Item $settings -Recurse -Force }
Remove-Item "$env:USERPROFILE\Documents\Things*" -Recurse -Force
New-Things "Things turned down"
Use-Site "the site turns down a passkey and then signs in with it" @()
if (Test-Path "$folder\from the site.bin.filekey") { Open-WithFileKey "FileKey opens a file from a passkey that the site turned down" "from the site.bin" "original of the site.bin" }
Get-ChildItem $folder | Out-String | Write-Host
& $program --quit | Out-Null
exit 0
