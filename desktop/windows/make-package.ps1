# Makes FileKey's package for the Microsoft Store:
#   windows/make-package.ps1 FileKey.msixbundle LICENSES X64 ARM64
# X64 and ARM64 are folders with filekey.exe and filekey_explorer.dll, as `cargo build --release` made them for that kind of processor, and
# LICENSES is what licenses/make.sh wrote. It takes an x64 computer with the Windows SDK. The Store signs what's published there, so this
# isn't signed. Until it is, Windows installs it only the way that tests/package.ps1 does.
param([Parameter(Mandatory)] [string] $Out, [Parameter(Mandatory)] [string] $Licenses, [Parameter(Mandatory)] [string] $X64,
    [Parameter(Mandatory)] [string] $Arm64)
$ErrorActionPreference = "Stop"
. "$PSScriptRoot/sdk.ps1"

# "FileKey for Windows 1.0 (build 20270105.0900)" is version 2027.105.900.0 of the package, so each is newer than the one before. The Store
# keeps the last of the four for itself.
$says = & "$X64/filekey.exe" --version | Out-String
if ($says -notmatch "build (\d{4})(\d{4})\.(\d{4})") { throw "filekey.exe says $says" }
$version = "$([int] $Matches[1]).$([int] $Matches[2]).$([int] $Matches[3]).0"

$work = Join-Path ([IO.Path]::GetTempPath()) "FileKey package"
if (Test-Path $work) { Remove-Item -Recurse $work }
$packages = New-Item -ItemType Directory "$work\packages"
foreach ($processor in "x64", "arm64") {
    $folder = New-Item -ItemType Directory "$work\$processor"
    $assets = New-Item -ItemType Directory "$folder\Assets"
    $manifest = Get-Content -Raw "$PSScriptRoot/AppxManifest.xml"
    $manifest.Replace('"VERSION"', "`"$version`"").Replace('"PROCESSOR"', "`"$processor`"") | Set-Content "$folder\AppxManifest.xml"

    # Windows takes the picture that fits best, by what the names say of them. The taskbar and the like want the ones that go without a tile
    # behind them ("unplated"), for dark and for light.
    $icons = "$PSScriptRoot/../icons"
    foreach ($size in 16, 24, 32, 48, 64, 256) {
        foreach ($form in "", "_altform-unplated", "_altform-lightunplated") {
            Copy-Item "$icons/app/$size.png" "$assets\Square44x44Logo.targetsize-$size$form.png"
        }
        Copy-Item "$icons/document/$size.png" "$assets\Document.targetsize-$size.png"
    }
    Copy-Item "$icons/app/88.png" "$assets\Square44x44Logo.scale-200.png"
    Copy-Item "$icons/app/300.png" "$assets\Square150x150Logo.scale-200.png"
    Copy-Item "$icons/app/100.png" "$assets\StoreLogo.scale-200.png"
    # The list of them, for Windows. Left as it comes, the settings would split it up by size.
    $settings = "$work\priconfig.xml"
    Use makepri createconfig /cf $settings /dq en-US /o
    $config = [xml] (Get-Content $settings)
    [void] $config.resources.RemoveChild($config.resources.packaging)
    $config.Save($settings)
    Use makepri new /pr $folder /cf $settings /mn "$folder\AppxManifest.xml" /of "$folder\resources.pri"

    $from = if ($processor -eq "x64") { $X64 } else { $Arm64 }
    Copy-Item "$from/filekey.exe" "$folder\FileKey.exe"
    Copy-Item "$from/filekey_explorer.dll" $folder
    Copy-Item "$PSScriptRoot/../../LICENSE" "$folder\License.txt"
    Copy-Item $Licenses "$folder\Third-party licenses.txt"
    Use makeappx pack /d $folder /p "$packages\FileKey-$processor.msix"
}
Use makeappx bundle /d $packages /bv $version /p $Out /o
Remove-Item -Recurse $work
Write-Host "$Out, version $version"
