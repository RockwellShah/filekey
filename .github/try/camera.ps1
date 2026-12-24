# Looks at the screen while something else goes on: a picture each time that Windows' passkey window or FileKey says something else.

using namespace System.Windows.Automation
param([string] $End)
$ErrorActionPreference = "Continue"
[Console]::OutputEncoding = [Text.Encoding]::UTF8
. "$PSScriptRoot/see.ps1"
$last = ""
while (-not (Test-Path $End)) {
    Start-Sleep -Milliseconds 400
    try {
        $text = (Get-Windows | Where-Object { (Get-Program $_) -match "CredentialUIBroker|FileKey" } | ForEach-Object {
            "[$(Get-Program $_)] " + (($_.FindAll("Descendants", [Condition]::TrueCondition) | ForEach-Object { $_.Current.Name } | Where-Object { $_ } | Select-Object -Unique) -join " | ")
        }) -join "  "
        if ($text -eq $last) { continue }
        $last = $text
        Say "THE SCREEN SAYS $text"
        Start-Sleep -Milliseconds 500
        Photo "screen"
        Tree "CredentialUIBroker"
    } catch { Say "$_" }
}
exit 0
