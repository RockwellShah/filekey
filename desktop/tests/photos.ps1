# Runs something, and takes a picture of the screen each time it changes, for looking at what a person would see:
#   ./tests/photos.ps1 FOLDER { cargo test }
param([Parameter(Mandatory)] [string] $Folder, [Parameter(Mandatory)] [scriptblock] $Run)
$ErrorActionPreference = "Stop"
$Folder = (New-Item -ItemType Directory -Force $Folder).FullName
# What a new computer asks first, and the runner's own window, would cover it all.
Get-Process WWAHost, CloudExperienceHost, UserOOBEBroker, SystemSettings -ErrorAction Ignore | Stop-Process -Force -ErrorAction Continue
(New-Object -ComObject Shell.Application).MinimizeAll()
Add-Type -AssemblyName System.Windows.Forms
[System.Windows.Forms.SendKeys]::SendWait("{ESC}") # Windows 11 opens the Start menu by itself the first time.
# It ends by itself once it's told to. PowerShell can crash when it stops a job that's in the middle of something.
$told = [hashtable]::Synchronized(@{ end = $false })
$camera = Start-ThreadJob -ArgumentList $Folder, $told {
    param($Folder, $Told)
    Add-Type -AssemblyName System.Windows.Forms, System.Drawing
    # The picture made small, for telling a window from a blinking cursor.
    function Glance($picture) {
        $small = [System.Drawing.Bitmap]::new($picture, 64, 48)
        foreach ($y in 0..47) { foreach ($x in 0..63) { $small.GetPixel($x, $y).GetBrightness() } }
    }
    $last = $null
    for ($n = 0; -not $Told.end; Start-Sleep -Milliseconds 400) {
        $area = [System.Windows.Forms.SystemInformation]::VirtualScreen
        $picture = [System.Drawing.Bitmap]::new($area.Width, $area.Height)
        [System.Drawing.Graphics]::FromImage($picture).CopyFromScreen($area.Location, [System.Drawing.Point]::Empty, $area.Size)
        $now = Glance $picture
        $changed = if ($last) { (0..($now.Count - 1) | Where-Object { [Math]::Abs($now[$_] - $last[$_]) -gt 0.04 }).Count } else { $now.Count }
        if ($changed -gt 6) {
            $picture.Save((Join-Path $Folder ("{0:d3}.png" -f $n++)))
            $last = $now
        }
    }
}
& $Run
$result = $LASTEXITCODE
$told.end = $true
Receive-Job $camera -Wait -ErrorAction Continue
exit $result
