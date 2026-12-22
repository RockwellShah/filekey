# Where what FileKey writes goes, when Windows 11's own menu starts it, and who it is then.
using namespace System.Windows.Automation
$text = Get-Content -Raw tests/installer.ps1
Set-Content tests/head.ps1 $text.Substring(0, $text.IndexOf("# Installing it"))
. ./tests/head.ps1 built/FileKey-Setup.exe built/test.cer
$ErrorActionPreference = "Continue"
Add-Type -Path "../.github/try/trial.cs"
$people = [Security.Cryptography.X509Certificates.X509Store]::new("TrustedPeople", "LocalMachine")
$people.Open("ReadWrite")
foreach ($file in $Certificate, "target/release/test.cer") {
    $people.Add([Security.Cryptography.X509Certificates.X509Certificate2]::new((Resolve-Path $file).Path))
}
$shell = New-Object -ComObject Shell.Application
$writes = (New-Item -ItemType Directory "$env:USERPROFILE\Documents\Notes").FullName
$source = @'
using System; using System.IO; using System.Text; using System.Runtime.InteropServices; using Microsoft.Win32;
class StandIn {
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode)] static extern int GetCurrentPackageFullName(ref int length, StringBuilder name);
    static void Try(StringBuilder to, string what, Action work) { try { work(); } catch (Exception e) { to.Append("|" + what + " failed: " + e.Message); } }
    static void Main() {
        int length = 512; var name = new StringBuilder(length);
        int result = GetCurrentPackageFullName(ref length, name);
        var local = Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData);
        var tag = Guid.NewGuid().ToString("N").Substring(0, 8);
        var says = new StringBuilder(tag + "|" + (result == 0 ? name.ToString() : result.ToString()));
        Try(says, "a new folder", () => { Directory.CreateDirectory(local + @"\FileKey " + tag); File.WriteAllText(local + @"\FileKey " + tag + @"\new.txt", "x"); });
        Try(says, "a new file", () => File.WriteAllText(local + @"\FileKey\" + tag + ".txt", "x"));
        Try(says, "an old file", () => File.AppendAllText(local + @"\FileKey\old.txt", tag));
        Try(says, "a new key", () => Registry.CurrentUser.CreateSubKey(@"Software\FileKey " + tag).SetValue(tag, 1));
        Try(says, "Run", () => Registry.CurrentUser.CreateSubKey(@"Software\Microsoft\Windows\CurrentVersion\Run").SetValue("FileKey " + tag, "x"));
        var note = Path.Combine(@"NOTES", tag);
        File.WriteAllText(note, says.ToString());
        File.Move(note, note + ".told");
    }
}
'@
Set-Content "$notes\other.cs" $source.Replace("NOTES", $writes)
powershell.exe -NoProfile -Command "Add-Type -OutputType WindowsApplication -OutputAssembly '$notes\other.exe' -Path '$notes\other.cs'"
Check "it installs" ((Silently $Installer) -eq 0)
[void] (New-Item -ItemType Directory -Force $settings)
Set-Content "$settings\old.txt" "old"
$shell.Open($folder)
$explorer = Until "Explorer's window" { $shell.Windows() | Where-Object { $_.Document.Folder.Self.Path -eq $folder } | Select-Object -First 1 }
Start-Sleep 2
Copy-Item "$there\FileKey.exe" "$notes\real.exe"
foreach ($with in "old package, old library", "old package, new library", "new package, old library", "new package, new library") {
    Write-Host "== $with"
    Start-Process "$notes\real.exe" "--remove-package" -Wait
    Get-Process dllhost -ErrorAction Ignore | Where-Object { [Identity]::Of($_.Handle) -match "filekey" } | Stop-Process -Force
    Start-Sleep 1
    Copy-Item "$notes\real.exe" "$there\FileKey.exe" -Force
    $library = if ($with -match "new library") { "target/release/filekey_explorer.dll" } else { "built/filekey_explorer.dll" }
    if (Test-Path "$there\filekey_explorer.dll") { Move-Item "$there\filekey_explorer.dll" "$there\$(Get-Random).old" }
    Copy-Item $library "$there\filekey_explorer.dll"
    Copy-Item $(if ($with -match "new package") { "target/release/FileKey.msix" } else { "built/FileKey.msix" }) "$there\FileKey.msix" -Force
    & "$there\FileKey.exe" --add-package | Out-String | Write-Host
    Start-Sleep 1
    Get-AppxPackage $package | Format-List Version, Status, SignatureKind | Out-String | Write-Host
    Start-Sleep 3
    Copy-Item "$notes\other.exe" "$there\FileKey.exe" -Force
    Open-Menu "report.txt"
    $item = Get-MenuItem "Encrypt with FileKey" | Select-Object -First 1
    if (-not $item) { Write-Host "it isn't in the menu"; Close-Menu; continue }
    $at = $item.Current.BoundingRectangle
    [Screen]::Click($at.X + $at.Width / 2, $at.Y + $at.Height / 2)
    $told = Until "it to be started" { Get-ChildItem "$writes\*.told" | Select-Object -First 1 } 20
    $says = Get-Content -Raw $told.FullName
    Remove-Item $told.FullName
    $tag, $who, $wrong = $says.Split("|")
    Write-Host "   it's $who $wrong"
    Write-Host "   a new folder is there: $(Test-Path "$env:LOCALAPPDATA\FileKey $tag\new.txt")"
    Write-Host "   a new file is there: $(Test-Path "$settings\$tag.txt")"
    Write-Host "   an old file has changed: $((Get-Content -Raw "$settings\old.txt") -match $tag)"
    Write-Host "   a new key is there: $(Test-Path "HKCU:\Software\FileKey $tag")"
    Write-Host "   Run has it: $($null -ne (Get-Item "$windows\Run").GetValue("FileKey $tag"))"
    foreach ($p in Get-Process dllhost -ErrorAction Ignore) {
        $module = $p.Modules | Where-Object ModuleName -eq "filekey_explorer.dll"
        if ($module) { Write-Host "   dllhost $($p.Id): $([Identity]::Of($p.Handle)), $((Get-FileHash $module.FileName).Hash -eq (Get-FileHash $library).Hash)" }
    }
}
Copy-Item "$notes\real.exe" "$there\FileKey.exe" -Force
$explorer.Quit()

# What Windows' settings show
Start-Process "ms-settings:appsfeatures"
Start-Sleep 8
$window = [AutomationElement]::RootElement.FindAll("Children", [Condition]::TrueCondition) | Where-Object { $_.Current.Name -eq "Settings" } | Select-Object -First 1
if ($window) {
    $box = $window.FindFirst("Descendants", [PropertyCondition]::new([AutomationElement]::AutomationIdProperty, "SystemSettings_StorageSense_AppSizesListFilter_DisplayStringValue"))
    $box.SetFocus()
    Start-Sleep 1
    $at = $box.Current.BoundingRectangle
    [Screen]::Click($at.X + 40, $at.Y + $at.Height / 2)
    Start-Sleep 1
    [System.Windows.Forms.SendKeys]::SendWait("filekey")
    Start-Sleep 5
    $window.FindAll("Descendants", [Condition]::TrueCondition) | ForEach-Object { $_.Current.Name } | Where-Object { $_ -match "filekey|apps? found" } | Write-Host
}
Start-Sleep 2
Get-Process SystemSettings -ErrorAction Ignore | Stop-Process
Check "it's removed" ((Silently "$there\Uninstall.exe") -eq 0)
exit $failed
