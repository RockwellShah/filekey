# Pictures for the Store, of the real thing.
using namespace System.Windows.Automation
param([Parameter(Mandatory)] [string] $Bundle, [int] $Steps = 2, [switch] $Dark)
Add-Type -Path "$PSScriptRoot/display.cs"
$program = "$env:LOCALAPPDATA\Microsoft\WindowsApps\filekey.exe"
$tests = "$PSScriptRoot/../../desktop/tests"
. "$tests/windows.ps1"
. "$PSScriptRoot/../../desktop/windows/sdk.ps1"
Add-Type -AssemblyName System.Drawing
function Say([string] $What) { Write-Host "=== $(Get-Date -Format HH:mm:ss) $What" }
function Clear-Others {
    foreach ($one in [AutomationElement]::RootElement.FindAll("Children", [Condition]::TrueCondition)) {
        $handle = [IntPtr] $one.Current.NativeWindowHandle
        $of = (Get-Process -Id $one.Current.ProcessId -ErrorAction Ignore).Name
        if ($of -in "explorer", "FileKey", "CredentialUIBroker" -or -not $one.Current.Name -or -not [Display]::Shows($handle)) { continue }
        Say "hides `"$($one.Current.Name)`" of $of"
        [void] [Display]::ShowWindow($handle, 0)
    }
}
# Windows 11 opens the Start menu by itself the first time.
function Close-Start {
    foreach ($n in 1..5) {
        $front = (Get-Process -Id ([Display]::Front()) -ErrorAction Ignore).Name
        if ($front -notin "StartMenuExperienceHost", "SearchHost", "ShellExperienceHost") { return }
        Say "closes $front"
        [System.Windows.Forms.SendKeys]::SendWait("{ESC}")
        Start-Sleep 1
    }
}
function Paste([string] $Text) {
    Start-Sleep 1
    Set-Clipboard $Text
    [System.Windows.Forms.SendKeys]::SendWait("^v")
    Start-Sleep 1
}
function Photo([string] $Name) {
    Close-Start
    Clear-Others
    Start-Sleep -Milliseconds 300
    [Display]::RealPixels()
    $picture = [Drawing.Bitmap]::new(1920, 1080)
    [Drawing.Graphics]::FromImage($picture).CopyFromScreen(0, 0, 0, 0, $picture.Size)
    $kept = [IO.MemoryStream]::new()
    $picture.Save($kept, [Drawing.Imaging.ImageFormat]::Png)
    $text = [Convert]::ToBase64String($kept.ToArray())
    for ($at = 0; $at -lt $text.Length; $at += 60000) { Write-Host "PHOTO $Name $($text.Substring($at, [Math]::Min(60000, $text.Length - $at)))" }
    Say "photo $Name, $($kept.Length) bytes"
}
function Press([string] $Name) {
    $is_it = [PropertyCondition]::new([AutomationElement]::NameProperty, $Name)
    $it = Until "$Name in FileKey's window" { Get-WindowOf FileKey | ForEach-Object { $_.FindFirst("Descendants", $is_it) } | Select-Object -First 1 }
    $it.GetCurrentPattern([InvokePattern]::Pattern).Invoke()
}
function Place([string] $Of, [int] $X, [int] $Y) {
    $window = Until "a window of $Of" { Get-WindowOf $Of | Select-Object -First 1 }
    [Display]::RealPixels()
    [void] [Display]::SetWindowPos([IntPtr] $window.Current.NativeWindowHandle, [IntPtr]::Zero, $X, $Y, 0, 0, 1 + 4)
    $at = $window.Current.BoundingRectangle
    Say "$Of is at $at"
}

Say "the screen"
[Display]::RealPixels()
Get-Process | Where-Object { $_.MainWindowHandle -ne 0 } | ForEach-Object { Say "open: $($_.Name) $($_.MainWindowTitle)" }
Get-Process WWAHost, CloudExperienceHost, UserOOBEBroker, SystemSettings -ErrorAction Ignore | Stop-Process -Force -ErrorAction Continue
if ($Dark) {
    foreach ($what in "AppsUseLightTheme", "SystemUsesLightTheme") {
        New-ItemProperty "HKCU:\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize" $what -Value 0 -PropertyType DWord -Force | Out-Null
    }
    [Display]::TellColors()
    Start-Sleep 3
}
$shades = if ($Dark) { @(38, 52, 78), @(13, 19, 32) } else { @(224, 235, 248), @(158, 187, 224) }
Say "size: $([Display]::Set(1920, 1080)), scale: $([Display]::Scale($Steps)), icons: $([Display]::ToggleIcons())"
$paper = [Drawing.Bitmap]::new(1920, 1080)
$brush = [Drawing.Drawing2D.LinearGradientBrush]::new([Drawing.Rectangle]::new(0, 0, 1920, 1080), [Drawing.Color]::FromArgb($shades[0][0], $shades[0][1], $shades[0][2]), [Drawing.Color]::FromArgb($shades[1][0], $shades[1][1], $shades[1][2]), 90)
[Drawing.Graphics]::FromImage($paper).FillRectangle($brush, 0, 0, 1920, 1080)
$paper.Save("$notes\paper.png")
Say "wallpaper: $([Display]::Wallpaper("$notes\paper.png"))"
$behind = $paper.Clone([Drawing.Rectangle]::new(0, 0, 1920, 1008), $paper.PixelFormat)
[Display]::Backdrop($behind.GetHbitmap(), 1920, 1008)
$mine = "HKCU:\Software\Microsoft\Windows\CurrentVersion"
foreach ($what in @("Search", "SearchboxTaskbarMode", 0), @("Explorer\Advanced", "ShowTaskViewButton", 0), @("Explorer\Advanced", "TaskbarDa", 0), @("Explorer\Advanced", "ShowCopilotButton", 0)) {
    try { New-ItemProperty "$mine\$($what[0])" $what[1] -Value $what[2] -PropertyType DWord -Force -ErrorAction Stop | Out-Null } catch { Say "$($what[1]): $_" }
}
Get-Process | Where-Object { $_.MainWindowHandle -ne 0 -and $_.Name -notin "explorer", "TextInputHost" } | ForEach-Object { [void] [Display]::ShowWindow($_.MainWindowHandle, 0) }

[System.Windows.Forms.SendKeys]::SendWait("{ESC}")
Say "the package"
$work = (New-Item -ItemType Directory "$notes\packages").FullName
Copy-Item $Bundle "$work\FileKey.msixbundle"
Use makeappx unbundle /p "$work\FileKey.msixbundle" /d "$work\bundle"
Use makeappx unpack /p "$work\bundle\FileKey-$this_processor.msix" /d "$work\new"
$identity = ([xml] (Get-Content -Raw "$work\new\AppxManifest.xml")).Package.Identity
$made = New-SelfSignedCertificate -Type Custom -Subject $identity.Publisher -KeyUsage DigitalSignature -CertStoreLocation Cert:\CurrentUser\My `
    -NotAfter (Get-Date).AddDays(30) -TextExtension "2.5.29.37={text}1.3.6.1.5.5.7.3.3", "2.5.29.19={text}"
$trusted = [Security.Cryptography.X509Certificates.X509Store]::new("TrustedPeople", "LocalMachine")
$trusted.Open("ReadWrite")
$trusted.Add([Security.Cryptography.X509Certificates.X509Certificate2]::new((Get-Item "Cert:\CurrentUser\My\$($made.Thumbprint)").RawData))
# With the FileKey that was built just now in it
$with = (New-Item -ItemType Directory "$work\with").FullName
Get-ChildItem "$work\new" | Where-Object Name -ne "AppxBlockMap.xml" | Copy-Item -Destination $with -Recurse
Copy-Item "$PSScriptRoot\..\..\desktop\target\release\filekey.exe" "$with\FileKey.exe" -Force
Use makeappx pack /o /d $with /p "$work\FileKey.msix"
Use signtool sign /q /fd SHA256 /sha1 $made.Thumbprint "$work\FileKey.msix"
Add-AppxPackage "$work\FileKey.msix"
$family = (Get-AppxPackage $identity.Name).PackageFamilyName
$start = "shell:AppsFolder\$family!FileKey"
$settings = "$env:LOCALAPPDATA\Packages\$family\LocalCache\Local\FileKey"

Say "files"
$folder = (New-Item -ItemType Directory "$env:USERPROFILE\Documents\Paperwork").FullName
foreach ($name in "Contracts", "Photos") { [void] (New-Item -ItemType Directory "$folder\$name") }
$random = [Random]::new(7)
function Fill([string] $Name, [int] $Bytes) { $some = [byte[]]::new($Bytes); $random.NextBytes($some); [IO.File]::WriteAllBytes("$folder\$Name", $some) }
Fill "Bank statement.pdf" 412873
Fill "Insurance policy.pdf" 1834211
Fill "Passport scan.pdf" 2914377
Fill "Tax return 2026.pdf" 1287340
Fill "Tax return 2025.pdf" 1194822
[void] (New-Item -ItemType Directory "$folder\Medical records")
Fill "Medical records\a.pdf" 3482113
$video = [IO.File]::Create("$folder\Wedding video.mp4"); $video.SetLength(6GB); $video.Close()
$lock = "$PSScriptRoot\..\..\desktop\target\release\examples\fk.exe"
foreach ($name in "Tax return 2025.pdf", "Medical records", "Wedding video.mp4") { & $lock lock ("11" * 32) "$folder\$name" | Write-Host; Remove-Item -Recurse "$folder\$name" }
$code = (Get-Content -Raw "$PSScriptRoot/../../reference/test/vectors.json" | ConvertFrom-Json).identity.sender.recovery_bech32m

Say "welcome"
explorer.exe $start
Place "FileKey" 600 180
Start-Sleep 2
Photo "welcome"
Quit
Set-Used $settings
Open-Folder
$explorer.Left = 90; $explorer.Top = 60; $explorer.Width = 1130; $explorer.Height = 780
$explorer.Document.CurrentViewMode = 1
$explorer.Document.IconSize = 96
Start-Sleep 2
[void] [Display]::SetCursorPos(1700, 40)
Photo "explorer"

Say "menu"
$named = [PropertyCondition]::new([AutomationElement]::NameProperty, "Tax return 2026.pdf")
$short = [PropertyCondition]::new([AutomationElement]::NameProperty, "Tax return 2026")
$window = [AutomationElement]::FromHandle($explorer.HWND)
$file = Until "the file" { $window.FindFirst("Descendants", [OrCondition]::new($named, $short)) }
Close-Start
Select-File "Tax return 2026.pdf"
$at = $file.Current.BoundingRectangle
Say "the file is at $at"
[Display]::Press($at.X + $at.Width / 2, $at.Y + $at.Height / 2, $true)
$item = Until "FileKey in the menu" { Get-MenuItem "Encrypt with FileKey" | Select-Object -First 1 }
Start-Sleep 1
$at = $item.Current.BoundingRectangle
Say "the item is at $at"
[void] [Display]::SetCursorPos($at.X + $at.Width / 2 - 5, $at.Y + $at.Height / 2)
Start-Sleep -Milliseconds 300
[void] [Display]::SetCursorPos($at.X + $at.Width / 2, $at.Y + $at.Height / 2)
Start-Sleep 1
Photo "menu"
Press-MenuItem $item
[void] (Until "Windows' passkey window" { "$(Get-TextOf CredentialUIBroker)" -match "Passkey for filekey\.app" })
Start-Sleep 2
Photo "passkey"
Get-TextOf CredentialUIBroker | Out-String | Write-Host
Quit

Say "home"
explorer.exe $start
Place "FileKey" 1230 90
Start-Sleep 2
[void] [Display]::SetCursorPos(1700, 40)
Start-Sleep 1
Photo "home"

Say "tray"
$more = [PropertyCondition]::new([AutomationElement]::NameProperty, "Show Hidden Icons")
$bar = [AutomationElement]::RootElement.FindFirst("Children", [PropertyCondition]::new([AutomationElement]::ClassNameProperty, "Shell_TrayWnd"))
try {
    $at = $bar.FindFirst("Descendants", $more).Current.BoundingRectangle
    Say "the button for hidden icons is at $at"
    [Display]::Press($at.X + $at.Width / 2, $at.Y + $at.Height / 2, $false)
    Start-Sleep 2
    Photo "hidden"
    [System.Windows.Forms.SendKeys]::SendWait("{ESC}")
    Start-Sleep 1
} catch { Say "no hidden icons: $_" }
foreach ($one in Get-ChildItem "HKCU:\Control Panel\NotifyIconSettings" -ErrorAction Ignore) {
    Say "icon: $($one.GetValue("ExecutablePath")), $($one.GetValue("InitialTooltip")), $($one.GetValue("IsPromoted"))"
    if ($one.GetValue("ExecutablePath") -match "FileKey") { Set-ItemProperty $one.PSPath IsPromoted 1 -Type DWord }
}
Start-Sleep 3
Photo "tray"
foreach ($step in 0, 1, 3, 4) {
    Say "scale: $([Display]::Scale($step))"
    Start-Sleep 5
    Photo "tray-$(100 + 25 * $step)"
}
Say "scale: $([Display]::Scale($Steps))"
Start-Sleep 5
Quit
Start-Process $program "--encrypt", "`"$folder\Tax return 2026.pdf`""
[void] (Until "Windows' passkey window" { "$(Get-TextOf CredentialUIBroker)" -match "Passkey for filekey\.app" })
Start-Sleep 2
Photo "waiting"
Quit
Start-Sleep 2

explorer.exe $start
Place "FileKey" 1230 90
Start-Sleep 2
Press "Recovery"
Start-Sleep 1
Photo "recovery"
Press "Decrypt with Recovery Code…"
[void] (Until "the file chooser" { "$(Get-TextOf FileKey)" -match "File name:" })
Paste $folder
[System.Windows.Forms.SendKeys]::SendWait("{ENTER}")
Start-Sleep 2
Paste '"Medical records.zip.filekey" "Tax return 2025.pdf.filekey" "Wedding video.mp4.filekey"'
[System.Windows.Forms.SendKeys]::SendWait("{ENTER}")
[void] (Until "the window for the code" { "$(Get-TextOf FileKey)" -match "Enter your recovery code" })
Start-Sleep 1
Photo "code"
Paste $code
Photo "pasted"
[System.Windows.Forms.SendKeys]::SendWait("{ENTER}")
foreach ($n in 1..6) { Start-Sleep -Milliseconds 1500; Photo "progress$n" }
foreach ($n in 1..60) { Start-Sleep 1; if (Test-Path "$folder\Wedding video.mp4") { break } }
Start-Sleep 3
Get-ChildItem $folder | Out-String | Write-Host
Photo "decrypted"
Quit
exit 0
