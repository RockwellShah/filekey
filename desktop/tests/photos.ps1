# Runs a program, and takes a picture of the screen each time it changes, for looking at what a person would see:
#   ./tests/photos.ps1 FOLDER PROGRAM ARGUMENT...
param([Parameter(Mandatory)] [string] $Folder, [Parameter(Mandatory)] [string] $Program, [Parameter(ValueFromRemainingArguments)] [string[]] $Rest)
$ErrorActionPreference = "Stop"
$Folder = (New-Item -ItemType Directory -Force $Folder).FullName
$camera = Start-ThreadJob -ArgumentList $Folder {
    param($Folder)
    Add-Type -AssemblyName System.Windows.Forms, System.Drawing
    $last = ""
    for ($n = 0; ; Start-Sleep -Milliseconds 500) {
        $area = [System.Windows.Forms.SystemInformation]::VirtualScreen
        $picture = [System.Drawing.Bitmap]::new($area.Width, $area.Height)
        [System.Drawing.Graphics]::FromImage($picture).CopyFromScreen($area.Location, [System.Drawing.Point]::Empty, $area.Size)
        $png = [System.IO.MemoryStream]::new()
        $picture.Save($png, [System.Drawing.Imaging.ImageFormat]::Png)
        $hash = [Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData($png.ToArray()))
        if ($hash -ne $last) {
            [System.IO.File]::WriteAllBytes((Join-Path $Folder ("{0:d3}.png" -f $n++)), $png.ToArray())
            $last = $hash
        }
    }
}
& $Program @Rest
$result = $LASTEXITCODE
Receive-Job $camera -ErrorAction Continue
Stop-Job $camera
exit $result
