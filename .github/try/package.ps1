# Installs FileKey's package for the Microsoft Store, uses it from both of Explorer's right-click menus, decrypts a file with it, updates it
# and removes it again:
#   ./tests/package.ps1 FileKey.msixbundle
# The Store signs what it has. Here that's done with a certificate that's made on the spot, which this computer trusts meanwhile. So it
# takes an administrator and the Windows SDK, and it's for a computer that nobody uses.
using namespace System.Windows.Automation
using namespace System.Security.Cryptography.X509Certificates
param([Parameter(Mandatory)] [string] $Bundle)
$program = "$env:LOCALAPPDATA\Microsoft\WindowsApps\filekey.exe"
. "$PSScriptRoot/windows.ps1"
. "$PSScriptRoot/../windows/sdk.ps1"

# Presses what's called $Name in FileKey's windows.
function Press([string] $Name) {
    $is_it = [PropertyCondition]::new([AutomationElement]::NameProperty, $Name)
    $it = Until "$Name in FileKey's window" { Get-WindowOf FileKey | ForEach-Object { $_.FindFirst("Descendants", $is_it) } | Select-Object -First 1 }
    $how = $null
    if ($it.TryGetCurrentPattern([TogglePattern]::Pattern, [ref] $how)) { $how.Toggle() } else { $it.GetCurrentPattern([InvokePattern]::Pattern).Invoke() }
}

# Typed letters get lost where Windows suggests how a path goes on.
function Paste([string] $Text) {
    Start-Sleep 1
    Set-Clipboard $Text
    [System.Windows.Forms.SendKeys]::SendWait("^v")
    Start-Sleep 1
    [System.Windows.Forms.SendKeys]::SendWait("{ENTER}")
}

# The package, signed, and a later one with the stand-in as FileKey.exe.
$work = (New-Item -ItemType Directory "$notes\packages").FullName
Copy-Item $Bundle "$work\FileKey.msixbundle"
Use makeappx unbundle /p "$work\FileKey.msixbundle" /d "$work\bundle"
Use makeappx unpack /p "$work\bundle\FileKey-$this_processor.msix" /d "$work\later"
Remove-Item "$work\later\AppxBlockMap.xml"
Copy-Item "$notes\stand-in.exe" "$work\later\FileKey.exe"
$manifest = [xml] (Get-Content -Raw "$work\later\AppxManifest.xml")
$identity = $manifest.Package.Identity
$identity.Version = "65535.0.0.0"
$manifest.Save("$work\later\AppxManifest.xml")
[void] (New-Item -ItemType Directory "$work\later bundle")
Use makeappx pack /d "$work\later" /p "$work\later bundle\FileKey.msix"
Use makeappx bundle /d "$work\later bundle" /bv $identity.Version /p "$work\later.msixbundle"
$mine = New-SelfSignedCertificate -Type Custom -Subject $identity.Publisher -KeyUsage DigitalSignature -CertStoreLocation Cert:\CurrentUser\My `
    -NotAfter (Get-Date).AddDays(30) -TextExtension "2.5.29.37={text}1.3.6.1.5.5.7.3.3", "2.5.29.19={text}" # for signing code only
$certificate = [X509Certificate2]::new((Get-Item "Cert:\CurrentUser\My\$($mine.Thumbprint)").RawData)
$trusted = [X509Store]::new("TrustedPeople", "LocalMachine")
$trusted.Open("ReadWrite")
$trusted.Add($certificate)
foreach ($name in "FileKey", "later") { Use signtool sign /q /fd SHA256 /sha1 $mine.Thumbprint "$work\$name.msixbundle" }
function Find-Package { Get-AppxPackage $identity.Name }

# Installing it
Add-AppxPackage "$work\FileKey.msixbundle"
$package = Find-Package
$package | Format-List Name, PackageFamilyName, Version, Architecture, Status | Out-String | Write-Host
Check "it installs" ($package.Status -eq "Ok")
Check "it's in the Start menu" (Until "the Start menu" { Get-StartApps FileKey })
Check "Windows knows its files" ($shell.NameSpace($folder).ParseName("a.txt.filekey").Type -eq "FileKey encrypted file")
Check "a command line has it too" ((& $program --version | Out-String) -match "^FileKey for Windows \d")
$start = "shell:AppsFolder\$($package.PackageFamilyName)!FileKey"
$place = "$env:LOCALAPPDATA\Packages\$($package.PackageFamilyName)"
$settings = "$place\LocalCache\Local\FileKey"
$login = "HKCU:\Software\Classes\Local Settings\Software\Microsoft\Windows\CurrentVersion\AppModel\SystemAppData\$($package.PackageFamilyName)\FileKey"
$is_on = { (Get-ItemPropertyValue $login State) -eq 2 }

# Using it
explorer.exe $start
Check "it opens from there" (Until "FileKey's window" { Get-WindowOf FileKey })
Check "it opens at login from now on" (Until "that" $is_on)
Test-Rest "with a window open"
Quit
Check "its settings are where they go when it's removed" ((Test-Path "$settings\settings.json") -and -not (Test-Path "$env:LOCALAPPDATA\FileKey"))
Set-Used $settings
explorer.exe $start
Press "Open at Login"
Check "a switch in its window turns that off" (Until "that" { -not (& $is_on) })
Press "Open at Login"
Check "and on again" (Until "that" $is_on)

# Decrypting the sample that Microsoft's reviewers get too, by its recovery code. Nobody is there to use a passkey.
Copy-Item "$PSScriptRoot/Sample.txt.filekey" $folder
Press "Recovery"
Press "Decrypt with Recovery Code…"
[void] (Until "the file chooser" { "$(Get-TextOf FileKey)" -match "File name:" })
Paste "$folder\Sample.txt.filekey"
[void] (Until "the window for the code" { "$(Get-TextOf FileKey)" -match "Enter your recovery code" })
Paste "fkeyrec1q8ca8q23smeht3pgg3afj5k05w80flmepyfng70x77xjwa5cqfpr5t3pcvasaqm3eh"
$opened = "$folder\Sample.txt"
Check "it decrypts a file, right beside it" $(try { Until "the file" { Test-Path $opened } } catch { Write-Host "     $_"; Get-TextOf FileKey | Write-Host })
Check "just as it was" ((Get-Content $opened -ErrorAction Ignore) -eq "You decrypted this file with FileKey.")
Quit
Remove-Item "$opened.filekey", $opened -ErrorAction Ignore

Open-Folder
Open-Menu "report.txt"
Press-MenuItem (Until "FileKey in the menu" { Get-MenuItem "Encrypt with FileKey" | Select-Object -First 1 })
Test-Passkey "from Windows 11's own menu, it has Windows ask for the passkey"
Open-Menu "report.txt" -Older
[OlderMenu]::Press("Encrypt with FileKey")
Test-Passkey "and from the older one"
foreach ($name in "a", "b") { Invoke-Item "$folder\$name.txt.filekey" }
Test-Decrypt "encrypted files open with it"
Quit

# Updating it while it runs. PowerShell would wait for what it starts there until that quits.
Start-Process $program "--at-login"
[void] (Until "FileKey" { Get-Process FileKey -ErrorAction Ignore })
Test-Rest "with nothing open"
Check "nothing opened" (-not (Get-WindowOf FileKey))
$first = (Get-Process FileKey).Id
$kept = Get-Content -Raw "$settings\settings.json"
Add-AppxPackage "$work\later.msixbundle" -DeferRegistrationWhenPackagesAreInUse
Start-Sleep 5
Check "an update leaves the one that runs alone" ((Get-Process FileKey).Id -eq $first)
Quit
explorer.exe $start
Test-Told "the new one runs from then on" "nothing"
Check "Windows has that now" ((Find-Package).Version -eq $identity.Version)
Check "with the settings that there were" ((Get-Content -Raw "$settings\settings.json") -eq $kept)

# What the stand-in in it is started with
& $program --encrypt "$folder\report.txt"
Test-Told "a command line starts FileKey with what it says" "--encrypt" "report.txt"
$files = $shell.NameSpace($folder).Items()
$files.Filter(0x40, "*.filekey") # SHCONTF_NONFOLDERS
$files.InvokeVerbEx("open")
Test-Told "files that are opened together start FileKey once" "" "a.txt.filekey", "b.txt.filekey"
foreach ($case in $cases) {
    Open-Menu $case.names
    $item = try { Until "it" { Get-MenuItem $case.item | Select-Object -First 1 } 5 } catch { $null }
    Check "Windows 11's own menu for $($case.names -join ", ") has $($case.item)" $item
    if ($item) {
        Press-MenuItem $item
        Test-Told "and that starts FileKey with them" $case.option $case.names
    } else {
        Close-Menu
    }
    Test-OlderMenu $case
}
# Explorer opens what opens at login when it starts, but only once in a session, and notes that it has.
$windows = "HKCU:\Software\Microsoft\Windows\CurrentVersion"
New-Item "$windows\Run" -ErrorAction Ignore | Out-Null
New-ItemProperty "$windows\Run" "FileKey test" -Value "`"$notes\stand-in.exe`" --something-else" | Out-Null
$noted = Get-ChildItem "$windows\Explorer\SessionInfo" -Recurse | Where-Object PSChildName -in "StartupHasBeenRun", "RunStuffHasBeenRun"
$noted | Remove-Item -Recurse
# A new computer with Windows 11 would ask about privacy then, in front of everything.
$asks = New-Item "HKLM:\SOFTWARE\Policies\Microsoft\Windows\OOBE" -Force
$asks | New-ItemProperty -Name DisablePrivacyExperience -Value 1 | Out-Null
Stop-Process -Name explorer -Force
$told = try { Until "what opens at login" { Get-Told } 60 } catch { $null }
Start-Sleep 20
$told = @($told) + @(Get-Told)
if ($told) {
    Check "at login, FileKey is told that it's that" ($told -contains "--at-login")
} else {
    Write-Host "     Explorer opens nothing at login on this computer, so what FileKey is told then isn't tested here."
}
Remove-ItemProperty "$windows\Run" "FileKey test"
$asks | Remove-Item
Open-Folder

# Removing it while it runs
Add-AppxPackage "$work\FileKey.msixbundle" -ForceUpdateFromAnyVersion
Start-Process $program "--at-login"
[void] (Until "FileKey" { Get-Process FileKey -ErrorAction Ignore })
Start-Sleep 3
Find-Package | Remove-AppxPackage
Check "it's removed" (-not (Find-Package))
Check "it no longer runs" (-not (Get-Process FileKey -ErrorAction Ignore))
Check "it's no longer in the Start menu" $(try { Until "that" { -not (Get-StartApps FileKey) } } catch { $false })
foreach ($what in $place, $program, "$env:LOCALAPPDATA\FileKey") {
    Check "$what is gone" (-not (Test-Path $what))
    Get-ChildItem $what -Recurse -ErrorAction Ignore | Out-String | Write-Host
}
Check "its files are nobody's" ($shell.NameSpace($folder).ParseName("a.txt.filekey").Type -ne "FileKey encrypted file")
Test-NoMenu
Check "the person's files are still there" ((Get-ChildItem $folder).Count -eq 5)

# What Microsoft tests in every package before it's in the Store, where the SDK has it: not on computers with ARM.
$kit = "${env:ProgramFiles(x86)}\Windows Kits\10\App Certification Kit\appcert.exe"
if (Test-Path $kit) {
    & $kit reset | Out-Null
    & $kit test -appxpackagepath "$work\FileKey.msixbundle" -reportoutputpath "$work\report.xml" | Out-Null
    $report = [xml] (Get-Content -Raw "$work\report.xml")
    foreach ($test in $report.SelectNodes("//TEST")) {
        $result = $test.SelectSingleNode("RESULT").InnerText
        # What's optional says how an app would do on Windows 10 S. The Store doesn't go by that.
        if ($test.OPTIONAL -eq "TRUE") { Write-Host "     $($test.NAME): $result" } else { Check $test.NAME ($result -eq "PASS") }
    }
    Check "it passes Microsoft's own test" ($report.REPORT.OVERALL_RESULT -eq "PASS")
}

$trusted.Remove($certificate)
Remove-Item "Cert:\CurrentUser\My\$($mine.Thumbprint)" -DeleteKey
End-Test
