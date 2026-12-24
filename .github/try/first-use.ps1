# A person's first use with a security key, on this Windows, as FileKey's own tests do it, with pictures of it.
$ErrorActionPreference = "Continue"
[Console]::OutputEncoding = [Text.Encoding]::UTF8
$v = Get-ItemProperty "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion"
Write-Host "$($v.ProductName) $($v.DisplayVersion) $($v.CurrentBuild).$($v.UBR), webauthn.dll $((Get-Item C:\Windows\System32\webauthn.dll).VersionInfo.FileVersion)"
Add-Type -Namespace Native -Name Passkeys -MemberDefinition '[DllImport("webauthn.dll")] public static extern int WebAuthNGetApiVersionNumber();'
Write-Host "API $([Native.Passkeys]::WebAuthNGetApiVersionNumber())"
$end = "$env:TEMP\camera-ends"
$saw = "$env:TEMP\camera.txt"
$camera = Start-Process pwsh "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", "`"$PSScriptRoot\camera.ps1`"", "-End", "`"$end`"" -PassThru -NoNewWindow -RedirectStandardOutput $saw -RedirectStandardError "$saw.err"
[void] $camera.Handle
$program = (Resolve-Path "$PSScriptRoot/../../built/filekey.exe").Path
$Key = (Resolve-Path "$PSScriptRoot/../../built/usb_key.exe").Path
$settings = "$env:LOCALAPPDATA\FileKey"
[void] (New-Item -ItemType Directory $settings -Force)
. "$PSScriptRoot/../../desktop/tests/windows.ps1"
$ErrorActionPreference = "Continue"
$since = Get-Date
try { Test-FirstUse } catch { Write-Host "FAIL $_`n$($_.ScriptStackTrace)" }
New-Item $end | Out-Null
[void] $camera.WaitForExit(20000)
Get-Content $saw, "$saw.err" | Write-Host
Get-WinEvent -FilterHashtable @{ LogName = "Microsoft-Windows-WebAuthN/Operational"; StartTime = $since } -Oldest -ErrorAction Ignore |
    ForEach-Object { Write-Host "  EVENT $($_.TimeCreated.ToString("HH:mm:ss.fff")) $($_.Id) $($_.LevelDisplayName): $(($_.Message -replace "\s+", " ") -replace "^(.{400}).*", '$1')" }
exit 0
