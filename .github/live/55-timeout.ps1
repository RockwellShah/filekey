# Does Windows' passkey window close by itself when the time is up that the program gave it?
using namespace System.Windows.Automation
$ErrorActionPreference = "Continue"
[Console]::OutputEncoding = [Text.Encoding]::UTF8
$try = "$PSScriptRoot/../try"
. "$try/see.ps1"
Add-Type -Path "$PSScriptRoot/passkeys.cs"
Clear-Desktop
Get-Dialog | ForEach-Object { Press (Find-There "^(Cancel|Close)$") }
$place = (New-Item -ItemType Directory "C:\FileKey\stop" -Force).FullName
Copy-Item "$PSScriptRoot/webauthn.cs", "$PSScriptRoot/passkeys.cs" $place -Force
Copy-Item "$PSScriptRoot/stop.txt" "$place/stop.ps1" -Force
icacls $place /grant "Users:(OI)(CI)F" | Out-Null
# The window that asked owns Windows' one, so it isn't among the screen's own.
function Get-Dialog { [Screen]::Find("Credential Dialog Xaml Host") | ForEach-Object { [AutomationElement]::FromHandle($_) } | Select-Object -First 1 }
function Find-There([string] $Name) { (Get-Dialog).FindAll("Descendants", [Condition]::TrueCondition) | Where-Object { $_.Current.Name -match $Name -or $_.Current.AutomationId -match $Name } | Select-Object -First 1 }
function Try-Stop([string] $What, [string] $Do, [scriptblock] $Meanwhile) {
    Say $What
    $told = "$place\$($What -replace "\W+", "-").txt"
    Remove-Item $told, "$told.stop" -ErrorAction Ignore
    # Explorer starts it with a person's usual rights.
    $start = "$place\start.cmd"
    Set-Content $start "@start `"`" C:\pwsh\pwsh.exe -NoProfile -ExecutionPolicy Bypass -File `"$place\stop.ps1`" -Told `"$told`" -Do $Do -Timeout 15000"
    explorer.exe $start
    $window = Until "Windows' window" { Get-Dialog } 60
    Start-Sleep 2
    if ($window) { & $Meanwhile }
    Start-Sleep 2
    Photo "$($What -replace "\W+", "-")"
    if (Get-Dialog) { Write-Host "  Windows says: $((@((Get-Dialog).FindAll("Descendants", [Condition]::TrueCondition) | ForEach-Object { $_.Current.Name } | Where-Object { $_ }) | Select-Object -Unique) -join " | ")" }
    [void] (Until "it to end by itself" { (Get-Content $told -Raw -ErrorAction Ignore) -match "END" } 30)
    New-Item "$told.stop" | Out-Null
    [void] (Until "its end" { (Get-Content $told -Raw -ErrorAction Ignore) -match "END" } 30)
    Write-Host (Get-Content $told -Raw)
    Photo "$($What -replace "\W+", "-")-after"
    $left = Get-Dialog
    Write-Host "RESULT ${What}: $(if ($left) { "the window is still there" } else { "the window is gone" })"
    if ($left) { Press (Find-There "^(Cancel|Close)$"); Start-Sleep 2 }
}
$on = { Press (Find-There "^OkButton$") }
Try-Stop "save with 15 seconds, first page" "create" {}
Try-Stop "save with 15 seconds, choosing where" "create" { Press (Find-There "^Change$") }
Try-Stop "save with 15 seconds, at the PIN" "create" $on
Try-Stop "sign in with 15 seconds" "signin" {}
exit 0
