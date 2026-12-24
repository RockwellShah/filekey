# Is the key that Windows Hello gives with a new passkey the one that a sign-in gives?
using namespace System.Windows.Automation
$ErrorActionPreference = "Continue"
[Console]::OutputEncoding = [Text.Encoding]::UTF8
$try = "$PSScriptRoot/../try"
. "$try/see.ps1"
Copy-Item "$PSScriptRoot/webauthn.cs" "$try/webauthn.cs" -Force
Add-Type -Path "$PSScriptRoot/passkeys.cs"
. "$try/asks.ps1"
$pin = "271828"
$with = @(Ask "create with the input" "-Do create -Name with -Version 8 -Enable -Extension -Eval".Split(" "))[-1]
if ($with) { [void] (Ask "sign in for the key" @("-Do", "signin", "-Id", $with, "-Version", "6", "-Salted")) }
$without = @(Ask "create without the input" "-Do create -Name without -Version 6 -Enable -Extension".Split(" "))[-1]
if ($without) { [void] (Ask "sign in for the key of the one without" @("-Do", "signin", "-Id", $without, "-Version", "6", "-Salted")) }
foreach ($id in $with, $without) { if ($id) { Write-Host "deletes $id`: $([Passkeys]::Delete($id))" } }
exit 0
