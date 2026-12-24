# What tests/installer.ps1 and tests/package.ps1 share: looking at FileKey's windows and at Explorer's menus, a security key, and the files
# to use there. Both read this in, once they've said in $program how FileKey is started. All of it is for a computer that nobody uses.
using namespace System.Windows.Automation
$ErrorActionPreference = "Stop"
Add-Type -AssemblyName System.Windows.Forms, UIAutomationClient, UIAutomationTypes
Add-Type -Path "$PSScriptRoot/windows.cs"
Import-Module Appx -UseWindowsPowerShell -WarningAction Ignore
$shell = New-Object -ComObject Shell.Application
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

# FileKey

# The windows of a program, and what they say.
function Get-WindowOf([string] $Program) {
    $ids = @(Get-Process $Program -ErrorAction Ignore).Id
    $all = [AutomationElement]::RootElement.FindAll("Children", [Condition]::TrueCondition)
    $all | Where-Object { $_.Current.ProcessId -in $ids -and $_.Current.Name }
}

function Get-TextOf([string] $Program) {
    Get-WindowOf $Program | ForEach-Object { $_.FindAll("Descendants", [Condition]::TrueCondition) } | ForEach-Object { $_.Current.Name }
}

# Presses what's called $Name in FileKey's windows.
function Press([string] $Name) {
    $is_it = [PropertyCondition]::new([AutomationElement]::NameProperty, $Name)
    $it = Until "$Name in FileKey's window" { Get-WindowOf FileKey | ForEach-Object { $_.FindFirst("Descendants", $is_it) } | Select-Object -First 1 }
    $how = $null
    if ($it.TryGetCurrentPattern([TogglePattern]::Pattern, [ref] $how)) { $how.Toggle() } else { $it.GetCurrentPattern([InvokePattern]::Pattern).Invoke() }
}

function Quit {
    # It has no terminal, so PowerShell waits for it only when there's something to do with what it says.
    & $program --quit | Out-Null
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

# As if a passkey had been used here before, so FileKey asks for it at once.
function Set-Used([string] $Settings) {
    Set-Content "$Settings\settings.json" '{"passkey_ready": true, "welcomed": true, "open_at_login_set": true}'
}

# Windows asks for the passkey in a window of its own, which doesn't stay behind.
function Test-Passkey([string] $What) {
    $asks = { "$(Get-TextOf CredentialUIBroker)" -match "Passkey for filekey\.app" }
    Check $What $(try { Until "Windows' passkey window" $asks } catch { Write-Host "     $_" })
    Quit
    Check "that ends when FileKey quits" $(try { Until "it to go" { -not (& $asks) } 5 } catch { Write-Host "     $_" })
}

# A security key

# It's in software, and it's plugged in by way of USB/IP, with drivers of usbip-win2 that Microsoft has signed. $Key is its program, from
# ../passkeys/examples/usb_key.rs, and $Kind says what kind of key it is.
$usbip = "$env:ProgramFiles\USBip\usbip.exe"
function Connect-Key([string] $Kind) {
    if (-not (Test-Path $usbip)) {
        $which, $hash = if ($env:PROCESSOR_ARCHITECTURE -eq "ARM64") {
            "arm64", "cab7ff97f79275eeb5c5b8bb2eb3111ff6b6c4eead07d9bec9be5bd1e3a35800"
        } else {
            "x64", "38cad6d4432b52d5bb9409d9ad03b72fdffc4ada4cd3a48fbeca1a2752a8518a"
        }
        $setup = "$notes\usbip.exe"
        Invoke-WebRequest "https://github.com/vadimgrn/usbip-win2/releases/download/v.0.9.8.1/USBip-0.9.8.1-$which.exe" -OutFile $setup
        if ((Get-FileHash $setup).Hash -ne $hash) { throw "usbip-win2's drivers aren't those that this was made with" }
        $process = Start-Process $setup "/VERYSILENT", "/SUPPRESSMSGBOXES", "/NORESTART" -PassThru
        if (-not $process.WaitForExit(120000)) { throw "usbip-win2's installer never ended" }
    }
    $script:connected = Start-Process $Key $Kind -PassThru -WindowStyle Hidden -RedirectStandardOutput "$notes\key.txt"
    [void] $connected.Handle
    [void] (Until "the key" { Select-String "$notes\key.txt" -Pattern "the key is there" -Quiet })
    & $usbip attach -r 127.0.0.1 -b 1-1 | Out-Null
    [void] (Until "Windows to see the key" { Get-PnpDevice -PresentOnly | Where-Object { $_.InstanceId -match "^HID\\VID_1209&PID_F1D0" -and $_.Status -eq "OK" } })
}

function Disconnect-Key {
    & $usbip detach -a | Out-Null
    $connected.Kill()
    $connected.WaitForExit()
}

# Gives Windows the key's PIN each time that its passkey window asks for that, until $Done gives something.
function Use-Key([string] $What, [scriptblock] $Done) {
    $is_box = [AndCondition]::new(
        [PropertyCondition]::new([AutomationElement]::ControlTypeProperty, [ControlType]::Edit),
        [PropertyCondition]::new([AutomationElement]::NameProperty, "Security Key PIN"))
    $is_ok = [PropertyCondition]::new([AutomationElement]::AutomationIdProperty, "OkButton")
    $given = @{}
    Until $What {
        foreach ($window in Get-WindowOf CredentialUIBroker) {
            $box = $window.FindFirst("Descendants", $is_box)
            # Not again in the same window, which takes a moment to go on.
            if (-not $box -or $given[($id = $box.GetRuntimeId() -join ".")]) { continue }
            $box.GetCurrentPattern([ValuePattern]::Pattern).SetValue("1234")
            $window.FindFirst("Descendants", $is_ok).GetCurrentPattern([InvokePattern]::Pattern).Invoke()
            $given[$id] = $true
        }
        & $Done
    } 60
}

# A person's first use, with a security key: FileKey creates a passkey on it, and encrypts a file with that. Started anew, it opens the
# file. It goes through Windows' own passkey window each time. The key says which passkey code its passkey has, and FileKey has to come to
# the same.
function Test-FirstUse {
    $file = "$folder\report.txt"
    $done = { "$(Get-TextOf FileKey)" -match "Encrypted with your new passkey" }
    Connect-Key "pin"
    Remove-Item $settings -Recurse
    Start-Process $program "--encrypt", "`"$file`""
    Press "Create Passkey"
    Check "it creates a passkey on a security key, and encrypts a file with it" $(try { Use-Key "that" $done } catch { Write-Host "     $_" })
    $code = if ("$(Get-Content "$notes\key.txt")" -match "passkey code (\w+ \w+)") { $Matches[1] }
    Press "Done"
    Start-Process $program
    Press "Logs"
    $logged = { $code -and "$(Get-TextOf FileKey)" -match "Passkey code $code, via a security key" }
    Check "with the key that this passkey gives" $(try { Until "passkey code `"$code`" in FileKey's log" $logged 10 } catch { Write-Host "     $_" })
    Quit
    $kept = Get-Content -Raw $file
    Remove-Item $file
    Start-Process $program "`"$file.filekey`""
    Check "started anew, it decrypts that file" $(try { Use-Key "that" { Test-Path $file } } catch { Write-Host "     $_" })
    Check "just as it was" $(try { Until "all of it" { (Get-Content -Raw $file) -ceq $kept } 10 } catch { Write-Host "     $_" })
    Quit
    Set-Content $file $kept -NoNewline
    Remove-Item "$file.filekey" -ErrorAction Ignore
    Disconnect-Key
    Get-Content "$notes\key.txt" | ForEach-Object { Write-Host "     the key: $_" }
}

# a and b aren't FileKey's files at all, and it says so at once.
function Test-Decrypt([string] $What) {
    Check $What (Until "what FileKey says" {
        $text = "$(Get-TextOf FileKey)"
        $text -match "a\.txt\.filekey" -and $text -match "b\.txt\.filekey"
    })
}

# Something else in FileKey's place

# What FileKey is started with shows nowhere. So something else takes its place meanwhile, which writes that down: an option, if there's
# one, and files. Explorer's menus hand all of it over as the program's input. A command line has no room for a large selection.
$folder = (New-Item -ItemType Directory "$env:USERPROFILE\Documents\Things of mine").FullName
foreach ($name in "Photos", "Old.filekey") { [void] (New-Item -ItemType Directory "$folder\$name") }
foreach ($name in "report.txt", "Übung 100% & more.txt", "a.txt.filekey", "b.txt.filekey") { Set-Content "$folder\$name" "Hello" }
$notes = (New-Item -ItemType Directory "$env:TEMP\FileKey notes").FullName
Set-Content "$notes\stand-in.cs" @"
using System;
using System.IO;
using System.Text;
class StandIn {
    static void Main(string[] given) {
        var told = given.Length == 0 ? "nothing" : string.Join("\0", given);
        if (told == "--stdin") {
            var input = new MemoryStream();
            Console.OpenStandardInput().CopyTo(input);
            told = "--" + Encoding.Unicode.GetString(input.ToArray());
        }
        var note = @"$notes\" + Guid.NewGuid();
        File.WriteAllText(note, told);
        File.Move(note, note + ".told");
    }
}
"@
# Only Windows' own PowerShell makes programs.
$make = "Add-Type -OutputType WindowsApplication -OutputAssembly '$notes\stand-in.exe' -Path '$notes\stand-in.cs'"
powershell.exe -NoProfile -Command $make

function Get-Told {
    foreach ($note in Get-ChildItem "$notes\*.told") {
        Get-Content $note -Raw
        Remove-Item $note
    }
}

# Checks that $What started FileKey once, with this option (or none) and for exactly these files.
function Test-Told([string] $What, [string] $Option, [string[]] $Names) {
    $told = try { Until "FileKey to be started" { Get-Told } 15 } catch { "never. $_" }
    Start-Sleep 1
    $told = "$(@($told) + @(Get-Told))".TrimEnd("`0")
    $wanted = @($Option) + @($Names | Where-Object { $_ } | ForEach-Object { "$folder\$_" }) -ne ""
    $is_so = -not (Compare-Object ($told -split "`0") $wanted)
    Check $What $is_so
    if (-not $is_so) { Write-Host "     FileKey was told $($told.Replace("`0", " | "))" }
}

# Explorer's menus

function Open-Folder {
    $shell.Open($folder)
    $is_it = { $_.Document.Folder.Self.Path -eq $folder }
    $script:explorer = Until "Explorer's window" { $shell.Windows() | Where-Object $is_it | Select-Object -First 1 }
    Start-Sleep 2
}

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

$cases = @(
    @{ names = , "report.txt"; item = "Encrypt with FileKey"; option = "--encrypt" }
    @{ names = , "Photos"; item = "Encrypt with FileKey"; option = "--encrypt" }
    @{ names = , "Old.filekey"; item = "Encrypt with FileKey"; option = "--encrypt" }
    @{ names = "report.txt", "Übung 100% & more.txt", "Photos"; item = "Encrypt with FileKey"; option = "--encrypt" }
    @{ names = "a.txt.filekey", "b.txt.filekey"; item = "Decrypt with FileKey"; option = "--decrypt" }
    @{ names = "report.txt", "a.txt.filekey"; item = "Encrypt with FileKey"; option = "--encrypt" })

function Test-OlderMenu($Case) {
    $what = "the older menu for $($Case.names -join ", ")"
    Open-Menu $Case.names -Older
    $items = @([OlderMenu]::Items()) -match "FileKey"
    Check "$what has $($Case.item)" ("$items" -eq $Case.item)
    if ($items) { [OlderMenu]::Press($items[0]); Test-Told "and that starts FileKey with them" $Case.option $Case.names } else { Close-Menu }
}

function Test-NoMenu {
    Open-Menu "report.txt" -Older
    Check "nothing of it is in Explorer's menu" (-not (@([OlderMenu]::Items()) -match "FileKey"))
    Close-Menu
}

# GitHub's computers with ARM offer to install Linux at some point, in front of everything. Windows starts what does nothing instead.
$wsl = "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Image File Execution Options\wsl.exe"
New-Item $wsl -Force -ErrorAction Ignore | New-ItemProperty -Name Debugger -Value "$env:SystemRoot\System32\systray.exe" | Out-Null
Get-Process wsl -ErrorAction Ignore | Stop-Process -Force -ErrorAction Continue

# The end of a test: what it says, and everything put away.
function End-Test {
    $explorer.Quit()
    Remove-Item $wsl -ErrorAction Ignore
    if ($failed) { Write-Host "$failed failed" } else { Write-Host "all passed" }
    exit $failed
}
