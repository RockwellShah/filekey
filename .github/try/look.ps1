# Installs FileKey as a person does, uses it from Explorer's right-click menu, updates it while it runs, and removes it again. FileKey's
# settings on this computer go too, so it's for a computer that nobody uses:
#   ./tests/installer.ps1 FileKey-1.0.exe
using namespace System.Windows.Automation
param([Parameter(Mandatory)] [string] $Installer)
$ErrorActionPreference = "Stop"
Add-Type -AssemblyName System.Windows.Forms, UIAutomationClient, UIAutomationTypes
Add-Type @"
using System; using System.ComponentModel; using System.Runtime.InteropServices; using System.Security.Principal; using System.Text;
public static class Screen {
    [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr window);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern IntPtr FindWindowEx(IntPtr of, IntPtr after, string kind, string title);
}
// Starts programs as Windows does for a person: not as an administrator. On GitHub's computers everything runs as one, and there
// Explorer looks past what's registered for just one person.
public static class Person {
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)] struct Startup {
        public int size; public string reserved, desktop, title; public int x, y, width, height, columns, rows, fill, flags;
        public short show, more; public IntPtr moreOf, input, output, error;
    }
    [StructLayout(LayoutKind.Sequential)] struct Started { public IntPtr process, thread; public int processId, threadId; }
    [StructLayout(LayoutKind.Sequential)] struct Label { public IntPtr sid; public int attributes; }
    [DllImport("advapi32.dll", SetLastError = true)] static extern bool SaferCreateLevel(int scope, int level, int flags, out IntPtr handle, IntPtr reserved);
    [DllImport("advapi32.dll", SetLastError = true)] static extern bool SaferComputeTokenFromLevel(IntPtr level, IntPtr given, out IntPtr token, int flags, IntPtr reserved);
    [DllImport("advapi32.dll", SetLastError = true, CharSet = CharSet.Unicode)] static extern bool ConvertStringSidToSidW(string text, out IntPtr sid);
    [DllImport("advapi32.dll", SetLastError = true, CharSet = CharSet.Unicode)] static extern bool ConvertStringSecurityDescriptorToSecurityDescriptorW(string text, int revision, out IntPtr descriptor, out int size);
    [DllImport("advapi32.dll", SetLastError = true)] static extern bool GetSecurityDescriptorDacl(IntPtr descriptor, out bool present, out IntPtr list, out bool defaulted);
    [DllImport("advapi32.dll", SetLastError = true)] static extern bool SetTokenInformation(IntPtr token, int kind, ref Label label, int size);
    [DllImport("advapi32.dll", SetLastError = true)] static extern bool SetTokenInformation(IntPtr token, int kind, ref IntPtr list, int size);
    [DllImport("advapi32.dll", SetLastError = true, CharSet = CharSet.Unicode)] static extern bool CreateProcessAsUserW(IntPtr token, string program, StringBuilder command, IntPtr process, IntPtr thread, bool inherit, int flags, IntPtr environment, string folder, ref Startup startup, out Started started);
    [DllImport("kernel32.dll")] static extern int WaitForSingleObject(IntPtr handle, int time);
    [DllImport("kernel32.dll")] static extern bool GetExitCodeProcess(IntPtr process, out int code);
    static void Must(bool done) { if (!done) throw new Win32Exception(); }
    static IntPtr Token() {
        IntPtr level, token, medium, descriptor, list; int size; bool present, defaulted;
        Must(SaferCreateLevel(2, 0x20000, 1, out level, IntPtr.Zero)); // a normal user
        Must(SaferComputeTokenFromLevel(level, IntPtr.Zero, out token, 0, IntPtr.Zero));
        Must(ConvertStringSidToSidW("S-1-16-8192", out medium));
        var label = new Label { sid = medium, attributes = 0x20 };
        Must(SetTokenInformation(token, 25, ref label, Marshal.SizeOf(label) + 12));
        var me = WindowsIdentity.GetCurrent().User.Value;
        Must(ConvertStringSecurityDescriptorToSecurityDescriptorW("D:(A;;GA;;;SY)(A;;GA;;;" + me + ")", 1, out descriptor, out size));
        Must(GetSecurityDescriptorDacl(descriptor, out present, out list, out defaulted));
        Must(SetTokenInformation(token, 6, ref list, IntPtr.Size));
        return token;
    }
    static Started Go(string command) {
        Started started; var startup = new Startup { desktop = "winsta0\\default" }; startup.size = Marshal.SizeOf(startup);
        Must(CreateProcessAsUserW(Token(), null, new StringBuilder(command), IntPtr.Zero, IntPtr.Zero, false, 0, IntPtr.Zero, null, ref startup, out started));
        return started;
    }
    public static void Start(string command) { Go(command); }
    public static int Run(string command, int seconds) {
        var process = Go(command).process; int code;
        if (WaitForSingleObject(process, seconds * 1000) != 0) throw new TimeoutException(command + " never ended");
        Must(GetExitCodeProcess(process, out code));
        return code;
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

function Press($Element) { $Element.GetCurrentPattern([InvokePattern]::Pattern).Invoke() }

# FileKey's windows, and what they say.
function Get-FileKeyWindow {
    $ids = @(Get-Process FileKey -ErrorAction Ignore).Id
    [AutomationElement]::RootElement.FindAll("Children", [Condition]::TrueCondition) | Where-Object { $_.Current.ProcessId -in $ids -and $_.Current.Name }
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
        Start-Sleep -Milliseconds 700
        [System.Windows.Forms.SendKeys]::SendWait("w") # The key that the menu shows beside it, once it has been open for a moment.
        $menu = Until "Explorer's whole menu" { Find-In ([AutomationElement]::RootElement) "Children" ([ControlType]::Menu) | Select-Object -First 1 }
    } catch {
        Write-Host "What's on the screen, and then what has the keyboard:"
        [AutomationElement]::RootElement.FindAll("Children", [Condition]::TrueCondition) | ForEach-Object { Write-Host "  $($_.Current.ClassName) “$($_.Current.Name)”" }
        for ($it = [AutomationElement]::FocusedElement; $it; $it = [TreeWalker]::ControlViewWalker.GetParent($it)) { Write-Host "  $($it.Current.ClassName) “$($it.Current.Name)”" }
        throw
    }
    Start-Sleep -Milliseconds 700
    Find-In $menu "Children" ([ControlType]::MenuItem)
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
        $items = @(Open-Menu $names)
        Write-Host "$What, for $($names -join ' and '): $(($items | ForEach-Object { $_.Current.Name }) -join ', ')"
        Close-Menu; Close-Menu
    }
    Write-Host "$What, Explorer has the library: $([bool] (Get-Process explorer | Where-Object { $_.Modules.FileName -contains "$there\filekey_explorer.dll" }))"
}
function Show-Folder {
    $script:explorer = Until "Explorer's window" { $shell.Windows() | Where-Object { $_.Document.Folder.Self.Path -eq $folder } | Select-Object -First 1 }
    Start-Sleep 2
}
Write-Host "UAC is $((Get-ItemProperty HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System).EnableLUA)"
whoami /groups | Select-String "Label" | Write-Host
$shell = New-Object -ComObject Shell.Application
[void] (Silently $Installer)
$shell.Open($folder); Show-Folder
Look "as an administrator, as it's installed"

foreach ($name in "Encrypt", "Decrypt") {
    $key = "HKCU:\Software\Classes\AllFilesystemObjects\shell\FileKey.$name"
    New-Item "$key\command" -Force -Value "`"$there\FileKey.exe`" --$($name.ToLower()) `"%1`"" | Out-Null
}
Look "as an administrator, with a command beside the handler"
foreach ($name in "Encrypt", "Decrypt") { Remove-Item "HKCU:\Software\Classes\AllFilesystemObjects\shell\FileKey.$name\command" }

$ids = "{e7fa040e-48e8-4f06-bcd5-15fda973ba97}", "{42b65e5a-1e46-4e3a-983b-ff641985f2d6}"
foreach ($id in $ids) { Copy-Item "HKCU:\Software\Classes\CLSID\$id" "HKLM:\Software\Classes\CLSID\$id" -Recurse }
Look "as an administrator, with the classes for everyone"
foreach ($id in $ids) { Remove-Item "HKLM:\Software\Classes\CLSID\$id" -Recurse }

$explorer.Quit()
Set-ItemProperty "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon" AutoRestartShell 0
Stop-Process -Name explorer -Force
Start-Sleep 2
[Person]::Start("$env:windir\explorer.exe")
Start-Sleep 8
[Person]::Run("cmd.exe /c whoami /groups > `"$env:TEMP\who.txt`"", 20)
Get-Content "$env:TEMP\who.txt" | Select-String "Label|Administrators" | Write-Host
[Person]::Start("$env:windir\explorer.exe `"$folder`""); Show-Folder
Look "as a person, as it's installed"
$items = @(Open-Menu "report.txt")
$mine = $items | Where-Object { $_.Current.Name -match "FileKey" } | Select-Object -First 1
if ($mine) { Press $mine; Start-Sleep 5; Get-FileKeyText | ForEach-Object { Write-Host "  says $_" } }
exit 0
