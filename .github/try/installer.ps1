# Installs FileKey as a person does, uses it from Explorer's right-click menu, updates it while it runs, and removes it again. FileKey's
# settings on this computer go too, so it's for a computer that nobody uses:
#   ./tests/installer.ps1 FileKey-1.0.exe
using namespace System.Windows.Automation
param([Parameter(Mandatory)] [string] $Installer)
$ErrorActionPreference = "Stop"
Add-Type -AssemblyName System.Windows.Forms, UIAutomationClient, UIAutomationTypes
Add-Type @"
using System; using System.Runtime.InteropServices; using System.Threading;
public static class Screen {
    [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr window);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern IntPtr FindWindowEx(IntPtr of, IntPtr after, string kind, string title);
    [DllImport("user32.dll")] static extern bool SetCursorPos(int x, int y);
    [DllImport("user32.dll")] static extern void mouse_event(uint what, int x, int y, int more, IntPtr extra);
    public static void Click(double x, double y) {
        SetCursorPos((int) x, (int) y);
        Thread.Sleep(200);
        mouse_event(2, 0, 0, 0, IntPtr.Zero);
        Thread.Sleep(50);
        mouse_event(4, 0, 0, 0, IntPtr.Zero);
    }
}
"@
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

# Runs an installer that shows nothing. Start-Process -Wait would wait for the FileKey that it opens too.
function Silently([string] $Program) {
    $process = Start-Process $Program "/S" -PassThru
    [void] $process.Handle
    if (-not $process.WaitForExit(120000)) { throw "$Program never ended" }
    $process.ExitCode
}

function Find-In($Parent, [string] $How, [ControlType] $Kind, [string] $Name) {
    $conditions = @([PropertyCondition]::new([AutomationElement]::ControlTypeProperty, $Kind))
    if ($Name) { $conditions += [PropertyCondition]::new([AutomationElement]::NameProperty, $Name) }
    $which = if ($conditions.Count -gt 1) { [AndCondition]::new([Condition[]] $conditions) } else { $conditions[0] }
    $Parent.FindAll([TreeScope] $How, $which)
}

# With the mouse, as a person does: Explorer's short menu doesn't take it any other way.
function Press($Element) {
    $at = $Element.Current.BoundingRectangle
    [Screen]::Click($at.X + $at.Width / 2, $at.Y + $at.Height / 2)
}

# FileKey's windows, and what they say.
function Get-FileKeyWindow {
    $ids = @(Get-Process FileKey -ErrorAction Ignore).Id
    [AutomationElement]::RootElement.FindAll("Children", [Condition]::TrueCondition) | Where-Object { $_.Current.ProcessId -in $ids }
}
function Get-FileKeyText {
    Get-FileKeyWindow | ForEach-Object { $_.FindAll("Descendants", [Condition]::TrueCondition) } | ForEach-Object { $_.Current.Name }
}
function Quit { Start-Process "$there\FileKey.exe" "--quit" -Wait; Until "FileKey to quit" { -not (Get-Process FileKey -ErrorAction Ignore) } }

# "Show more options", in the short menu that Windows 11 opens first. That menu is a window of its own.
function Get-MoreOptions {
    $window = [IntPtr]::Zero
    while (($window = [Screen]::FindWindowEx([IntPtr]::Zero, $window, "Microsoft.UI.Content.PopupWindowSiteBridge", [NullString]::Value)) -ne [IntPtr]::Zero) {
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
    try {
        [void] (Until "Explorer's menu" { Get-MoreOptions })
        Start-Sleep -Milliseconds 700 # It slides open.
        Press (Get-MoreOptions | Select-Object -First 1)
        $menu = Until "Explorer's whole menu" { Find-In ([AutomationElement]::RootElement) "Children" ([ControlType]::Menu) | Select-Object -First 1 }
    } catch {
        Write-Host "What's on the screen, and then what has the keyboard:"
        [AutomationElement]::RootElement.FindAll("Children", [Condition]::TrueCondition) | ForEach-Object { Write-Host "  $($_.Current.ClassName) “$($_.Current.Name)”" }
        for ($it = [AutomationElement]::FocusedElement; $it; $it = [TreeWalker]::ControlViewWalker.GetParent($it)) { Write-Host "  $($it.Current.ClassName) “$($it.Current.Name)”" }
        throw
    }
    Start-Sleep -Milliseconds 700
    Find-In $menu "Children" ([ControlType]::MenuItem) | Where-Object { $_.Current.Name -match "FileKey" }
}
function Close-Menu { [System.Windows.Forms.SendKeys]::SendWait("{ESC}"); Start-Sleep -Milliseconds 300 }

# Something to encrypt and to decrypt.
$folder = (New-Item -ItemType Directory "$env:USERPROFILE\Documents\Things of mine").FullName
[void] (New-Item -ItemType Directory "$folder\Photos")
foreach ($name in "report.txt", "Übung 100% & more.txt", "a.txt.filekey", "b.txt.filekey") { Set-Content "$folder\$name" "Hello" }

# Installing it
Start-Process $Installer
$main = Until "FileKey's window" { Get-FileKeyWindow | Where-Object { $_.Current.Name -match "FileKey" } } 90
Check "it installs, and then FileKey opens" $main
Until "the installer to end" { -not (Get-Process ([IO.Path]::GetFileNameWithoutExtension($Installer)) -ErrorAction Ignore) } | Out-Null
Check "it's in the Start menu" (Until "the Start menu" { Get-StartApps FileKey })
Check "it's in the list of installed apps" ((Get-ItemProperty "HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\FileKey").DisplayName -eq "FileKey")
$shell = New-Object -ComObject Shell.Application
Check "Windows knows its files" ($shell.NameSpace($folder).ParseName("a.txt.filekey").Type -eq "FileKey encrypted file")
Quit | Out-Null
# As if a passkey had been used here before, so FileKey asks for it at once.
Set-Content "$settings\settings.json" '{"passkey_ready": true, "welcomed": true, "open_at_login_set": true}'

# Using it in Explorer
$shell.Open($folder)
$explorer = Until "Explorer's window" { $shell.Windows() | Where-Object { $_.Document.Folder.Self.Path -eq $folder } | Select-Object -First 1 }
Start-Sleep 2
foreach ($case in @(
        @{ what = "a file"; names = , "report.txt"; item = "Encrypt with FileKey" }
        @{ what = "a folder"; names = , "Photos"; item = "Encrypt with FileKey" }
        @{ what = "files and a folder"; names = "report.txt", "Übung 100% & more.txt", "Photos"; item = "Encrypt with FileKey" }
        @{ what = "encrypted files"; names = "a.txt.filekey", "b.txt.filekey"; item = "Decrypt with FileKey" }
        @{ what = "both kinds"; names = "report.txt", "a.txt.filekey"; item = "Encrypt with FileKey" })) {
    $items = @(Open-Menu $case.names)
    Check "for $($case.what), its menu has $($case.item)" (($items | ForEach-Object { $_.Current.Name }) -join ", " -eq $case.item)
    if ($items) {
        Press $items[0]
        $said = Until "what FileKey says about $($case.what)" {
            $text = @(Get-FileKeyText) -join "`n"
            if (@($case.names | Where-Object { -not $text.Contains($_) }).Count -eq 0) { $text }
        }
        Check "and FileKey has $($case.names -join ", ")" $said
        Quit | Out-Null
    } else {
        Close-Menu
    }
}
Invoke-Item "$folder\a.txt.filekey"
Check "an encrypted file opens with it" (Until "FileKey" { @(Get-FileKeyText) -match "a\.txt\.filekey" })

# Updating it while it runs, and while Explorer has its library
$library = "$there\filekey_explorer.dll"
Check "Explorer has its library" (Get-Process explorer | Where-Object { $_.Modules.FileName -contains $library })
$first = (Get-Process FileKey).Id
$file = fsutil file queryFileID $library
Check "it updates" ((Silently $Installer) -eq 0)
Check "FileKey runs again" (Until "FileKey" { Get-Process FileKey -ErrorAction Ignore | Where-Object { $_.Id -ne $first } })
Start-Sleep 3
Check "with nothing open" (-not (Get-FileKeyWindow))
Check "the library is a new one" ((fsutil file queryFileID $library) -ne $file)
$items = @(Open-Menu "report.txt")
Check "Explorer's menu still has it" ($items.Count -eq 1)
Press $items[0]
Check "and it still works" (Until "FileKey" { @(Get-FileKeyText) -match "report\.txt" })
Quit | Out-Null
Check "it updates while it doesn't run" ((Silently $Installer) -eq 0)
Start-Sleep 2
Check "and doesn't start then" (-not (Get-Process FileKey -ErrorAction Ignore))

# Removing it, while it runs
New-ItemProperty $run "FileKey" -Value "`"$there\FileKey.exe`" --at-login" -Force | Out-Null
Start-Process "$there\FileKey.exe" "--at-login"
Start-Sleep 3
Check "it's removed" ((Silently "$there\Uninstall.exe") -eq 0)
$rest = @($there, $settings, "$env:APPDATA\Microsoft\Windows\Start Menu\Programs\FileKey.lnk", "$classes\.filekey", "$classes\FileKey.EncryptedFile",
    "$classes\AllFilesystemObjects", "$classes\CLSID\{e7fa040e-48e8-4f06-bcd5-15fda973ba97}", "$classes\CLSID\{42b65e5a-1e46-4e3a-983b-ff641985f2d6}",
    "HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\FileKey", "HKCU:\Software\Microsoft\Windows\CurrentVersion\App Paths\FileKey.exe")
try { [void] (Until "all of it to go" { -not ($rest | Where-Object { Test-Path $_ }) }) } catch { Write-Host $_ }
foreach ($what in $rest) { if (Test-Path $what) { Check "$what is gone" $false; Get-ChildItem $what -Recurse -ErrorAction Ignore | Out-String | Write-Host } }
Check "it no longer opens at login" ($null -eq (Get-Item $run).GetValue("FileKey"))
Check "it no longer runs" (-not (Get-Process FileKey -ErrorAction Ignore))
Check "its items are gone from Explorer's menu" (@(Open-Menu "report.txt").Count -eq 0)
Close-Menu
Check "the person's files are still there" ((Get-ChildItem $folder).Count -eq 5)
$explorer.Quit()
if ($failed) { Write-Host "$failed failed" } else { Write-Host "all passed" }
exit $failed
