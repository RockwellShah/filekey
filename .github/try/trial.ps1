# Which window Windows asks for a passkey with, and what it says of FileKey, from either menu.
using namespace System.Windows.Automation
$text = Get-Content -Raw tests/installer.ps1
Set-Content tests/head.ps1 $text.Substring(0, $text.IndexOf("# Installing it"))
. ./tests/head.ps1 built/FileKey-Setup.exe built/test.cer
$ErrorActionPreference = "Continue"
$people = [Security.Cryptography.X509Certificates.X509Store]::new("TrustedPeople", "LocalMachine")
$people.Open("ReadWrite")
$people.Add([Security.Cryptography.X509Certificates.X509Certificate2]::new((Resolve-Path $Certificate).Path))
$shell = New-Object -ComObject Shell.Application
Check "it installs" ((Silently $Installer) -eq 0)
[void] (New-Item -ItemType Directory -Force $settings)
Set-Content "$settings\settings.json" '{"passkey_ready": true, "welcomed": true, "open_at_login_set": true}'
$shell.Open($folder)
$explorer = Until "Explorer's window" { $shell.Windows() | Where-Object { $_.Document.Folder.Self.Path -eq $folder } | Select-Object -First 1 }
Start-Sleep 2
function Show-Windows {
    [AutomationElement]::RootElement.FindAll("Children", [Condition]::TrueCondition) | ForEach-Object {
        Write-Host "   $($_.Current.Name) | $($_.Current.ClassName) | $((Get-Process -Id $_.Current.ProcessId).Name)"
        if ((Get-Process -Id $_.Current.ProcessId).Name -match "Cred|Security|webauthn") {
            $_.FindAll("Descendants", [Condition]::TrueCondition) | ForEach-Object { Write-Host "      $($_.Current.Name)" }
        }
    }
}
Show-Windows
foreach ($menu in "own", "older") {
    Write-Host "== from the $menu menu"
    Open-Menu "report.txt" -Older:($menu -eq "older")
    if ($menu -eq "older") { [OlderMenu]::Press("Encrypt with FileKey") } else { Press-MenuItem (Until "it" { Get-MenuItem "Encrypt with FileKey" | Select-Object -First 1 }) }
    Start-Sleep 8
    Show-Windows
    Get-Process | Where-Object { $_.Name -match "Cred|webauthn|FileKey" } | Format-Table Name, Id, StartTime | Out-String | Write-Host
    Quit
    Start-Sleep 3
    Write-Host "-- and once it quit"
    Show-Windows
}
$explorer.Quit()
Check "it's removed" ((Silently "$there\Uninstall.exe") -eq 0)
exit $failed
