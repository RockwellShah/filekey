# The package's test, with the last pictures of the screen in the log.
Add-Type -AssemblyName System.Drawing
try {
    ./tests/photos.ps1 photos { ./tests/package.ps1 built/FileKey.msixbundle }
    $result = $LASTEXITCODE
} catch {
    $_ | Format-List * -Force | Out-String | Write-Host
    $_.ScriptStackTrace | Write-Host
    $result = 1
} finally {
    $all = @(Get-ChildItem photos/*.png | Sort-Object Name)
    Write-Host "$($all.Count) pictures"
    foreach ($photo in $all | Select-Object -Last 8) {
        try {
            $picture = [Drawing.Image]::FromFile($photo.FullName)
            $small = [Drawing.Bitmap]::new($picture, 1024, [int] (1024 * $picture.Height / $picture.Width))
            $kept = [IO.MemoryStream]::new()
            $small.Save($kept, [Drawing.Imaging.ImageFormat]::Jpeg)
            $text = [Convert]::ToBase64String($kept.ToArray())
            for ($at = 0; $at -lt $text.Length; $at += 60000) { Write-Host "PHOTO $($photo.BaseName) $($text.Substring($at, [Math]::Min(60000, $text.Length - $at)))" }
        } catch { Write-Host "no picture of $photo`: $_" }
    }
}
exit $result
