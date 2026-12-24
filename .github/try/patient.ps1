# Someone who takes longer than a minute over Windows' "Save your passkey": FileKey waits, and uses what they save.
# This computer has no TPM, so the passkey is saved, and then gives no key for a file. What FileKey says shows that it had it.
using namespace System.Windows.Automation
$ErrorActionPreference = "Continue"
[Console]::OutputEncoding = [Text.Encoding]::UTF8
. "$PSScriptRoot/see.ps1"
Add-Type -Path "$PSScriptRoot/webauthn.cs"
. "$PSScriptRoot/pin.ps1"
$program = (Resolve-Path "$PSScriptRoot/../../built/filekey.exe").Path
# FileKey's window owns Windows' one while it's up, so that isn't always among the screen's own.
function Get-Dialog { [Screen]::Find("Credential Dialog Xaml Host") | ForEach-Object { [AutomationElement]::FromHandle($_) } | Select-Object -First 1 }
function Get-FileKeyText {
    $program = (Get-Process filekey -ErrorAction Ignore).Id
    (@(Get-Windows | Where-Object { $_.Current.ProcessId -in $program } | ForEach-Object { $_.FindAll("Descendants", [Condition]::TrueCondition) } | ForEach-Object { $_.Current.Name } | Where-Object { $_ }) | Select-Object -Unique) -join " | "
}
& $program --version | Out-String | Write-Host
foreach ($wait in 90, 5) {
    Say "someone takes $wait seconds"
    $folder = (New-Item -ItemType Directory "$env:USERPROFILE\Documents\After $wait").FullName
    Set-Content "$folder\report.txt" "Hello"
    Remove-Item "$env:LOCALAPPDATA\FileKey" -Recurse -Force -ErrorAction Ignore
    Start-Process $program "--encrypt", "`"$folder\report.txt`""
    Press (Until "Create Passkey" { Find "FileKey" "^Create Passkey$" "Button" } 60)
    $window = Until "Windows' window" { Get-Dialog } 60
    Start-Sleep $wait
    Photo "after-$wait-seconds"
    Write-Host "  FileKey says: $(Get-FileKeyText)"
    Write-Host "RESULT after $wait seconds FileKey $(if ((Get-FileKeyText) -match "Save your new passkey") { "still waits" } else { "doesn't wait any more" })"
    Answer "the passkey" $pin { (Get-FileKeyText) -match "is saved, but|Encrypted with your new passkey" } 60
    Start-Sleep 2
    Photo "after-$wait-seconds-and-the-PIN"
    Write-Host "  FileKey says: $(Get-FileKeyText)"
    Write-Host "RESULT the passkey that was saved after $wait seconds $(if ((Get-FileKeyText) -match "Your passkey is ready|Encrypted with your new passkey") { "is FileKey's" } else { "was lost on it" })"
    & $program --quit | Out-Null
    Start-Sleep 1
}
exit 0
