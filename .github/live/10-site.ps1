# The website with Windows Hello, on a computer with a TPM, in Edge and Firefox: as it is live, and as it is going to be.
# "keep" leaves the passkey there for the next one, which only unlocks.
using namespace System.Windows.Automation
$ErrorActionPreference = "Continue"
[Console]::OutputEncoding = [Text.Encoding]::UTF8
$try = "$PSScriptRoot/../try"
. "$try/see.ps1"
Add-Type -Path "$try/webauthn.cs"
Add-Type -Path "$PSScriptRoot/passkeys.cs"
. "$try/pin.ps1"
$from = "http://10.0.2.2:8000"
$site = "C:\site"
New-Item -ItemType Directory $site, "C:\gecko" -Force | Out-Null
foreach ($file in "site.tar", "gecko.zip", "firefox.exe") { [void] (Until $file { Invoke-WebRequest "$from/$file" -OutFile "C:\$file"; $true } 120) }
tar.exe -xf C:\site.tar -C $site
tar.exe -xf C:\gecko.zip -C C:\gecko
$setup = Start-Process C:\firefox.exe "/S" -PassThru
[void] $setup.WaitForExit(180000)
Write-Host "Firefox $((Get-Item "$env:ProgramFiles\Mozilla Firefox\firefox.exe" -ErrorAction Ignore).VersionInfo.ProductVersion), $(& C:\gecko\geckodriver.exe --version | Select-Object -First 1)"
Push-Location "$try/../../reference/e2e"
npm ci --no-audit --no-fund 2>&1 | Select-Object -Last 3 | Out-String | Write-Host
Pop-Location
Clear-Desktop
$n = 0
foreach ($case in "live msedge create keep", "new msedge unlock", "new msedge create", "new firefox create keep", "new msedge unlock",
    "new msedge create keep", "new firefox unlock", "new firefox create", "new msedge create") {
    $where, $browser, $what, $keep = $case -split " "
    if ($where -eq "new" -and -not $server) {
        certutil -f -addstore Root "$site\trial\root.crt" | Out-String | Write-Host
        Add-Content "$env:SystemRoot\System32\drivers\etc\hosts" "`r`n127.0.0.1 filekey.app"
        ipconfig /flushdns | Out-Null
        New-NetFirewallRule -DisplayName "the trial" -Program (Get-Command node).Source -Action Allow -Profile Any | Out-Null
        $server = Start-Process node "`"$try\serve.mjs`"", "`"$site\web`"", "`"$site\trial\site.key`"", "`"$site\trial\site.crt`"" -PassThru -WindowStyle Hidden
        [void] $server.Handle
        Start-Sleep 2
        curl.exe -sS --ssl-no-revoke -I https://filekey.app/web/ 2>&1 | Out-String | Write-Host
    }
    Say "TRIAL $browser, the $where site, with Windows Hello: $what"
    $told = "$env:TEMP\told-$($n++).txt"
    $env:PHOTO_NAME = "90$n-$browser-$where-$what"
    $arguments = @("`"$try\site.mjs`"", $browser, "C:\gecko\geckodriver.exe")
    if ($what -eq "unlock") { $arguments += "unlock" }
    $asking = Start-Process node $arguments -PassThru -NoNewWindow -RedirectStandardOutput $told -RedirectStandardError "$told.err"
    [void] $asking.Handle
    Answer "$browser $where" $pin { $asking.HasExited } 240
    if (-not $asking.HasExited) { $asking.Kill() }
    Get-Content $told, "$told.err" -ErrorAction Ignore | ForEach-Object { Write-Host $_ }
    Get-Process msedge, firefox, geckodriver -ErrorAction Ignore | Stop-Process -Force -ErrorAction Ignore
    if ($keep) { Write-Host "Its passkey stays" } else { Write-Host "Windows Hello had $([Passkeys]::DeleteAll("filekey.app"))" }
    Start-Sleep 2
}
exit 0
