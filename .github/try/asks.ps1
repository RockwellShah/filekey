# Asks Windows' passkey API for something, in a program of its own, and answers Windows' window with $pin.
$asked = 0
function Ask([string] $What, [string[]] $Rest) {
    $told = "$env:TEMP\told-$($script:asked++).txt"
    $before = Get-Date
    $asking = Start-Process pwsh (@("-NoProfile", "-ExecutionPolicy", "Bypass", "-File", "`"$PSScriptRoot\ask.ps1`"", "-Told", "`"$told`"") + $Rest) -PassThru -WindowStyle Hidden
    [void] $asking.Handle
    Answer $What $pin { $asking.HasExited } 60
    if (-not $asking.HasExited) { $asking.Kill() }
    $text = Get-Content $told -Raw -ErrorAction Ignore
    Write-Host "RESULT $What`n$text"
    Get-WinEvent -FilterHashtable @{ LogName = "Microsoft-Windows-WebAuthN/Operational"; StartTime = $before } -Oldest -ErrorAction Ignore | Where-Object { $_.LevelDisplayName -in "Error", "Warning" } |
        ForEach-Object { Write-Host "  EVENT $($_.Id) $($_.LevelDisplayName): $(($_.Message -replace "\s+", " ") -replace "^(.{700}).*", '$1')" }
    if ($text -cmatch "(?m)^ID (\S+)") { $Matches[1] }
}
