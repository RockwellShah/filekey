# The other way round with Windows Hello: filekey.app makes the passkey, as its changed version does, and locks a file. FileKey opens it.
using namespace System.Windows.Automation
$ErrorActionPreference = "Continue"
[Console]::OutputEncoding = [Text.Encoding]::UTF8
$try = "$PSScriptRoot/../try"
. "$try/see.ps1"
Add-Type -Path "$PSScriptRoot/passkeys.cs"
$pin = "271828"
Clear-Desktop
$program = "C:\FileKey\filekey.exe"
Copy-Item "$PSScriptRoot/site.mjs" "$try/site.mjs" -Force
. "$try/round.ps1"
# As for somebody who comes from the site: this computer has no other passkey, and FileKey was never used.
& $program --quit | Out-Null
Write-Host "deletes $([Passkeys]::DeleteAll("filekey.app"))"
Get-ChildItem $settings -ErrorAction Ignore | Out-String | Write-Host
if (Test-Path $settings) { Remove-Item $settings -Recurse -Force }
Remove-Item "$env:USERPROFILE\Documents\Things*" -Recurse -Force
Round-FromSite
exit 0
