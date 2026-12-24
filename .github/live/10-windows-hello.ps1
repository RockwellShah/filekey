# Windows Hello on a computer with a TPM: does a passkey give its key, while it's saved and at a sign-in, and is that the same one?
using namespace System.Windows.Automation
$ErrorActionPreference = "Continue"
[Console]::OutputEncoding = [Text.Encoding]::UTF8
$try = "$PSScriptRoot/../try"
. "$try/see.ps1"
Add-Type -Path "$try/webauthn.cs"
Add-Type -Path "$PSScriptRoot/passkeys.cs"
Photo "desktop"
Tree "nothing"
Get-Tpm | Out-String | Write-Host
Write-Host "Secure Boot: $(Confirm-SecureBootUEFI)"
. "$try/pin.ps1"
. "$try/asks.ps1"
$with = @(Ask "create with the input" "-Do create -Name with -Version 8 -Enable -Extension -Eval".Split(" "))[-1]
if ($with) { [void] (Ask "sign in for the key" @("-Do", "signin", "-Id", $with, "-Version", "6", "-Salted")) }
$without = @(Ask "create without the input" "-Do create -Name without -Version 6 -Enable -Extension".Split(" "))[-1]
if ($without) { [void] (Ask "sign in for the key of the one without" @("-Do", "signin", "-Id", $without, "-Version", "6", "-Salted")) }
foreach ($id in $with, $without) { if ($id) { Write-Host "deletes $id`: $([Passkeys]::Delete($id))" } }
exit 0
