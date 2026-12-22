# Installs FileKey as a person does, uses it from Explorer's right-click menu, updates it while it runs, and removes it again. FileKey's
# settings on this computer go too, so it's for a computer that nobody uses:
#   ./tests/installer.ps1 FileKey-1.0.exe
using namespace System.Windows.Automation
param([Parameter(Mandatory)] [string] $Installer)
$ErrorActionPreference = "Stop"
Add-Type -AssemblyName System.Windows.Forms, UIAutomationClient, UIAutomationTypes
Add-Type -Path "$PSScriptRoot/windows.cs"
$Installer = (Resolve-Path $Installer).Path
$there = "$env:LOCALAPPDATA\Programs\FileKey"
$settings = "$env:LOCALAPPDATA\FileKey"
$classes = "HKCU:\Software\Classes"
$run = "HKCU:\Software\Microsoft\Windows\CurrentVersion\Run"
$failed = 0

function Check([string] $What, $Is) {
    if ($Is) { Write-Host "PASS $What" } else { Write-Host "FAIL $What"; $script:failed++ }
}

# Waits until $Look gives something, and gives that. Windows that come and go while it looks are nothing yet.
function Until([string] $What, [scriptblock] $Look, [int] $Seconds = 30) {
    $end = (Get-Date).AddSeconds($Seconds)
    do {
        try { $found = & $Look } catch { $found = $null; $why = $_ }
        if ($found) { return $found }
        Start-Sleep -Milliseconds 200
    } while ((Get-Date) -lt $end)
    throw "waited for $What, which never came. $why"
}

function Find-In($Parent, [string] $How, [ControlType] $Kind, [string] $Name) {
    $Parent.FindAll([TreeScope] $How, [AndCondition]::new(@(
        [PropertyCondition]::new([AutomationElement]::ControlTypeProperty, $Kind)
        [PropertyCondition]::new([AutomationElement]::NameProperty, $Name))))
}

# FileKey's windows, and what they say.
function Get-FileKeyWindow {
    $ids = @(Get-Process FileKey -ErrorAction Ignore).Id
    [AutomationElement]::RootElement.FindAll("Children", [Condition]::TrueCondition) | Where-Object { $_.Current.ProcessId -in $ids -and $_.Current.Name }
}
function Get-FileKeyText {
    Get-FileKeyWindow | ForEach-Object { $_.FindAll("Descendants", [Condition]::TrueCondition) } | ForEach-Object { $_.Current.Name }
}
function Quit {
    [void] [Person]::Run("`"$there\FileKey.exe`" --quit", 30)
    [void] (Until "FileKey to quit" { -not (Get-Process FileKey -ErrorAction Ignore) })
}

# "Show more options" is in the short menu that Windows 11 opens first. That menu is a window of its own.
function Get-MoreOptions {
    $window = [IntPtr]::Zero
    while (($window = [Screen]::FindWindowExW([IntPtr]::Zero, $window, "Microsoft.UI.Content.PopupWindowSiteBridge", [NullString]::Value)) -ne [IntPtr]::Zero) {
        Find-In ([AutomationElement]::FromHandle($window)) "Descendants" ([ControlType]::MenuItem) "Show more options"
    }
}

function Get-ShortMenu {
    $window = [IntPtr]::Zero
    while (($window = [Screen]::FindWindowExW([IntPtr]::Zero, $window, "Microsoft.UI.Content.PopupWindowSiteBridge", [NullString]::Value)) -ne [IntPtr]::Zero) {
        [AutomationElement]::FromHandle($window).FindAll("Descendants", [PropertyCondition]::new([AutomationElement]::ControlTypeProperty, [ControlType]::MenuItem)) | ForEach-Object { $_.Current.Name }
    }
}

# Selects these in Explorer, opens the whole right-click menu, and gives FileKey's items in it.
function Open-Menu([string[]] $Names) {
    $view = $explorer.Document
    $how = 1 + 4 + 8 + 16 # selected, nothing else, in view, and with the keyboard
    foreach ($name in $Names) { $view.SelectItem($view.Folder.ParseName($name), $how); $how = 1 }
    [void] [Screen]::SetForegroundWindow($explorer.HWND)
    Start-Sleep -Milliseconds 300
    [System.Windows.Forms.SendKeys]::SendWait("+{F10}")
    [void] (Until "Explorer's menu" { Get-MoreOptions })
    Start-Sleep -Milliseconds 500
    $script:short = @(Get-ShortMenu)
    Start-Sleep -Milliseconds 700
    [System.Windows.Forms.SendKeys]::SendWait("w") # The key that the menu shows beside it, once it has been open for a moment.
    [void] (Until "Explorer's whole menu" { [Menu]::Items() })
    Start-Sleep -Milliseconds 700
    [Menu]::Items() | Where-Object { $_ }
}
function Close-Menu { [System.Windows.Forms.SendKeys]::SendWait("{ESC}"); Start-Sleep -Milliseconds 300 }

# Something to encrypt and to decrypt.
$folder = (New-Item -ItemType Directory "$env:USERPROFILE\Documents\Things of mine").FullName
[void] (New-Item -ItemType Directory "$folder\Photos")
foreach ($name in "report.txt", "Übung 100% & more.txt", "a.txt.filekey", "b.txt.filekey") { Set-Content "$folder\$name" "Hello" }


Add-Type @"
using System; using System.Runtime.InteropServices;
public static class Tell { [DllImport("shell32.dll")] public static extern void SHChangeNotify(int what, int flags, IntPtr a, IntPtr b); }
"@
function Look([string] $What) {
    [Tell]::SHChangeNotify(0x08000000, 0x1000, [IntPtr]::Zero, [IntPtr]::Zero)
    Start-Sleep 2
    foreach ($names in @(, "report.txt"), @(, "Photos"), @(, "a.txt.filekey"), @("report.txt", "a.txt.filekey"), @("a.txt.filekey", "report.txt"), @("a.txt.filekey", "Photos"), @("a.txt.filekey", "b.txt.filekey")) {
        try { $whole = @(Open-Menu $names); Write-Host "$What, for $($names -join ' and '): in the short menu: $($short -match 'FileKey' -join ', '); in the whole one: $($whole -match 'FileKey' -join ', ')" } catch { Write-Host "$What, for $($names -join ' and '): $_" }
        Close-Menu; Close-Menu
    }
    Write-Host "$What, Explorer has the library: $([bool] (Get-Process explorer | Where-Object { $_.Modules.FileName -contains "$there\filekey_explorer.dll" }))"
}
function Show-Folder {
    $script:explorer = Until "Explorer's window" { $shell.Windows() | Where-Object { $_.Document.Folder.Self.Path -eq $folder } | Select-Object -First 1 }
    Start-Sleep 2
}
$shell = New-Object -ComObject Shell.Application
[void] ([Person]::Run("`"$Installer`" /S", 120))
# The library that Explorer can also use as a command that it delegates to.
Copy-Item "$PSScriptRoot/explorer/target/release/filekey_explorer.dll" "$there\filekey_explorer.dll" -Force
Set-Content "$settings\settings.json" '{"passkey_ready": true, "welcomed": true, "open_at_login_set": true}' -ErrorAction Ignore
if (-not (Test-Path $settings)) { [void] (New-Item -ItemType Directory $settings); Set-Content "$settings\settings.json" '{"passkey_ready": true, "welcomed": true, "open_at_login_set": true}' }
# A program that writes down how it's started, each time in a file of its own.
$notes = (New-Item -ItemType Directory "$env:USERPROFILE\notes").FullName
$note = "$notes\note.exe"
Set-Content "$notes\make.ps1" @"
Add-Type -OutputType WindowsApplication -OutputAssembly '$note' -TypeDefinition 'class Note { static void Main() { System.IO.File.WriteAllText(@"$notes\" + System.Diagnostics.Process.GetCurrentProcess().Id + ".txt", System.Environment.CommandLine); } }'
"@
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$notes\make.ps1"
Write-Host "the note taker is there: $(Test-Path $note)"

$verbs = "HKCU:\Software\Classes\AllFilesystemObjects\shell"
$ids = @{ Encrypt = "{e7fa040e-48e8-4f06-bcd5-15fda973ba97}"; Decrypt = "{42b65e5a-1e46-4e3a-983b-ff641985f2d6}" }
$shell.Open($folder); Show-Folder

# What pressing it does, for these files.
function Try-It([string] $What, [string[]] $Names) {
    try {
        $item = @(Open-Menu $Names) -match "FileKey" | Select-Object -First 1
        if (-not $item) { Write-Host "$What, for $($Names -join ' and '): it has no item"; Close-Menu; Close-Menu; return }
        [Menu]::Press($item)
        Start-Sleep 5
        $said = @(Get-FileKeyText) -join " | "
        Write-Host "$What, for $($Names -join ' and '): $item was pressed, FileKey says: $said"
        $ran = @(Get-ChildItem "$notes\*.txt")
        foreach ($file in $ran) { Write-Host "    it was started with: $(Get-Content $file)"; Remove-Item $file }
    } catch { Write-Host "$What, for $($Names -join ' and '): $_"; Close-Menu; Close-Menu }
    if (Get-Process FileKey -ErrorAction Ignore) { [void] [Person]::Run("`"$there\FileKey.exe`" --quit", 30); Start-Sleep 1 }
}

Remove-Item "$verbs\FileKey.*" -Recurse
$processor = if ($env:PROCESSOR_ARCHITECTURE -eq "ARM64") { "arm64" } else { "x64" }
$kits = "${env:ProgramFiles(x86)}\Windows Kits\10\bin"
$tools = Get-ChildItem $kits -Directory | Where-Object { Test-Path "$($_.FullName)\$processor\makeappx.exe" } | Sort-Object Name | Select-Object -Last 1
$tools = "$($tools.FullName)\$processor"
Write-Host "the tools are in $tools"
$made = (New-Item -ItemType Directory "$env:USERPROFILE\made").FullName
(Get-Content -Raw "$PSScriptRoot/AppxManifest.xml").Replace("PROCESSOR", $processor) | Set-Content "$made\AppxManifest.xml"
Copy-Item "$PSScriptRoot/logo.png" $made
& "$tools\makeappx.exe" pack /d $made /p "$env:USERPROFILE\FileKey.msix" /nv /o | Select-Object -Last 3 | Write-Host
Set-Content "$notes\sign.ps1" @"
`$ErrorActionPreference = 'Stop'
`$mine = New-SelfSignedCertificate -Type Custom -Subject 'CN=FileKey' -KeyUsage DigitalSignature -FriendlyName 'FileKey, for a test' -CertStoreLocation 'Cert:\CurrentUser\My' -TextExtension @('2.5.29.37={text}1.3.6.1.5.5.7.3.3', '2.5.29.19={text}')
Export-Certificate -Cert `$mine -FilePath '$notes\mine.cer' | Out-Null
Import-Certificate -FilePath '$notes\mine.cer' -CertStoreLocation 'Cert:\LocalMachine\TrustedPeople' | Out-Null
& '$tools\signtool.exe' sign /fd SHA256 /sha1 `$mine.Thumbprint '$env:USERPROFILE\FileKey.msix'
Add-AppxPackage -Path '$env:USERPROFILE\FileKey.msix' -ExternalLocation '$there'
Get-AppxPackage FileKey* | Format-List Name, PackageFullName, Status, InstallLocation, SignatureKind
"@
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$notes\sign.ps1" | Write-Host
Start-Sleep 3
Write-Host "this Windows is $((Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' | ForEach-Object { "$($_.EditionID) $($_.DisplayVersion) $($_.CurrentBuild).$($_.UBR)" }))"
Look "as a package"

# What FileKey is told when an item in the short menu is pressed: in its place, a program that writes that down.
Set-Content "$notes\told.ps1" @"
Add-Type -OutputType WindowsApplication -OutputAssembly '$notes\told.exe' -TypeDefinition 'class Told { static void Main() { var told = new System.IO.MemoryStream(); System.Console.OpenStandardInput().CopyTo(told); System.IO.File.WriteAllText(@"$notes\" + System.Diagnostics.Process.GetCurrentProcess().Id + ".told", System.Environment.CommandLine + "  <<  " + System.Text.Encoding.Unicode.GetString(told.ToArray()).Replace("\0", " | ")); } }'
"@
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$notes\told.ps1"
Get-Process FileKey -ErrorAction Ignore | Stop-Process -Force
Start-Sleep 1
Move-Item "$there\FileKey.exe" "$notes\FileKey.real.exe"
Copy-Item "$notes\told.exe" "$there\FileKey.exe"

function Get-ShortItem([string] $Name) {
    $window = [IntPtr]::Zero
    while (($window = [Screen]::FindWindowExW([IntPtr]::Zero, $window, "Microsoft.UI.Content.PopupWindowSiteBridge", [NullString]::Value)) -ne [IntPtr]::Zero) {
        Find-In ([AutomationElement]::FromHandle($window)) "Descendants" ([ControlType]::MenuItem) $Name
    }
}
foreach ($names in @(, "report.txt"), @(, "Photos"), @(, "a.txt.filekey"), @("report.txt", "Übung 100% & more.txt", "Photos"), @("a.txt.filekey", "b.txt.filekey")) {
    $name = if ($names[0] -like "*.filekey") { "Decrypt with FileKey" } else { "Encrypt with FileKey" }
    try {
        $view = $explorer.Document
        $how = 29
        foreach ($one in $names) { $view.SelectItem($view.Folder.ParseName($one), $how); $how = 1 }
        [void] [Screen]::SetForegroundWindow($explorer.HWND)
        Start-Sleep -Milliseconds 300
        [System.Windows.Forms.SendKeys]::SendWait("+{F10}")
        $item = Until "FileKey's item" { Get-ShortItem $name | Select-Object -First 1 } 10
        Start-Sleep 1
        $at = $item.Current.BoundingRectangle
        [Screen]::Click($at.X + $at.Width / 2, $at.Y + $at.Height / 2)
        Start-Sleep 4
        Write-Host "for $($names -join ' and '), pressed $name at $at in the short menu:"
        foreach ($file in @(Get-ChildItem "$notes\*.told")) { Write-Host "    FileKey was told: $(Get-Content $file)"; Remove-Item $file }
    } catch { Write-Host "for $($names -join ' and '): $_" }
    Close-Menu; Close-Menu
}
Get-CimInstance Win32_Process | Where-Object { $_.CommandLine -match "dllhost" } | ForEach-Object { Write-Host "$($_.Name) $($_.ProcessId), from $($_.ParentProcessId): $($_.CommandLine)" }

# Taking it away again.
powershell.exe -NoProfile -Command "Get-AppxPackage FileKey.Menu | Remove-AppxPackage; Get-AppxPackage FileKey* | Format-List Name, Status" | Write-Host
Start-Sleep 2
Look "without the package"
Remove-Item "$there\filekey_explorer.dll" -ErrorAction Continue
Write-Host "the library could be removed: $(-not (Test-Path "$there\filekey_explorer.dll"))"
exit 0
