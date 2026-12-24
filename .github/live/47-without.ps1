# A passkey that Windows Hello says can't do PRF, since it was given no input while saving: does it give the same key at each sign-in?
using namespace System.Windows.Automation
$ErrorActionPreference = "Continue"
[Console]::OutputEncoding = [Text.Encoding]::UTF8
$try = "$PSScriptRoot/../try"
. "$try/see.ps1"
Copy-Item "$PSScriptRoot/webauthn.cs" "$try/webauthn.cs" -Force
Add-Type -Path "$PSScriptRoot/passkeys.cs"
. "$try/asks.ps1"
Clear-Desktop
$pin = "271828"
foreach ($version in 6, 9) {
    $id = @(Ask "create without the input, options v$version" "-Do create -Name without -Version $version -Enable -Extension".Split(" "))[-1]
    if (-not $id) { continue }
    foreach ($time in 1..2) { [void] (Ask "sign-in $time for its key" @("-Do", "signin", "-Id", $id, "-Version", "6", "-Salted")) }
    Write-Host "deletes $id`: $([Passkeys]::Delete($id))"
}
$id = @(Ask "create without anything for PRF" "-Do create -Name plain -Version 6".Split(" "))[-1]
if ($id) { [void] (Ask "sign-in for the plain one's key" @("-Do", "signin", "-Id", $id, "-Version", "6", "-Salted")); Write-Host "deletes $id`: $([Passkeys]::Delete($id))" }
exit 0
