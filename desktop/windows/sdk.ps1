# The newest Windows SDK that's on this computer, for the scripts that read this in: Use makeappx pack /d FOLDER /p FileKey.msix
$this_processor = if ($env:PROCESSOR_ARCHITECTURE -eq "ARM64") { "arm64" } else { "x64" }
$sdk = Get-Item "${env:ProgramFiles(x86)}\Windows Kits\10\bin\10.*\$this_processor\makeappx.exe" |
    Sort-Object { [version] $_.Directory.Parent.Name } | Select-Object -Last 1
if (-not $sdk) { throw "the Windows SDK isn't here" }

function Use([string] $Tool) {
    $said = & "$($sdk.DirectoryName)\$Tool.exe" @args 2>&1 | Out-String
    if ($LASTEXITCODE) { throw "$Tool failed. $said" }
}
