# Files between FileKey and filekey.app with the security key in software, on a computer that has Windows Hello too: there Windows offers
# to save on this computer, and the person has to choose the key.
using namespace System.Windows.Automation
$ErrorActionPreference = "Continue"
[Console]::OutputEncoding = [Text.Encoding]::UTF8
$try = "$PSScriptRoot/../try"
. "$try/see.ps1"
Add-Type -Path "$PSScriptRoot/passkeys.cs"
$pin = "1234"
Clear-Desktop
Get-Dialog | ForEach-Object { Press (Find "CredentialUIBroker" "^(Cancel|Close)$" "Button") }
$program = "C:\FileKey\filekey.exe"
Copy-Item "$PSScriptRoot/site.mjs" "$try/site.mjs" -Force
. "$try/round.ps1"
function Answer([string] $What, [string] $Pin, [scriptblock] $Until, [int] $Seconds = 90) {
    $end = (Get-Date).AddSeconds($Seconds)
    $last = ""
    $given = @{}
    while ((Get-Date) -lt $end) {
        if (& $Until) { Say "${What}: done"; return }
        Start-Sleep -Milliseconds 400
        try {
            $window = Get-Dialog
            if (-not $window) { continue }
            $all = @($window.FindAll("Descendants", [Condition]::TrueCondition))
            $text = (@($all | ForEach-Object { $_.Current.Name } | Where-Object { $_ }) | Select-Object -Unique) -join " | "
            if ($text -ne $last) {
                Say "${What}: Windows says: $text"
                Photo ($What -replace "\W+", "-")
                Tree "CredentialUIBroker"
                $last = $text
                Start-Sleep -Milliseconds 700
                continue
            }
            $box = $all | Where-Object { $_.Current.Name -eq "Security Key PIN" -and $_.Current.ControlType -eq [ControlType]::Edit } | Select-Object -First 1
            $ok = $all | Where-Object { $_.Current.AutomationId -eq "OkButton" -and $_.Current.IsEnabled } | Select-Object -First 1
            if ($box) {
                $id = $box.GetRuntimeId() -join "."
                if ($given[$id]) { continue }
                $given[$id] = $true
                Say "${What}: types the key's PIN"
                $box.GetCurrentPattern([ValuePattern]::Pattern).SetValue($Pin)
                Press $ok
                continue
            }
            $other = $all | Where-Object { $_.Current.Name -match "^(Change|Choose a different passkey|Use a different passkey)$" -and $_.Current.IsEnabled } | Select-Object -First 1
            $theirs = $all | Where-Object { $_.Current.Name -match "Security key$" -and $_.Current.ControlType -eq [ControlType]::ListItem } | Select-Object -First 1
            if ($theirs) { Say "${What}: clicks on the key"; $at = $theirs.Current.BoundingRectangle; [Screen]::Click($at.X + $at.Width / 2, $at.Y + $at.Height / 2) }
            elseif ($other -and $text -notmatch "security key") { Press $other }
            elseif ($ok) { Press $ok }
            Start-Sleep 1
        } catch { Say "${What}: $_" }
    }
    Say "${What}: never came"
    Photo ($What -replace "\W+", "-")
    Tree "Credential|FileKey|msedge"
}
# As for somebody who's new: no passkey for filekey.app on this computer, and FileKey was never used.
function New-Person {
    & $program --quit | Out-Null
    Write-Host "deletes $([Passkeys]::DeleteAll("filekey.app"))"
    if (Test-Path $settings) { Remove-Item $settings -Recurse -Force }
    Remove-Item "$env:USERPROFILE\Documents\Things*" -Recurse -Force
}
$said = "$env:TEMP\key-of-files.txt"
$key = Start-Process "C:\FileKey\usb_key.exe" "pin" -PassThru -NoNewWindow -RedirectStandardOutput $said -RedirectStandardError "$said.err"
[void] $key.Handle
Start-Sleep 1
$usbip = "$env:ProgramFiles\USBip\usbip.exe"
& $usbip attach -r 127.0.0.1 -b 1-1 2>&1 | Out-String | Write-Host
[void] (Until "Windows to see the key" { Get-PnpDevice -PresentOnly | Where-Object { $_.FriendlyName -eq "HID-compliant fido" } })
Start-Sleep 1
New-Person
Round-FromFileKey
Write-Host "THE KEY SO FAR`n$(Get-Content $said, "$said.err" -Raw)"
New-Person
Round-FromSite
& $usbip detach -a 2>&1 | Out-String | Write-Host
if (-not $key.HasExited) { $key.Kill() }
Write-Host "THE KEY`n$(Get-Content $said, "$said.err" -Raw)"
exit 0
