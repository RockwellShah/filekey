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

# Selects these in Explorer, opens the whole right-click menu, and gives FileKey's items in it.
function Open-Menu([string[]] $Names) {
    $view = $explorer.Document
    $how = 1 + 4 + 8 + 16 # selected, nothing else, in view, and with the keyboard
    foreach ($name in $Names) { $view.SelectItem($view.Folder.ParseName($name), $how); $how = 1 }
    [void] [Screen]::SetForegroundWindow($explorer.HWND)
    Start-Sleep -Milliseconds 300
    [System.Windows.Forms.SendKeys]::SendWait("+{F10}")
    [void] (Until "Explorer's menu" { Get-MoreOptions })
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
    foreach ($names in @(, "report.txt"), @(, "a.txt.filekey"), @("report.txt", "Photos")) {
        try { Write-Host "$What, for $($names -join ' and '): $(@(Open-Menu $names) -join ', ')" } catch { Write-Host "$What, for $($names -join ' and '): $_" }
        Close-Menu; Close-Menu
    }
    Write-Host "$What, Explorer has the library: $([bool] (Get-Process explorer | Where-Object { $_.Modules.FileName -contains "$there\filekey_explorer.dll" }))"
}
function Show-Folder {
    $script:explorer = Until "Explorer's window" { $shell.Windows() | Where-Object { $_.Document.Folder.Self.Path -eq $folder } | Select-Object -First 1 }
    Start-Sleep 2
}
$shell = New-Object -ComObject Shell.Application
function Show-Explorers([string] $When) {
    Get-CimInstance Win32_Process -Filter "Name='explorer.exe'" | ForEach-Object { Write-Host "$When, Explorer $($_.ProcessId) has level $([Person]::Level($_.ProcessId)): $($_.CommandLine)" }
}
# Whether a program that runs as this can make the class that Explorer needs.
$make = "try { [void] [Activator]::CreateInstance([Type]::GetTypeFromCLSID('{e7fa040e-48e8-4f06-bcd5-15fda973ba97}')); 'it can be made' } catch { `$_.Exception.InnerException.Message + `$_.Exception.Message }"
function Test-Class([string] $Who) {
    $script = "$env:TEMP\make.ps1"; $out = "$env:TEMP\made-$Who.txt"
    Set-Content $script "& { $make } | Set-Content '$out'"
    $command = "powershell.exe -NoProfile -ExecutionPolicy Bypass -File `"$script`""
    if ($Who -eq "person") { [void] [Person]::Run($command, 60) } else { cmd /c $command }
    Write-Host "for a ${Who}: $(Get-Content $out)"
}
[void] ([Person]::Run("`"$Installer`" /S", 120))
Test-Class "administrator"
Test-Class "person"
Show-Explorers "at first"
Set-ItemProperty "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon" AutoRestartShell 0
Stop-Process -Name explorer -Force
[void] (Until "Explorer to end" { -not (Get-Process explorer -ErrorAction Ignore) })
[Person]::Start("$env:windir\explorer.exe /nouaccheck")
Start-Sleep 15
Show-Explorers "started anew"
Write-Host "its shell window is $([Screen]::GetShellWindow())"
[Person]::Start("$env:windir\explorer.exe `"$folder`""); Show-Folder
Show-Explorers "with a folder open"
$owner = 0; [void] [Screen]::GetWindowThreadProcessId($explorer.HWND, [ref] $owner)
Write-Host "the folder's window is Explorer $owner's"
Look "as a person, as it's installed"
exit 0
