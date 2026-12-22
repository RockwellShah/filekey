# While this is being built: goes through FileKey's first windows on this computer, and says which windows are there at each step.
Add-Type -AssemblyName System.Windows.Forms
Add-Type @"
using System; using System.Text; using System.Collections.Generic; using System.Runtime.InteropServices;
public static class Look {
  delegate bool Each(IntPtr window, IntPtr more);
  [DllImport("user32.dll")] static extern bool EnumWindows(Each each, IntPtr more);
  [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetClassNameW(IntPtr window, StringBuilder text, int room);
  [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetWindowTextW(IntPtr window, StringBuilder text, int room);
  [DllImport("user32.dll")] static extern bool IsWindowVisible(IntPtr window);
  [DllImport("user32.dll")] static extern IntPtr GetForegroundWindow();
  [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr window, out uint process);
  [DllImport("user32.dll")] static extern bool GetWindowRect(IntPtr window, out Area area);
  public struct Area { public int Left, Top, Right, Bottom; }
  public static List<string> Windows() {
    var lines = new List<string>();
    var front = GetForegroundWindow();
    EnumWindows((window, _) => {
      if (!IsWindowVisible(window)) return true;
      var name = new StringBuilder(256); GetClassNameW(window, name, 256);
      var title = new StringBuilder(256); GetWindowTextW(window, title, 256);
      uint process; GetWindowThreadProcessId(window, out process);
      Area at; GetWindowRect(window, out at);
      string program; try { program = System.Diagnostics.Process.GetProcessById((int)process).ProcessName; } catch { program = "?"; }
      lines.Add((window == front ? "* " : "  ") + program + " | " + name + " | " + title + " | " + at.Left + "," + at.Top + " "
        + (at.Right - at.Left) + "x" + (at.Bottom - at.Top));
      return true;
    }, IntPtr.Zero);
    return lines;
  }
}
"@
function Say($what) { "---- $what"; [Look]::Windows() }
function Press($keys, $seconds) { [System.Windows.Forms.SendKeys]::SendWait($keys); Start-Sleep $seconds }
$filekey = (Resolve-Path target/debug/filekey.exe).Path
$folder = (New-Item -ItemType Directory -Force "$env:USERPROFILE\Documents\Look").FullName
Set-Content "$folder\report.txt" "Hello"
Say "before"
Start-Process $filekey -RedirectStandardError "$folder\said.txt"
Start-Sleep 6
Say "FileKey is opened for the first time"
Press "{ENTER}" 3
Say "Let's Go"
Press "{TAB}{ENTER}" 4
Say "Encrypt Files"
Press "{ESC}" 2
Start-Process $filekey -ArgumentList "--encrypt", "$folder\report.txt"
Start-Sleep 3
Say "a file is encrypted for the first time"
Press "{ENTER}" 7
Say "Create Passkey"
Start-Process $filekey -ArgumentList "--quit" -Wait
Start-Sleep 2
Say "FileKey quits"
"still running: $(@(Get-Process filekey -ErrorAction Ignore).Count)"
Get-ChildItem $folder | Format-Table Name, Length
Get-Content "$folder\said.txt"
Get-ChildItem "$env:LOCALAPPDATA\FileKey" -Recurse | Format-Table FullName, Length
Get-ItemProperty HKCU:\Software\Microsoft\Windows\CurrentVersion\Run | Out-String
$global:LASTEXITCODE = 0
