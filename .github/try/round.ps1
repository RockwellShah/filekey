# The whole round with one passkey, whose PIN is $pin: FileKey makes it and locks a file, and opens that after it started anew. Then
# filekey.app opens the same file in Edge and locks another, which FileKey opens. $program is FileKey.
$settings = "$env:LOCALAPPDATA\FileKey"
function Same([string] $What, [string] $One, [string] $Other) {
    $same = (Test-Path $One) -and (Test-Path $Other) -and (Get-FileHash $One).Hash -eq (Get-FileHash $Other).Hash
    Write-Host "$(if ($same) { "PASS" } else { "FAIL" }) $What"
}
function Get-Site {
    if (Test-Path "$PSScriptRoot/../../reference/e2e/node_modules") { return }
    Push-Location "$PSScriptRoot/../../reference/e2e"
    npm ci --no-audit --no-fund 2>&1 | Select-Object -Last 3 | Out-String | Write-Host
    Pop-Location
}
function New-Things([string] $Name) {
    $script:folder = (New-Item -ItemType Directory "$env:USERPROFILE\Documents\$Name").FullName
    $secret = [byte[]]::new(300000)
    [Random]::new(5).NextBytes($secret)
    [IO.File]::WriteAllBytes("$folder\from FileKey.bin", $secret)
    [IO.File]::WriteAllBytes("$folder\original.bin", $secret)
    [IO.File]::WriteAllBytes("$folder\from the site.bin", $secret[0..99999])
    [IO.File]::WriteAllBytes("$folder\original of the site.bin", $secret[0..99999])
}
function Open-WithFileKey([string] $What, [string] $Name, [string] $Original) {
    & $program --quit | Out-Null
    Remove-Item "$folder\$Name"
    Start-Process $program "`"$folder\$Name.filekey`""
    Answer $What $pin { Test-Path "$folder\$Name" }
    Start-Sleep 2
    Photo ($What -replace "\W+", "-")
    Same $What "$folder\$Name" "$folder\$Original"
}
function Use-Site([string] $What, [string[]] $Rest) {
    Get-Site
    $told = "$env:TEMP\site-$([Guid]::NewGuid()).txt"
    $site = Start-Process node (@("`"$PSScriptRoot\site.mjs`"", "`"$folder`"") + $Rest) -PassThru -NoNewWindow -RedirectStandardOutput $told -RedirectStandardError "$told.err"
    [void] $site.Handle
    Answer $What $pin { $site.HasExited } 150
    if (-not $site.HasExited) { $site.Kill() }
    Get-Content $told, "$told.err" -ErrorAction Ignore | Out-String -Width 300 | Write-Host
}

function Round-FromFileKey {
    Say "FileKey makes a passkey"
    New-Things "Things of mine"
    & $program --version | Out-String | Write-Host
    Start-Process $program "--encrypt", "`"$folder\from FileKey.bin`""
    $create = Until "Create Passkey" { Find "FileKey" "^Create Passkey$" "Button" }
    Photo "setup"
    Press $create
    Answer "FileKey makes a passkey and locks a file" $pin { Test-Path "$folder\from FileKey.bin.filekey" }
    Start-Sleep 2
    Photo "encrypted"
    Tree "FileKey"
    Open-WithFileKey "FileKey, started anew, opens its file" "from FileKey.bin" "original.bin"
    Use-Site "the site opens that file and locks another" @()
    if (Test-Path "$folder\from the site.bin.filekey") { Open-WithFileKey "FileKey opens the site's file" "from the site.bin" "original of the site.bin" }
    Get-ChildItem $folder | Out-String | Write-Host
    & $program --quit | Out-Null
}
# The other way round: filekey.app makes the passkey.
function Round-FromSite {
    Say "the site makes a passkey"
    New-Things "Things of the site"
    Use-Site "the site makes a passkey and locks a file" @("create")
    if (Test-Path "$folder\from the site.bin.filekey") { Open-WithFileKey "FileKey opens a file from a passkey of the site" "from the site.bin" "original of the site.bin" }
    Get-ChildItem $folder | Out-String | Write-Host
    & $program --quit | Out-Null
}
