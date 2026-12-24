# Again: what becomes of Windows' passkey window when the program that asked gives up, on each of its pages?
using namespace System.Windows.Automation
$ErrorActionPreference = "Continue"
[Console]::OutputEncoding = [Text.Encoding]::UTF8
$try = "$PSScriptRoot/../try"
. "$try/see.ps1"
Add-Type -Path "$PSScriptRoot/passkeys.cs"
Clear-Desktop
Get-Dialog | ForEach-Object { Press (Find "CredentialUIBroker" "^(Cancel|Close)$" "Button") }
$place = (New-Item -ItemType Directory "C:\FileKey\stop" -Force).FullName
Copy-Item "$PSScriptRoot/webauthn.cs", "$PSScriptRoot/passkeys.cs" $place -Force
Copy-Item "$PSScriptRoot/stop.txt" "$place/stop.ps1" -Force
icacls $place /grant "Users:(OI)(CI)F" | Out-Null
function Try-Stop([string] $What, [string] $Do, [scriptblock] $Meanwhile) {
    Say $What
    $told = "$place\$($What -replace "\W+", "-").txt"
    Remove-Item $told, "$told.stop" -ErrorAction Ignore
    # Explorer starts it with a person's usual rights.
    $start = "$place\start.cmd"
    Set-Content $start "@start `"`" C:\pwsh\pwsh.exe -NoProfile -ExecutionPolicy Bypass -File `"$place\stop.ps1`" -Told `"$told`" -Do $Do"
    explorer.exe $start
    $window = Until "Windows' window" { Get-Dialog } 60
    Start-Sleep 2
    if ($window) { & $Meanwhile }
    Start-Sleep 2
    Photo "$($What -replace "\W+", "-")"
    if (Get-Dialog) { Write-Host "  Windows says: $((@((Get-Dialog).FindAll("Descendants", [Condition]::TrueCondition) | ForEach-Object { $_.Current.Name } | Where-Object { $_ }) | Select-Object -Unique) -join " | ")" }
    New-Item "$told.stop" | Out-Null
    [void] (Until "its end" { (Get-Content $told -Raw -ErrorAction Ignore) -match "END" } 30)
    Write-Host (Get-Content $told -Raw)
    Photo "$($What -replace "\W+", "-")-after"
    $left = Get-Dialog
    Write-Host "RESULT ${What}: $(if ($left) { "the window is still there" } else { "the window is gone" })"
    if ($left) { Press (Find "CredentialUIBroker" "^(Cancel|Close)$" "Button"); Start-Sleep 2 }
}
$on = { Press (Find "CredentialUIBroker" "^OkButton$") }
Try-Stop "save, first page" "create" {}
Try-Stop "save, choosing where" "create" { Press (Find "CredentialUIBroker" "^Change$") }
Try-Stop "save, at the PIN" "create" $on
Try-Stop "sign in, first page" "signin" {}
Try-Stop "sign in, choosing another" "signin" { Press (Find "CredentialUIBroker" "^(Choose a different passkey|Use a different passkey|Change)$") }
exit 0
