# What someone sees whose processor has no instructions for encryption, with a FileKey that was made to think so: message.ps1 PROGRAM
param([Parameter(Mandatory)] [string] $Program)
$ErrorActionPreference = "Stop"
$Program = (Resolve-Path $Program).Path
Add-Type -AssemblyName System.Windows.Forms, System.Drawing
Add-Type -TypeDefinition @"
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Text;

public static class Shown {
    [StructLayout(LayoutKind.Sequential)] public struct Rect { public int Left, Top, Right, Bottom; }
    delegate bool Each(IntPtr window, IntPtr extra);
    [DllImport("user32.dll")] static extern bool EnumWindows(Each each, IntPtr extra);
    [DllImport("user32.dll")] static extern bool EnumChildWindows(IntPtr window, Each each, IntPtr extra);
    [DllImport("user32.dll")] static extern bool IsWindowVisible(IntPtr window);
    [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr window, out uint process);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetWindowTextW(IntPtr window, StringBuilder text, int size);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetClassNameW(IntPtr window, StringBuilder text, int size);
    [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr window, out Rect rect);
    [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] public static extern bool PostMessageW(IntPtr window, uint message, IntPtr a, IntPtr b);

    public static List<IntPtr> Of(int process) {
        var found = new List<IntPtr>();
        EnumWindows((window, _) => {
            uint owner;
            GetWindowThreadProcessId(window, out owner);
            if (owner == process && IsWindowVisible(window)) found.Add(window);
            return true;
        }, IntPtr.Zero);
        return found;
    }

    public static string Says(IntPtr window) {
        var texts = new List<string>();
        Each add = (part, _) => {
            StringBuilder text = new StringBuilder(500), kind = new StringBuilder(100);
            GetWindowTextW(part, text, 500);
            GetClassNameW(part, kind, 100);
            texts.Add(kind + ": \"" + text + "\"");
            return true;
        };
        add(window, IntPtr.Zero);
        EnumChildWindows(window, add, IntPtr.Zero);
        return string.Join(", ", texts);
    }
}
"@
Get-Process WWAHost, CloudExperienceHost, UserOOBEBroker, SystemSettings -ErrorAction Ignore | Stop-Process -Force -ErrorAction Continue
(New-Object -ComObject Shell.Application).MinimizeAll()

$first = Start-Process $Program -PassThru
$null = $first.Handle # Or its exit code can't be read later.
for ($i = 0; $i -lt 100 -and -not ($windows = [Shown]::Of($first.Id)).Count; $i++) { Start-Sleep -Milliseconds 100 }
"RESULT message: $($windows.Count) window(s)"
foreach ($window in $windows) { "RESULT message: $([Shown]::Says($window)), in front: $([Shown]::GetForegroundWindow() -eq $window)" }
Start-Sleep 1
$at = [Shown+Rect]::new()
[void] [Shown]::GetWindowRect($windows[0], [ref] $at)
$picture = [System.Drawing.Bitmap]::new($at.Right - $at.Left, $at.Bottom - $at.Top)
[System.Drawing.Graphics]::FromImage($picture).CopyFromScreen($at.Left, $at.Top, 0, 0, $picture.Size)
$file = [System.IO.MemoryStream]::new()
$picture.Save($file, [System.Drawing.Imaging.ImageFormat]::Png)
[Convert]::ToBase64String($file.ToArray()) -split "(.{4000})" | Where-Object { $_ } | ForEach-Object { "PICTURE $_" }

# More copies, as when several files are opened together.
$clock = [Diagnostics.Stopwatch]::StartNew()
$more = 1..3 | ForEach-Object { $copy = Start-Process $Program -PassThru; $null = $copy.Handle; $copy }
$more | ForEach-Object { [void] $_.WaitForExit(20000) }
"RESULT message: three more copies went after $($clock.ElapsedMilliseconds) ms with $($more.ExitCode -join ', '), and showed $(($more | ForEach-Object { [Shown]::Of($_.Id).Count } | Measure-Object -Sum).Sum) windows"
[void] [Shown]::PostMessageW($windows[0], 0x10, [IntPtr]::Zero, [IntPtr]::Zero)
"RESULT message: gone once it's closed: $($first.WaitForExit(10000)), with $($first.ExitCode)"
$quit = Start-Process $Program "--quit" -PassThru
$null = $quit.Handle
"RESULT message: --quit goes by itself: $($quit.WaitForExit(10000)), with $($quit.ExitCode)"
$version = & $Program --version | Out-String
"RESULT message: --version says $($version.Trim())"
