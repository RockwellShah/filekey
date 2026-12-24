# Windows Hello with a PIN on a computer that nobody sits at.
using namespace System.Windows.Automation
$ErrorActionPreference = "Continue"
. "$PSScriptRoot/see.ps1"
Add-Type -Path "$PSScriptRoot/webauthn.cs"

Say "this computer"
$v = Get-ItemProperty "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion"
Write-Host "$($v.ProductName) $($v.EditionID) $($v.DisplayVersion) $($v.CurrentBuild).$($v.UBR)"
Write-Host "webauthn.dll $((Get-Item C:\Windows\System32\webauthn.dll).VersionInfo.ProductVersion), API $([Hello]::WebAuthNGetApiVersionNumber()), Windows Hello: $([Hello]::Available())"
whoami
whoami /groups | Select-String "Label|Administrators" | Out-String | Write-Host
query session | Out-String | Write-Host
bcdedit /enum "{current}" | Out-String | Write-Host
try { Get-Tpm | Out-String | Write-Host } catch { Write-Host "TPM: $_" }
Get-Service Ngc*, KeyIso, VaultSvc, WbioSrvc, "*bth*", ScardSvr -ErrorAction Ignore | Format-Table Name, Status, StartType, DisplayName | Out-String | Write-Host
Get-LocalUser $env:USERNAME | Format-List * | Out-String | Write-Host
reg query "HKLM\SOFTWARE\Policies\Microsoft\PassportForWork" /s 2>&1 | Out-String | Write-Host
reg query "HKLM\SOFTWARE\Policies\Microsoft\Windows\System" /s 2>&1 | Out-String | Write-Host

$password = "Only-for-a-test-7"
net user $env:USERNAME $password | Out-String | Write-Host

Clear-Desktop
Say "the settings"
Start-Process "ms-settings:signinoptions"
[void] (Until "the settings" { Find "Settings" "PIN" } 40)
Start-Sleep 3
Photo "settings"
Tree "Settings"
$pin = Find "Settings" "PIN \(Windows Hello\)"
Press $pin
Start-Sleep 2
Photo "pin"
$setup = Until "the button" { Find "Settings" "^Set up$|SetUp|Pin.*Add|Add.*Pin" "Button" } 10
if (-not $setup) { Tree "Settings" }
Press $setup
Start-Sleep 5
Photo "asked"
Tree "Settings|Credential|Security|Hello|Experience|Broker"
Say "the password"
Type $password
Photo "password"
Type "{ENTER}"
Start-Sleep 5
Photo "after"
Tree "Credential|Security|Hello|Experience|Broker"
Say "the PIN"
Type "271828"
Type "{TAB}"
Photo "typed"
Type "{TAB}"
Type "271828"
Photo "typed-twice"
Type "{ENTER}"
Start-Sleep 6
Photo "done"
Tree "Credential|Security|Hello|Experience|Broker"
Write-Host "Windows Hello: $([Hello]::Available())"
exit 0
