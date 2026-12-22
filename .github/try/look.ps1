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

New-Item "HKCU:\Software\Microsoft\Windows\CurrentVersion\Shell Extensions\Approved" -Force | Out-Null
foreach ($id in $ids.Values) { New-ItemProperty "HKCU:\Software\Microsoft\Windows\CurrentVersion\Shell Extensions\Approved" $id -Value "FileKey" -Force | Out-Null }
Look "approved for one person"

# As a command that Explorer delegates.
Remove-Item "$verbs\FileKey.*" -Recurse
foreach ($name in "Encrypt", "Decrypt") {
    $key = New-Item "$verbs\FileKey.$name" -Force -Value "$name with FileKey"
    New-ItemProperty $key.PSPath "MultiSelectModel" -Value "Player" | Out-Null
    New-ItemProperty $key.PSPath "AppliesTo" -Value $(if ($name -eq "Decrypt") { 'System.FileName:"*.filekey"' } else { 'NOT System.FileName:"*.filekey"' }) | Out-Null
    $command = New-Item "$verbs\FileKey.$name\command" -Force
    New-ItemProperty $command.PSPath "DelegateExecute" -Value $ids[$name] | Out-Null
}
Look "delegated"
Try-It "delegated" "report.txt"
Try-It "delegated" "report.txt", "Übung 100% & more.txt", "Photos"

# As a plain command.
foreach ($name in "Encrypt", "Decrypt") {
    Remove-Item "$verbs\FileKey.$name\command"
    New-Item "$verbs\FileKey.$name\command" -Force -Value "`"$note`" --$($name.ToLower()) -- `"%1`"" | Out-Null
}
Look "a plain command"
Try-It "a plain command" "report.txt", "Übung 100% & more.txt", "Photos"
exit 0
