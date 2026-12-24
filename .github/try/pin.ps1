# Windows Hello on a computer that nobody sits at: a PIN that this script types.
$password = "Only-for-a-test-7"
$pin = "271828"
Say "this computer"
$v = Get-ItemProperty "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion"
Write-Host "$($v.EditionID) $($v.DisplayVersion) $($v.CurrentBuild).$($v.UBR), webauthn.dll API $([Hello]::WebAuthNGetApiVersionNumber()), Windows Hello: $([Hello]::Available())"
Add-Type -AssemblyName System.Security.Cryptography.ProtectedData
[IO.File]::WriteAllBytes("$env:PUBLIC\sealed", [Security.Cryptography.ProtectedData]::Protect([byte[]] (1..8), $null, "CurrentUser"))
# The virtual machine's person has had this password from the start.
if ($env:USERNAME -ne "Tester") { net user $env:USERNAME $password | Out-Null }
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
