# Runs the core's tests on other kinds of disks than this computer's own: FAT32, exFAT, ReFS and a network share. It makes
# each of them on this machine, so it's for a throwaway one (it runs on GitHub's), as an administrator.
$ErrorActionPreference = "Stop"
Set-Location (Join-Path $PSScriptRoot "..")

$vhd = Join-Path ([IO.Path]::GetTempPath()) "filekey-disks.vhdx"
@"
create vdisk file="$vhd" maximum=16000 type=expandable
attach vdisk
convert gpt
create partition primary size=1500
format fs=fat32 quick
assign letter=F
create partition primary size=1500
format fs=exfat quick
assign letter=X
create partition primary size=8000
format fs=refs quick
assign letter=R
"@ | diskpart

$shared = Join-Path ([IO.Path]::GetTempPath()) "filekey-shared"
New-Item -ItemType Directory $shared | Out-Null
New-SmbShare -Name filekey-tests -Path $shared -FullAccess "$env:USERDOMAIN\$env:USERNAME" | Out-Null

$failed = @()
foreach ($disk in "F:\", "X:\", "R:\", "\\localhost\filekey-tests\") {
    Write-Host "::group::$disk"
    if (Test-Path $disk) {
        $env:FILEKEY_TEST_DIR = $disk
        cargo test -p filekey-core --lib --locked
        if ($LASTEXITCODE) { $failed += $disk }
        Write-Host "left behind: $(Get-ChildItem -Force $disk | ForEach-Object Name)"
    } else {
        Write-Host "this machine can't make it"
    }
    Write-Host "::endgroup::"
}
if ($failed) { Write-Host "::error::failed on $failed"; exit 1 }
