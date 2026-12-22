# Installs FileKey as a person does, uses it from Explorer's right-click menu, updates it, and removes it again. FileKey's settings on
# this computer go too, so it's for a computer that nobody uses:
#   ./tests/installer.ps1 FileKey-Setup.exe [CERTIFICATE]
# At first Windows doesn't trust FileKey's package, so FileKey is in the older menu that "Show more options" opens. CERTIFICATE is the
# one that the package is signed with (tests/sign.ps1). Once it's trusted, FileKey has to be in Windows 11's own menu too.
using namespace System.Windows.Automation
param([Parameter(Mandatory)] [string] $Installer, [string] $Certificate)
$ErrorActionPreference = "Stop"
Add-Type -AssemblyName System.Windows.Forms, UIAutomationClient, UIAutomationTypes
Add-Type -Path "$PSScriptRoot/windows.cs"
Import-Module Appx -UseWindowsPowerShell -WarningAction Ignore
$Installer = (Resolve-Path $Installer).Path
$there = "$env:LOCALAPPDATA\Programs\FileKey"
$settings = "$env:LOCALAPPDATA\FileKey"
$classes = "HKCU:\Software\Classes"
$windows = "HKCU:\Software\Microsoft\Windows\CurrentVersion"
$package = "app.filekey.FileKey"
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

# Runs an installer that shows nothing, and gives its exit code. Start-Process -Wait would wait for the FileKey that it opens too.
function Silently([string] $Program, [string] $How = "/S") {
    $process = Start-Process $Program $How -PassThru
    [void] $process.Handle
    if (-not $process.WaitForExit(120000)) { throw "$Program never ended" }
    $process.ExitCode
}

# The windows of a program, and what they say.
function Get-WindowOf([string] $Program) {
    $ids = @(Get-Process $Program -ErrorAction Ignore).Id
    $all = [AutomationElement]::RootElement.FindAll("Children", [Condition]::TrueCondition)
    $all | Where-Object { $_.Current.ProcessId -in $ids -and $_.Current.Name }
}

function Get-TextOf([string] $Program) {
    Get-WindowOf $Program | ForEach-Object { $_.FindAll("Descendants", [Condition]::TrueCondition) } | ForEach-Object { $_.Current.Name }
}

# FileKey

function Quit {
    Start-Process "$there\FileKey.exe" "--quit" -Wait
    [void] (Until "FileKey to quit" { -not (Get-Process FileKey -ErrorAction Ignore) })
}

# It's in the background all day, so it mustn't do anything there.
function Test-Rest([string] $When) {
    Start-Sleep 3
    $process = Get-Process FileKey
    $before = $process.TotalProcessorTime
    Start-Sleep 10
    $process.Refresh()
    $busy = ($process.TotalProcessorTime - $before).TotalMilliseconds
    Check "$When, FileKey rests (it was busy for $busy ms of 10 seconds)" ($busy -lt 100)
}

# Explorer's menus

# The items called $Name in Windows 11's own menu, which is a window of its own kind.
function Get-MenuItem([string] $Name) {
    $what = [AndCondition]::new(
        [PropertyCondition]::new([AutomationElement]::ControlTypeProperty, [ControlType]::MenuItem),
        [PropertyCondition]::new([AutomationElement]::NameProperty, $Name))
    foreach ($window in [Screen]::Find("Microsoft.UI.Content.PopupWindowSiteBridge")) {
        [AutomationElement]::FromHandle($window).FindAll("Descendants", $what)
    }
}

function Press-MenuItem($Item) {
    $at = $Item.Current.BoundingRectangle
    [Screen]::Click($at.X + $at.Width / 2, $at.Y + $at.Height / 2)
}

function Select-File([string[]] $Names) {
    $how = 1 + 4 + 8 + 16 # selected, and nothing else, in view, and with the keyboard
    foreach ($name in $Names) { $explorer.Document.SelectItem($explorer.Document.Folder.ParseName($name), $how); $how = 1 }
    [void] [Screen]::SetForegroundWindow($explorer.HWND)
    Start-Sleep -Milliseconds 300
}

function Close-Menu {
    foreach ($menu in 1..2) { [System.Windows.Forms.SendKeys]::SendWait("{ESC}"); Start-Sleep -Milliseconds 300 }
}

# Opens the menu for these, or goes on from there to the older one, by the key that the menu shows for that once it has been open for a
# moment. If something else comes in front, which closes the menu, it does so again.
function Open-Menu([string[]] $Names, [switch] $Older) {
    foreach ($time in 1..3) {
        Select-File $Names
        try {
            [System.Windows.Forms.SendKeys]::SendWait("+{F10}")
            [void] (Until "Explorer's menu" { Get-MenuItem "Show more options" } 10)
            Start-Sleep -Milliseconds 700
            if ($Older) {
                [System.Windows.Forms.SendKeys]::SendWait("w")
                [void] (Until "Explorer's older menu" { [OlderMenu]::Items() } 5)
                Start-Sleep -Milliseconds 700
            }
            $open = if ($Older) { [OlderMenu]::Items() } else { Get-MenuItem "Show more options" }
            if ($open) { return }
            throw "Explorer's menu closed again"
        } catch {
            $why = $_
            Close-Menu
        }
    }
    throw $why
}

# What FileKey is started with shows nowhere, so there's something else in its place meanwhile, which writes that down.
function Use-StandIn([scriptblock] $Work) {
    Move-Item "$there\FileKey.exe" "$notes\FileKey.exe"
    Copy-Item "$notes\stand-in.exe" "$there\FileKey.exe"
    try { & $Work } finally { Move-Item "$notes\FileKey.exe" "$there\FileKey.exe" -Force }
}

# What the stand-in wrote down. That's in the registry, so this also shows that Windows doesn't keep what FileKey writes there to itself
# when its package started it. Open at Login wouldn't work then.
function Get-Told {
    $key = Get-Item $written -ErrorAction Ignore
    foreach ($note in $key.Property) { $key.GetValue($note); Remove-ItemProperty $written $note }
}

# Checks that $What started FileKey once, for exactly these.
function Test-Told([string] $What, [string] $Item, [string[]] $Names) {
    $told = try { Until "FileKey to be started" { Get-Told } 15 } catch { "nothing. $_" }
    Start-Sleep 1
    $told = @($told) + @(Get-Told)
    $errand, $paths = "$told".TrimEnd("`0") -split "`0"
    $is_so = $errand -eq $Item.Split(" ")[0] -and -not (Compare-Object @($paths) @($Names | ForEach-Object { "$folder\$_" }))
    Check $What $is_so
    if (-not $is_so) { Write-Host "     FileKey was told $("$told".Replace("`0", " | "))" }
}

$folder = (New-Item -ItemType Directory "$env:USERPROFILE\Documents\Things of mine").FullName
[void] (New-Item -ItemType Directory "$folder\Photos")
foreach ($name in "report.txt", "Übung 100% & more.txt", "a.txt.filekey", "b.txt.filekey") { Set-Content "$folder\$name" "Hello" }
$notes = (New-Item -ItemType Directory "$env:TEMP\FileKey notes").FullName
$written = "HKCU:\Software\FileKey test"
Set-Content "$notes\stand-in.cs" @'
using System;
using System.IO;
using System.Text;
using Microsoft.Win32;
class StandIn {
    static void Main() {
        var told = new MemoryStream();
        Console.OpenStandardInput().CopyTo(told);
        using (var key = Registry.CurrentUser.CreateSubKey(@"Software\FileKey test"))
            key.SetValue(Guid.NewGuid().ToString(), Encoding.Unicode.GetString(told.ToArray()));
    }
}
'@
# GitHub's computers with ARM offer to install Linux at some point, in front of everything. Windows starts what does nothing instead.
$wsl = "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Image File Execution Options\wsl.exe"
New-Item $wsl -Force -ErrorAction Ignore | New-ItemProperty -Name Debugger -Value "$env:SystemRoot\System32\systray.exe" | Out-Null
Get-Process wsl -ErrorAction Ignore | Stop-Process -Force -ErrorAction Continue
# Only Windows' own PowerShell makes programs.
$make = "Add-Type -OutputType WindowsApplication -OutputAssembly '$notes\stand-in.exe' -Path '$notes\stand-in.cs'"
powershell.exe -NoProfile -Command $make

# Installing it
Start-Process $Installer
Check "it installs, and then FileKey opens" (Until "FileKey's window" { Get-WindowOf FileKey } 90)
[void] (Until "the installer to end" { -not (Get-Process ([IO.Path]::GetFileNameWithoutExtension($Installer)) -ErrorAction Ignore) })
Check "it's in the Start menu" (Until "the Start menu" { Get-StartApps FileKey })
Check "it's in the list of installed apps" ((Get-ItemProperty "$windows\Uninstall\FileKey").DisplayName -eq "FileKey")
$shell = New-Object -ComObject Shell.Application
Check "Windows knows its files" ($shell.NameSpace($folder).ParseName("a.txt.filekey").Type -eq "FileKey encrypted file")
Test-Rest "with a window open"
Quit
# As if a passkey had been used here before, so FileKey asks for it at once.
Set-Content "$settings\settings.json" '{"passkey_ready": true, "welcomed": true, "open_at_login_set": true}'

# Using it from the older menu
$shell.Open($folder)
$is_it = { $_.Document.Folder.Self.Path -eq $folder }
$explorer = Until "Explorer's window" { $shell.Windows() | Where-Object $is_it | Select-Object -First 1 }
Start-Sleep 2
$cases = @(
    @{ names = , "report.txt"; item = "Encrypt with FileKey" }
    @{ names = , "Photos"; item = "Encrypt with FileKey" }
    @{ names = "report.txt", "Übung 100% & more.txt", "Photos"; item = "Encrypt with FileKey" }
    @{ names = "a.txt.filekey", "b.txt.filekey"; item = "Decrypt with FileKey" }
    @{ names = "report.txt", "a.txt.filekey"; item = "Encrypt with FileKey" })
function Test-OlderMenu($Case) {
    $what = "the older menu for $($Case.names -join ", ")"
    Open-Menu $Case.names -Older
    $items = @([OlderMenu]::Items()) -match "FileKey"
    Check "$what has $($Case.item)" ("$items" -eq $Case.item)
    if ($items) { [OlderMenu]::Press($items[0]); Test-Told "and that starts FileKey with them" $Case.item $Case.names } else { Close-Menu }
}
Use-StandIn {
    foreach ($case in $cases) { Test-OlderMenu $case }
    # Enter opens what's selected, whatever that is.
    $open = @(Get-Process notepad -ErrorAction Ignore).Id
    Select-File "report.txt", "Photos"
    [System.Windows.Forms.SendKeys]::SendWait("{ENTER}")
    Start-Sleep 4
    Check "Enter never encrypts anything" (-not (Get-Told))
    Get-Process notepad -ErrorAction Ignore | Where-Object { $_.Id -notin $open } | Stop-Process
    $explorer.Navigate2($folder)
    [void] (Until "Explorer to be back" { $explorer.Document.Folder.Self.Path -eq $folder })
}
# Windows asks for the passkey in a window of its own, which doesn't stay behind.
function Test-Passkey([string] $What) {
    $asks = { "$(Get-TextOf CredentialUIBroker)" -match "Passkey for filekey\.app" }
    Check $What $(try { Until "Windows' passkey window" $asks } catch { Write-Host "     $_" })
    Quit
    Check "that ends when FileKey quits" $(try { Until "it to go" { -not (& $asks) } 5 } catch { Write-Host "     $_" })
}
Open-Menu "report.txt" -Older
[OlderMenu]::Press("Encrypt with FileKey")
Test-Passkey "FileKey itself has Windows ask for the passkey"
# These aren't FileKey's files at all, and it says so at once.
function Test-Decrypt([string] $What) {
    Check $What (Until "what FileKey says" {
        $text = "$(Get-TextOf FileKey)"
        $text -match "a\.txt\.filekey" -and $text -match "b\.txt\.filekey"
    })
}
Open-Menu "a.txt.filekey", "b.txt.filekey" -Older
[OlderMenu]::Press("Decrypt with FileKey")
Test-Decrypt "it takes files to decrypt"
Quit
foreach ($name in "a", "b") { Invoke-Item "$folder\$name.txt.filekey" }
Test-Decrypt "encrypted files open with it, all at once"

# Updating it while it runs, and while Explorer has its library
$library = "$there\filekey_explorer.dll"
$used = [Library]::LoadLibraryW($library)
$first = (Get-Process FileKey).Id
$file = fsutil file queryFileID $library
Check "it updates" ((Silently $Installer) -eq 0)
Check "FileKey runs again" (Until "FileKey" { Get-Process FileKey -ErrorAction Ignore | Where-Object { $_.Id -ne $first } })
Test-Rest "with nothing open"
Check "nothing opened" (-not (Get-WindowOf FileKey))
Check "the library is a new one" ((fsutil file queryFileID $library) -ne $file)
[void] [Library]::FreeLibrary($used)
Quit
Check "it updates while it doesn't run" ((Silently $Installer) -eq 0)
Start-Sleep 2
Check "and doesn't start then" (-not (Get-Process FileKey -ErrorAction Ignore))
# Explorer has had the library since it was used from there, which can go only once Explorer lets go of it.
Check "nothing old is left but that" (@(Get-ChildItem "$there\*.old").Count -le 1)
Use-StandIn { Test-OlderMenu $cases[0] }

# Using it from Windows 11's own menu
if ($Certificate) {
    Check "Windows doesn't take a package from just anyone" (-not (Get-AppxPackage $package))
    $trusted = [Security.Cryptography.X509Certificates.X509Certificate2]::new((Resolve-Path $Certificate).Path)
    $people = [Security.Cryptography.X509Certificates.X509Store]::new("TrustedPeople", "LocalMachine")
    $people.Open("ReadWrite")
    $people.Add($trusted)
    foreach ($time in "it installs with its package", "and once more") {
        Check $time ((Silently $Installer) -eq 0)
        Get-AppxPackage $package | Format-List Name, Version, Architecture, Status | Out-String | Write-Host
        Check "Windows has it" ((Get-AppxPackage $package).Status -eq "Ok")
        Start-Sleep 3
        Use-StandIn {
            foreach ($case in $cases + @{ names = "a.txt.filekey", "report.txt"; item = "Encrypt with FileKey" }) {
                Open-Menu $case.names
                $item = try { Until "it" { Get-MenuItem $case.item | Select-Object -First 1 } 5 } catch { $null }
                Check "Windows 11's own menu for $($case.names -join ", ") has $($case.item)" $item
                if ($item) {
                    Press-MenuItem $item
                    Test-Told "and that starts FileKey with them" $case.item $case.names
                } else {
                    Close-Menu
                }
            }
            # It's in the older menu too, and not twice.
            Test-OlderMenu $cases[0]
        }
        Open-Menu "report.txt"
        Press-MenuItem (Until "FileKey in the menu" { Get-MenuItem "Encrypt with FileKey" | Select-Object -First 1 })
        Test-Passkey "FileKey itself has Windows ask for the passkey from there too"
    }
}

# Removing it, while it runs
New-ItemProperty "$windows\Run" "FileKey" -Value "`"$there\FileKey.exe`" --at-login" -Force | Out-Null
Start-Process "$there\FileKey.exe" "--at-login"
Start-Sleep 3
Check "it's removed" ((Silently "$there\Uninstall.exe") -eq 0)
$all = @(
    $there
    $settings
    "$env:APPDATA\Microsoft\Windows\Start Menu\Programs\FileKey.lnk"
    "$windows\Uninstall\FileKey"
    "$windows\App Paths\FileKey.exe"
    "$classes\.filekey"
    "$classes\FileKey.EncryptedFile"
    "$classes\AllFilesystemObjects"
    "$classes\CLSID\{e7fa040e-48e8-4f06-bcd5-15fda973ba97}"
    "$classes\CLSID\{42b65e5a-1e46-4e3a-983b-ff641985f2d6}")
try { [void] (Until "all of it to go" { -not ($all | Where-Object { Test-Path $_ }) }) } catch { Write-Host $_ }
foreach ($what in $all) {
    Check "$what is gone" (-not (Test-Path $what))
    Get-ChildItem $what -Recurse -ErrorAction Ignore | Out-String | Write-Host
}
Check "Windows no longer has its package" (-not (Get-AppxPackage $package))
Check "it no longer opens at login" ($null -eq (Get-Item "$windows\Run").GetValue("FileKey"))
Check "it no longer runs" (-not (Get-Process FileKey -ErrorAction Ignore))
Open-Menu "report.txt" -Older
Check "nothing of it is in Explorer's menu" (-not (@([OlderMenu]::Items()) -match "FileKey"))
Close-Menu
Check "the person's files are still there" ((Get-ChildItem $folder).Count -eq 5)

# Where a person's own folder has a name like this one, Windows has to find the package there too.
if ($Certificate) {
    $odd = "$env:LOCALAPPDATA\Jürgen #1 100% 日本"
    Check "it installs in a folder with any name" ((Silently $Installer "/S /D=$odd\FileKey") -eq 0)
    Check "Windows has its package" ((Get-AppxPackage $package).Status -eq "Ok")
    Check "it's removed from there" ((Silently "$odd\FileKey\Uninstall.exe") -eq 0)
    try { [void] (Until "it to go" { -not (Test-Path "$odd\FileKey") -and -not (Get-AppxPackage $package) }) } catch { Check "all of it is gone" $false }
}
$explorer.Quit()
Remove-Item $wsl -ErrorAction Ignore
if ($Certificate) { $people.Remove($trusted) }
if ($failed) { Write-Host "$failed failed" } else { Write-Host "all passed" }
exit $failed
