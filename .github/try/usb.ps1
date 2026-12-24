# Can a USB device in software be plugged into this computer? usbip-win2 has drivers that Microsoft signed.
using namespace System.Windows.Automation
$ErrorActionPreference = "Continue"
. "$PSScriptRoot/see.ps1"
$release = gh api repos/vadimgrn/usbip-win2/releases/latest | ConvertFrom-Json
Write-Host "$($release.tag_name) $($release.published_at)"
$release.assets | ForEach-Object { Write-Host "  $($_.name) $($_.size) $($_.digest) $($_.browser_download_url)" }
$asset = $release.assets | Where-Object { $_.name -match "arm64.*\.exe$" } | Select-Object -First 1
if (-not $asset) { $asset = $release.assets | Where-Object { $_.name -match "\.exe$" } | Select-Object -First 1 }
$setup = "$env:TEMP\usbip-setup.exe"
Invoke-WebRequest $asset.browser_download_url -OutFile $setup
Write-Host "$((Get-FileHash $setup).Hash) $((Get-AuthenticodeSignature $setup).Status) $((Get-AuthenticodeSignature $setup).SignerCertificate.Subject)"
Clear-Desktop
$log = "$env:TEMP\usbip-setup.log"
$going = Start-Process $setup "/VERYSILENT", "/SUPPRESSMSGBOXES", "/NORESTART", "/LOG=`"$log`"" -PassThru
[void] $going.Handle
$last = ""
$end = (Get-Date).AddSeconds(150)
while (-not $going.HasExited -and (Get-Date) -lt $end) {
    Start-Sleep 2
    $now = (Get-Windows | ForEach-Object { "$(Get-Program $_): $($_.Current.Name)" }) -join " | "
    if ($now -ne $last) { Say $now; Photo "setup"; Tree "Security|rundll32|DrvInst|USB|Setup"; $last = $now }
    $install = Find "Windows Security|rundll32" "^Install$" "Button"
    if ($install) { Press $install }
}
Say "ended: $($going.HasExited) $($going.ExitCode)"
Get-Content $log -ErrorAction Ignore | Select-Object -Last 120 | Out-String -Width 300 | Write-Host
pnputil /enum-drivers | Out-String | Select-String "(?ms)Published Name[^\r\n]*\r?\n[^\r\n]*usbip.*?\r?\n\r?\n" -AllMatches | ForEach-Object { $_.Matches.Value } | Write-Host
Get-PnpDevice -ErrorAction Ignore | Where-Object { "$($_.FriendlyName) $($_.InstanceId)" -match "usbip|usb" } | Format-Table Status, Class, FriendlyName, InstanceId -AutoSize | Out-String -Width 250 | Write-Host
$folder = Get-ChildItem "$env:ProgramFiles", "${env:ProgramFiles(x86)}" -Directory | Where-Object { $_.Name -match "usbip" } | Select-Object -First 1
if ($folder) {
    Get-ChildItem $folder.FullName -Recurse | Select-Object -ExpandProperty FullName | Out-String | Write-Host
    $usbip = "$($folder.FullName)\usbip.exe"
    & $usbip --version 2>&1 | Out-String | Write-Host
    & $usbip port 2>&1 | Out-String | Write-Host
    & $usbip attach --help 2>&1 | Out-String | Write-Host
}
Photo "after"
exit 0
