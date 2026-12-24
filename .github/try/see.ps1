# What the trials share: pictures in the log, and what's in the windows.
using namespace System.Windows.Automation
Add-Type -AssemblyName System.Windows.Forms, System.Drawing, UIAutomationClient, UIAutomationTypes
Add-Type -Path "$PSScriptRoot/../../desktop/tests/windows.cs"
function Say([string] $What) { Write-Host "=== $(Get-Date -Format HH:mm:ss) $What" }
$script:photos = 0
function Photo([string] $Name) {
    $area = [System.Windows.Forms.SystemInformation]::VirtualScreen
    $picture = [Drawing.Bitmap]::new($area.Width, $area.Height)
    try { [Drawing.Graphics]::FromImage($picture).CopyFromScreen($area.Location, [Drawing.Point]::Empty, $area.Size) } catch { Say "no picture: $_"; return }
    $kept = [IO.MemoryStream]::new()
    $picture.Save($kept, [Drawing.Imaging.ImageFormat]::Jpeg)
    $text = [Convert]::ToBase64String($kept.ToArray())
    $name = "{0:d2}-{1}" -f ($script:photos++), $Name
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
function Type([string] $Keys) { [System.Windows.Forms.SendKeys]::SendWait($Keys); Start-Sleep -Milliseconds 400 }
function Clear-Desktop {
    Get-Process WWAHost, CloudExperienceHost, UserOOBEBroker, SystemSettings -ErrorAction Ignore | Stop-Process -Force -ErrorAction Continue
    $wsl = "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Image File Execution Options\wsl.exe"
    New-Item $wsl -Force -ErrorAction Ignore | New-ItemProperty -Name Debugger -Value "$env:SystemRoot\System32\systray.exe" | Out-Null
    Get-Process wsl -ErrorAction Ignore | Stop-Process -Force -ErrorAction Continue
    (New-Object -ComObject Shell.Application).MinimizeAll()
    Type "{ESC}"
}
