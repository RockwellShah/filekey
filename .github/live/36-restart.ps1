# Restarts Windows: after too many wrong PINs, Windows Hello takes none until then. The script runs again once somebody is signed in.
[Console]::OutputEncoding = [Text.Encoding]::UTF8
if (-not (Test-Path "C:\FileKey\restarted-36")) {
    New-Item "C:\FileKey\restarted-36" | Out-Null
    Write-Host "=== $(Get-Date -Format HH:mm:ss) restarts"
    Restart-Computer -Force
    Start-Sleep 300
}
Write-Host "=== $(Get-Date -Format HH:mm:ss) Windows has started again"
Get-Tpm | Out-String | Write-Host
exit 0
