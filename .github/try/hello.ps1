# A real passkey on a computer that nobody sits at: Windows Hello, with a PIN that this script types.
using namespace System.Windows.Automation
param([string] $Installer)
$ErrorActionPreference = "Continue"
. "$PSScriptRoot/see.ps1"
Add-Type -Path "$PSScriptRoot/webauthn.cs"
$password = "Only-for-a-test-7"
$pin = "271828"

Say "this computer"
$v = Get-ItemProperty "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion"
Write-Host "$($v.EditionID) $($v.DisplayVersion) $($v.CurrentBuild).$($v.UBR), webauthn.dll API $([Hello]::WebAuthNGetApiVersionNumber()), Windows Hello: $([Hello]::Available())"
net user $env:USERNAME $password | Out-Null
Clear-Desktop

Say "a PIN"
Start-Process "ms-settings:signinoptions"
$item = Until "the settings" { Find "Settings" "SystemSettings_Users_EnrollmentPIN_EntityItem" } 40
$more = $item.FindFirst("Descendants", [PropertyCondition]::new([AutomationElement]::AutomationIdProperty, "EntityItemButton"))
Press $more
$setup = Until "the button" { Find "Settings" "^Set up$" "Button" } 10
Press $setup
[void] (Until "Windows to ask for the password" { Get-Dialog })
Start-Sleep 1
Send $password
Send "{ENTER}"
Start-Sleep 4
Photo "password"
Tree "Credential|Security|Hello|Experience"
Send $pin
Send "{TAB}"
Photo "pin"
Send $pin
Photo "pin-twice"
Send "{ENTER}"
[void] (Until "Windows Hello" { [Hello]::Available() -eq "0 1" })
Start-Sleep 1
Photo "ready"
Write-Host "Windows Hello: $([Hello]::Available())"
if ([Hello]::Available() -ne "0 1") { Tree "Credential|Security|Hello|Experience|Settings"; exit 0 }
Get-Process SystemSettings -ErrorAction Ignore | Stop-Process -Force -ErrorAction Continue

Say "FileKey"
$process = Start-Process $Installer "/S" -PassThru
[void] $process.Handle
[void] $process.WaitForExit(120000)
$program = "$env:LOCALAPPDATA\Programs\FileKey\FileKey.exe"
& $program --version | Out-String | Write-Host
$folder = (New-Item -ItemType Directory "$env:USERPROFILE\Documents\Things of mine").FullName
$secret = [byte[]]::new(300000)
[Random]::new(5).NextBytes($secret)
[IO.File]::WriteAllBytes("$folder\from FileKey.bin", $secret)
[IO.File]::WriteAllBytes("$folder\from the site.bin", $secret[0..99999])
Start-Process $program "--encrypt", "`"$folder\from FileKey.bin`""
$create = Until "Create Passkey" { Find "FileKey" "^Create Passkey$" "Button" }
Photo "setup"
Press $create
Answer "encrypting" $pin { Test-Path "$folder\from FileKey.bin.filekey" }
Start-Sleep 2
Photo "encrypted"
Tree "FileKey"
Get-ChildItem $folder | Out-String | Write-Host

Say "the same passkey, after FileKey started anew"
& $program --quit | Out-Null
Move-Item "$folder\from FileKey.bin" "$folder\original.bin"
Start-Process $program "`"$folder\from FileKey.bin.filekey`""
Answer "decrypting" $pin { Test-Path "$folder\from FileKey.bin" }
Start-Sleep 2
Photo "decrypted"
Tree "FileKey"
Write-Host "the same file: $((Get-FileHash "$folder\from FileKey.bin").Hash -eq (Get-FileHash "$folder\original.bin").Hash)"

Say "the website, in Edge"
Push-Location "$PSScriptRoot/../../reference/e2e"
npm ci --no-audit --no-fund 2>&1 | Select-Object -Last 3 | Out-String | Write-Host
Pop-Location
$told = "$env:TEMP\site.txt"
$site = Start-Process node "`"$PSScriptRoot\site.mjs`"", "`"$folder`"" -PassThru -NoNewWindow -RedirectStandardOutput $told -RedirectStandardError "$told.err"
[void] $site.Handle
Answer "the site" $pin { $site.HasExited } 150
Get-Content $told, "$told.err" -ErrorAction Ignore | Out-String | Write-Host
if (-not $site.HasExited) { $site.Kill() }
Get-ChildItem $folder | Out-String | Write-Host

if (Test-Path "$folder\from the site.bin.filekey") {
    Say "what the website encrypted"
    & $program --quit | Out-Null
    Move-Item "$folder\from the site.bin" "$folder\original of the site.bin"
    Start-Process $program "`"$folder\from the site.bin.filekey`""
    Answer "decrypting the site's" $pin { Test-Path "$folder\from the site.bin" }
    Start-Sleep 2
    Photo "decrypted-the-sites"
    Write-Host "the same file: $((Get-FileHash "$folder\from the site.bin").Hash -eq (Get-FileHash "$folder\original of the site.bin").Hash)"
}
exit 0
