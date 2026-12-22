# Makes the package that brings FileKey into Windows 11's own right-click menu:
#   windows/make-package.ps1 FOLDER PUBLISHER
# FOLDER has filekey.exe, as `cargo build --release` made it for this kind of processor, and gets FileKey.msix. Windows takes that only
# once it's signed by someone that it trusts, and PUBLISHER has to be the very subject of that certificate ("CN=…"). It needs the
# Windows SDK.
param([Parameter(Mandatory)] [string] $Folder, [Parameter(Mandatory)] [string] $Publisher)
$ErrorActionPreference = "Stop"
$processor = if ($env:PROCESSOR_ARCHITECTURE -eq "ARM64") { "arm64" } else { "x64" }
$tools = Get-Item "${env:ProgramFiles(x86)}\Windows Kits\10\bin\10.*\$processor\makeappx.exe"
$tool = $tools | Sort-Object { [version] $_.Directory.Parent.Name } | Select-Object -Last 1

# "FileKey for Windows 1.0 (build 20270105.0900)" is version 2027.105.900.0 of the package, so each is newer than the one before.
$says = & "$Folder\filekey.exe" --version | Out-String
if ($says -notmatch "build (\d{4})(\d{4})\.(\d{4})") { throw "filekey.exe says $says" }
$version = "$([int] $Matches[1]).$([int] $Matches[2]).$([int] $Matches[3]).0"

$work = (New-Item -ItemType Directory "$Folder\package" -Force).FullName
$manifest = Get-Content -Raw "$PSScriptRoot\AppxManifest.xml"
$manifest = $manifest.Replace('"VERSION"', "`"$version`"").Replace('"PROCESSOR"', "`"$processor`"")
$manifest = $manifest.Replace('"PUBLISHER"', "`"$([Security.SecurityElement]::Escape($Publisher))`"")
Set-Content "$work\AppxManifest.xml" $manifest
Copy-Item "$PSScriptRoot\..\icons\app\128.png" "$work\logo.png"
# Without a look at whether FileKey.exe is in it, since it isn't.
& $tool pack /d $work /p "$Folder\FileKey.msix" /nv /o
if ($LASTEXITCODE) { throw "the package couldn't be made" }
Remove-Item -Recurse $work
Write-Host "$Folder\FileKey.msix, version $version for $processor"
