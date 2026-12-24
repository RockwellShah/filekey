# What the trials share: pictures in the log, and what's in the windows.
using namespace System.Windows.Automation
Add-Type -AssemblyName System.Windows.Forms, System.Drawing, UIAutomationClient, UIAutomationTypes
Add-Type -Path "$PSScriptRoot/windows.cs"
function Say([string] $What) { Write-Host "=== $(Get-Date -Format HH:mm:ss) $What" }
$script:photos = [int] "$env:PHOTO_FROM"
function Photo([string] $Name) {
    $area = [System.Windows.Forms.SystemInformation]::VirtualScreen
    $picture = [Drawing.Bitmap]::new($area.Width, $area.Height)
    try { [Drawing.Graphics]::FromImage($picture).CopyFromScreen($area.Location, [Drawing.Point]::Empty, $area.Size) } catch { Say "no picture: $_"; return }
    $kept = [IO.MemoryStream]::new()
    $picture.Save($kept, [Drawing.Imaging.ImageFormat]::Jpeg)
    $text = [Convert]::ToBase64String($kept.ToArray())
    $name = "{0:d3}-{1}" -f ($script:photos++), $Name
    for ($at = 0; $at -lt $text.Length; $at += 60000) { Write-Host "PHOTO $name $($text.Substring($at, [Math]::Min(60000, $text.Length - $at)))" }
    Say "photo $name, $($area.Width)x$($area.Height), $($kept.Length) bytes"
}
function Get-Windows { [AutomationElement]::RootElement.FindAll("Children", [Condition]::TrueCondition) }
function Get-Program($Element) { (Get-Process -Id $Element.Current.ProcessId -ErrorAction Ignore).Name }
function Tree([string] $Programs) {
    foreach ($window in Get-Windows) {
        try {
            $of = Get-Program $window
            Write-Host "WINDOW [$of] `"$($window.Current.Name)`" $($window.Current.ClassName) $($window.Current.BoundingRectangle)"
            if ("$of $($window.Current.Name)" -notmatch $Programs) { continue }
            foreach ($one in $window.FindAll("Descendants", [Condition]::TrueCondition)) {
                $c = $one.Current
                $can = ($one.GetSupportedPatterns() | ForEach-Object { $_.ProgrammaticName -replace "PatternIdentifiers.Pattern" }) -join ","
                Write-Host "    $($c.ControlType.ProgrammaticName -replace "ControlType\.") `"$($c.Name)`" id=$($c.AutomationId) class=$($c.ClassName) on=$($c.IsEnabled) at=$($c.BoundingRectangle) can=$can"
            }
        } catch { Write-Host "    ($_)" }
    }
}
function Until([string] $What, [scriptblock] $Look, [int] $Seconds = 20) {
    $end = (Get-Date).AddSeconds($Seconds)
    do {
        try { $found = & $Look } catch { $found = $null; $why = $_ }
        if ($found) { return $found }
        Start-Sleep -Milliseconds 200
    } while ((Get-Date) -lt $end)
    Say "waited for $What, which never came. $why"
}
# The first thing whose name (or id) fits, in the windows of a program (or whose title fits).
function Find([string] $Of, [string] $Name, [string] $Kind = "") {
    foreach ($window in Get-Windows) {
        if ("$(Get-Program $window) $($window.Current.Name)" -notmatch $Of) { continue }
        foreach ($one in $window.FindAll("Descendants", [Condition]::TrueCondition)) {
            $c = $one.Current
            if (($c.Name -match $Name -or ($c.AutomationId -and $c.AutomationId -match $Name)) -and (-not $Kind -or $c.ControlType.ProgrammaticName -match $Kind)) { return $one }
        }
    }
}
function Press($Element) {
    if (-not $Element) { Say "nothing to press"; return }
    $how = $null
    Say "presses `"$($Element.Current.Name)`" ($($Element.Current.ControlType.ProgrammaticName))"
    if ($Element.TryGetCurrentPattern([InvokePattern]::Pattern, [ref] $how)) { $how.Invoke() }
    elseif ($Element.TryGetCurrentPattern([ExpandCollapsePattern]::Pattern, [ref] $how)) { $how.Expand() }
    elseif ($Element.TryGetCurrentPattern([SelectionItemPattern]::Pattern, [ref] $how)) { $how.Select() }
    else { $at = $Element.Current.BoundingRectangle; [Screen]::Click($at.X + $at.Width / 2, $at.Y + $at.Height / 2) }
}
function Send([string] $Keys) { [System.Windows.Forms.SendKeys]::SendWait($Keys); Start-Sleep -Milliseconds 400 }
function Clear-Desktop {
    Get-Process WWAHost, CloudExperienceHost, UserOOBEBroker, SystemSettings -ErrorAction Ignore | Stop-Process -Force -ErrorAction Continue
    $wsl = "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Image File Execution Options\wsl.exe"
    New-Item $wsl -Force -ErrorAction Ignore | New-ItemProperty -Name Debugger -Value "$env:SystemRoot\System32\systray.exe" | Out-Null
    Get-Process wsl -ErrorAction Ignore | Stop-Process -Force -ErrorAction Continue
    (New-Object -ComObject Shell.Application).MinimizeAll()
    Send "{ESC}"
}

# Everything in Windows' own dialog, or nothing if there's none.
function Get-Dialog { Get-Windows | Where-Object { (Get-Program $_) -eq "CredentialUIBroker" } | Select-Object -First 1 }
# Answers Windows' passkey dialogs with this computer's own passkey and its PIN, until $Until is so.
function Answer([string] $What, [string] $Pin, [scriptblock] $Until, [int] $Seconds = 90) {
    $end = (Get-Date).AddSeconds($Seconds)
    $last = ""
    $typed = 0
    $quiet = (Get-Date).AddSeconds(30)
    while ((Get-Date) -lt $end) {
        if (& $Until) { Say "${What}: done"; return }
        Start-Sleep -Milliseconds 500
        try {
            $window = Get-Dialog
            # What's on the screen, if Windows has said nothing for a while.
            if (-not $window) {
                if ($quiet -and (Get-Date) -gt $quiet) { $quiet = $null; Photo (($What -replace "\W+", "-") + "-quiet") }
                continue
            }
            $quiet = (Get-Date).AddSeconds(30)
            $all = @($window.FindAll("Descendants", [Condition]::TrueCondition))
            $text = (@($all | ForEach-Object { $_.Current.Name } | Where-Object { $_ }) | Select-Object -Unique) -join " | "
            if ($text -ne $last) {
                Say "${What}: Windows says: $text"
                Photo ($What -replace "\W+", "-")
                Tree "CredentialUIBroker"
                $last = $text
                $typed = 0
                Start-Sleep -Milliseconds 700
            }
            [void] [Screen]::SetForegroundWindow([IntPtr] $window.Current.NativeWindowHandle)
            if ($text -match "went wrong|a problem|can't|couldn't|not (set up|recognized|registered)|No passkey") {
                $no = $all | Where-Object { $_.Current.ControlType -eq [ControlType]::Button -and $_.Current.Name -match "^(Cancel|OK|Close)$" } | Select-Object -Last 1
                Press $no
                Start-Sleep 1
                continue
            }
            $box = $all | Where-Object { $_.Current.ControlType -eq [ControlType]::Edit -and $_.Current.IsEnabled } | Select-Object -First 1
            if ($box) {
                if ($typed -ge 4) { Say "${What}: the PIN doesn't get there"; return }
                $box.SetFocus()
                Say "${What}: types the PIN"
                if ($typed) { Send "^a" }
                Send $Pin
                $typed++
                # A security key's PIN can have any length, so there Windows waits for its button. Its own PIN is taken at the last digit.
                $ok = $window.FindFirst("Descendants", [PropertyCondition]::new([AutomationElement]::AutomationIdProperty, "OkButton"))
                if ($ok) { Press $ok }
                Start-Sleep 3
                # The same window again may be the next one: the second try at saving, or the sign-in after it.
                if ((Get-Dialog) -and $typed -ge 2) { $last = "" }
                continue
            }
            $here = $all | Where-Object { $_.Current.Name -match "Windows Hello|This Windows device|This device|This PC" -and $_.Current.ControlType -in [ControlType]::ListItem, [ControlType]::RadioButton, [ControlType]::Button } | Select-Object -First 1
            if ($here) { Press $here; Start-Sleep 1 }
            $on = $all | Where-Object { $_.Current.ControlType -eq [ControlType]::Button -and $_.Current.Name -match "^(Next|Continue|OK|Save|Create|Use|Done|Close)$" -and $_.Current.Name -ne "Close" } | Select-Object -First 1
            if ($on) { Press $on; Start-Sleep 1 }
        } catch { Say "${What}: $_" }
    }
    Say "${What}: never came"
    Photo ($What -replace "\W+", "-")
    Tree "Credential|FileKey|msedge"
}
