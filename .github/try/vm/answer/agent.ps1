# In the virtual machine, from the moment that somebody is signed in: runs what the computer around it asks for, and says what came of it.
$ErrorActionPreference = "Continue"
$ProgressPreference = "SilentlyContinue"
$at = "http://10.0.2.2:8000"
$there = $false
while (-not $there) {
    # The network comes once this is heard.
    cmd.exe /c "echo here > COM1"
    Start-Sleep 2
    try { $there = (Invoke-WebRequest "$at/hello" -UseBasicParsing -TimeoutSec 5).StatusCode -eq 200 } catch {}
}
function Tell([string] $Text) {
    if ($Text) { try { Invoke-RestMethod "$at/say" -Method Put -Body ([Text.Encoding]::UTF8.GetBytes($Text)) -ContentType "text/plain" | Out-Null } catch {} }
}
$v = Get-ItemProperty "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion"
Tell "the agent is there, as $env:USERNAME: $($v.EditionID) $($v.DisplayVersion) $($v.CurrentBuild).$($v.UBR)`n"
powercfg.exe /change monitor-timeout-ac 0
powercfg.exe /change standby-timeout-ac 0
function Get-Program([string] $Name, [string] $Folder) {
    while (-not (Test-Path "C:\$Name.zip")) { try { Invoke-WebRequest "$at/$Name.zip" -UseBasicParsing -OutFile "C:\$Name.zip" } catch { Start-Sleep 3 } }
    New-Item -ItemType Directory $Folder -Force | Out-Null
    tar.exe -xf "C:\$Name.zip" -C $Folder
}
Get-Program "pwsh" "C:\pwsh"
Get-Program "node" "C:\node"
$node = (Get-ChildItem C:\node -Directory | Select-Object -First 1).FullName
$env:PATH = "C:\pwsh;$node;$env:PATH"
Tell "PowerShell and Node are there`n"
$last = ""
while ($true) {
    try { $next = "$((Invoke-WebRequest "$at/next" -UseBasicParsing).Content)".Trim() } catch { Start-Sleep 2; continue }
    if (-not $next -or $next -eq $last) { Start-Sleep 1; continue }
    $last = $next
    $number, $path = $next -split " ", 2
    $tree = "C:\work\$number"
    New-Item -ItemType Directory $tree -Force | Out-Null
    Invoke-WebRequest "$at/tree.tar" -UseBasicParsing -OutFile "$tree.tar"
    tar.exe -xf "$tree.tar" -C $tree
    $env:PHOTO_FROM = 100 * [int] $number
    $running = Start-Process C:\pwsh\pwsh.exe "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", "$tree\$path" -PassThru -WindowStyle Minimized -RedirectStandardOutput "$tree.txt" -RedirectStandardError "$tree.err"
    [void] $running.Handle
    $said = New-Object IO.StreamReader ([IO.File]::Open("$tree.txt", "Open", "Read", "ReadWrite"))
    do {
        $ended = $running.HasExited
        Tell $said.ReadToEnd()
        Start-Sleep -Milliseconds 500
    } until ($ended)
    Tell (Get-Content "$tree.err" -Raw)
    try { Invoke-RestMethod "$at/done/$number" -Method Put -Body "$($running.ExitCode)" | Out-Null } catch {}
}
