# What isn't known yet about FileKey on real Windows.
using namespace System.Windows.Automation
$text = Get-Content -Raw tests/installer.ps1
Set-Content tests/head.ps1 $text.Substring(0, $text.IndexOf("# Installing it"))
. ./tests/head.ps1 built/FileKey-Setup.exe built/test.cer
$ErrorActionPreference = "Continue"
Add-Type -Path "../.github/try/trial.cs"
$trusted = [Security.Cryptography.X509Certificates.X509Certificate2]::new((Resolve-Path $Certificate).Path)
$people = [Security.Cryptography.X509Certificates.X509Store]::new("TrustedPeople", "LocalMachine")
$people.Open("ReadWrite")
$shell = New-Object -ComObject Shell.Application

$many = @{}
foreach ($kind in "txt", "filekey") {
    $many[$kind] = (New-Item -ItemType Directory "$env:USERPROFILE\Documents\Many $kind").FullName
    foreach ($n in 1..2000) { [IO.File]::WriteAllText("$($many[$kind])\A name of a file as people have them $n.$kind", "Hello") }
}
$shell.Open($folder)
$explorer = Until "Explorer's window" { $shell.Windows() | Where-Object { $_.Document.Folder.Self.Path -eq $folder } | Select-Object -First 1 }
Start-Sleep 2

function Go([string] $Where) {
    $explorer.Navigate2($Where)
    [void] (Until "Explorer to be there" { $explorer.Document.Folder.Self.Path -eq $Where })
    Start-Sleep 2
}

# Selects 2,000 files, opens the menus, and says how long each took.
function Measure-Many([string] $What, [string] $Kind, [string] $Item) {
    Go $many[$Kind]
    [void] [Screen]::SetForegroundWindow($explorer.HWND)
    Start-Sleep -Milliseconds 300
    [System.Windows.Forms.SendKeys]::SendWait("^a")
    Start-Sleep 2
    Write-Host "== $What, $($explorer.Document.SelectedItems().Count) files: $Kind"
    foreach ($menu in "new", "older") {
        $blocked = [Blocked]::new($explorer.HWND)
        $watch = [Diagnostics.Stopwatch]::StartNew()
        [System.Windows.Forms.SendKeys]::SendWait("+{F10}")
        [void] (Until "Explorer's menu" { Get-MenuItem "Show more options" } 90)
        Write-Host "   the $menu menu: Windows 11's own after $($watch.ElapsedMilliseconds) ms"
        Start-Sleep 1
        if ($menu -eq "older") {
            $watch.Restart()
            [System.Windows.Forms.SendKeys]::SendWait("w")
            [void] (Until "Explorer's older menu" { [OlderMenu]::Items() } 90)
            Write-Host "   the older one $($watch.ElapsedMilliseconds) ms after that"
            Start-Sleep 1
        }
        Write-Host "   meanwhile Explorer didn't answer for at most $($blocked.End()) ms"
        if (-not $Item) { Close-Menu; continue }
        $is = if ($menu -eq "older") { @([OlderMenu]::Items()) -match "FileKey" | Select-Object -First 1 } else { Get-MenuItem $Item | Select-Object -First 1 }
        Check "the $menu menu has $Item" $is
        if (-not $is) { Close-Menu; continue }
        $blocked = [Blocked]::new($explorer.HWND)
        $watch.Restart()
        if ($menu -eq "older") { [OlderMenu]::Press($is) } else {
            $at = $is.Current.BoundingRectangle
            [Screen]::Click($at.X + $at.Width / 2, $at.Y + $at.Height / 2)
        }
        $told = Until "FileKey to be started" { Get-Told } 90
        Write-Host "   FileKey had them after $($watch.ElapsedMilliseconds) ms: $("$told".TrimEnd("`0").Split("`0").Count - 1) paths"
        Write-Host "   meanwhile Explorer didn't answer for at most $($blocked.End()) ms"
    }
}

Measure-Many "without FileKey" "txt" ""
Measure-Many "without FileKey" "filekey" ""

# In the older menu only
Check "it installs" ((Silently $Installer) -eq 0)
Quit
Use-StandIn {
    Measure-Many "older menu only" "txt" "Encrypt with FileKey"
    Measure-Many "older menu only" "filekey" "Decrypt with FileKey"
}

# Its package, in a folder with an odd name
$people.Add($trusted)
Check "it's removed" ((Silently "$there\Uninstall.exe") -eq 0)
$usual = $there
$there = "$env:LOCALAPPDATA\Jürgen #1 100% ü&'+=;,(x) [y] 日本\FileKey"
$process = Start-Process $Installer "/S /D=$there" -PassThru
[void] $process.Handle
Check "it installs in an odd folder" ($process.WaitForExit(120000) -and $process.ExitCode -eq 0)
Get-ChildItem -LiteralPath $there | Out-String | Write-Host
Get-AppxPackage $package | Format-List * | Out-String | Write-Host
Check "Windows has the package" ((Get-AppxPackage $package).Status -eq "Ok")
Check "the older items aren't there" (-not (Test-Path "$classes\AllFilesystemObjects\shell\FileKey.Encrypt"))
Move-Item -LiteralPath "$there\FileKey.exe" "$notes\FileKey.exe"
Copy-Item "$notes\stand-in.exe" -Destination ([WildcardPattern]::Escape("$there\FileKey.exe"))
Go $folder
Open-Menu "report.txt"
$item = Get-MenuItem "Encrypt with FileKey" | Select-Object -First 1
Check "the menu has it" $item
if ($item) {
    $at = $item.Current.BoundingRectangle
    [Screen]::Click($at.X + $at.Width / 2, $at.Y + $at.Height / 2)
    Test-Told "and it starts" "Encrypt with FileKey" "report.txt"
} else { Close-Menu }
Copy-Item "$notes\FileKey.exe" -Destination $([WildcardPattern]::Escape("$there\FileKey.exe")) -Force
Remove-Item "$notes\FileKey.exe"
$process = Start-Process -FilePath "$there\Uninstall.exe" "/S" -PassThru
[void] $process.WaitForExit(120000)
Start-Sleep 5
Check "it's gone from there" (-not (Test-Path -LiteralPath $there))
Check "and so is its package" (-not (Get-AppxPackage $package))
$there = $usual

# In both menus
Check "it installs with its package" ((Silently $Installer) -eq 0)
Quit
Use-StandIn {
    Measure-Many "both menus" "txt" "Encrypt with FileKey"
    Measure-Many "both menus" "filekey" "Decrypt with FileKey"
}

# Who FileKey is when that menu starts it, and where its settings go
Set-Content "$settings\settings.json" '{"passkey_ready": true, "welcomed": true, "open_at_login_set": true}'
Go $folder
Open-Menu "a.txt.filekey", "b.txt.filekey"
$item = Get-MenuItem "Decrypt with FileKey" | Select-Object -First 1
$at = $item.Current.BoundingRectangle
[Screen]::Click($at.X + $at.Width / 2, $at.Y + $at.Height / 2)
$fk = Until "FileKey" { Get-Process FileKey -ErrorAction Ignore }
Start-Sleep 4
Write-Host "FileKey's package: $([Identity]::Of($fk.Handle))"
Get-CimInstance Win32_Process -Filter "Name='FileKey.exe' or Name='dllhost.exe'" | Format-List ProcessId, ParentProcessId, CommandLine | Out-String | Write-Host
foreach ($p in Get-Process dllhost) { Write-Host "dllhost $($p.Id): $([Identity]::Of($p.Handle))" }
"$(Get-FileKeyText)" | Write-Host
Get-ChildItem -Recurse "$env:LOCALAPPDATA\FileKey", "$env:LOCALAPPDATA\Packages\app.filekey*" -ErrorAction Ignore | Format-Table FullName, LastWriteTime | Out-String -Width 200 | Write-Host
Quit

# The real one with 2,000 files that aren't FileKey's
Go $many["filekey"]
[void] [Screen]::SetForegroundWindow($explorer.HWND)
[System.Windows.Forms.SendKeys]::SendWait("^a")
Start-Sleep 2
[System.Windows.Forms.SendKeys]::SendWait("+{F10}")
[void] (Until "Explorer's menu" { Get-MenuItem "Show more options" } 90)
Start-Sleep 1
$item = Get-MenuItem "Decrypt with FileKey" | Select-Object -First 1
$at = $item.Current.BoundingRectangle
[Screen]::Click($at.X + $at.Width / 2, $at.Y + $at.Height / 2)
$fk = Until "FileKey" { Get-Process FileKey -ErrorAction Ignore }
foreach ($n in 1..6) { Start-Sleep 2; $fk.Refresh(); Write-Host "after $($n * 2) s: busy for $($fk.TotalProcessorTime.TotalMilliseconds) ms, $([int] ($fk.WorkingSet64 / 1MB)) MB, answers: $($fk.Responding)" }
"$(Get-FileKeyText)".Substring(0, 600) | Write-Host
Quit

# What Windows' settings show
$explorer.Quit()
Start-Process "ms-settings:appsfeatures"
Start-Sleep 8
[System.Windows.Forms.SendKeys]::SendWait("{TAB}")
Start-Sleep 1
$window = [AutomationElement]::RootElement.FindAll("Children", [Condition]::TrueCondition) | Where-Object { $_.Current.Name -eq "Settings" } | Select-Object -First 1
if ($window) {
    $box = $window.FindAll("Descendants", [PropertyCondition]::new([AutomationElement]::ControlTypeProperty, [ControlType]::Edit))
    $box | ForEach-Object { Write-Host "a box: $($_.Current.Name) | $($_.Current.AutomationId)" }
    $search = $box | Where-Object { $_.Current.Name -match "apps" } | Select-Object -First 1
    if ($search) { $search.SetFocus(); Start-Sleep 1; [System.Windows.Forms.SendKeys]::SendWait("filekey"); Start-Sleep 5 }
    $window.FindAll("Descendants", [Condition]::TrueCondition) | ForEach-Object { $_.Current.Name } | Where-Object { $_ -match "filekey" } | Write-Host
}
Start-Sleep 2
Get-Process SystemSettings -ErrorAction Ignore | Stop-Process
Check "it's removed" ((Silently "$there\Uninstall.exe") -eq 0)
exit $failed
