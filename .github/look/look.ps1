param([Parameter(Mandatory)] [string] $Built)
$ErrorActionPreference = "Continue"
$look = "C:\look"
New-Item -ItemType Directory $look -Force | Out-Null
function Say([string] $What) { Write-Host "`n=== $(Get-Date -Format HH:mm:ss) $What" }
function Told([string] $What, [int] $Seconds = 6) {
    Start-Sleep $Seconds
    Write-Host "--- $What"
    if (Test-Path "$look\told.txt") { Get-Content "$look\told.txt" | ForEach-Object { Write-Host "  $_" }; Remove-Item "$look\told.txt" } else { Write-Host "  (nothing)" }
}

Say "the computer"
$about = Get-ItemProperty "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion"
Write-Host "$($about.ProductName) $($about.DisplayVersion) $($about.CurrentBuildNumber).$($about.UBR) $env:PROCESSOR_ARCHITECTURE"
$processor = if ($env:PROCESSOR_ARCHITECTURE -eq "ARM64") { "arm64" } else { "x64" }
$kits = "${env:ProgramFiles(x86)}\Windows Kits\10"
$tools = (Get-Item "$kits\bin\10.*\$processor\makeappx.exe" | Sort-Object { [version] $_.Directory.Parent.Name } | Select-Object -Last 1).DirectoryName
Write-Host "tools: $tools"
Get-Item "$tools\makepri.exe", "$tools\signtool.exe", "$kits\App Certification Kit\appcert.exe" | ForEach-Object { Write-Host "  $($_.FullName)" }
Get-ItemProperty "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\AppModelUnlock" -ErrorAction Ignore | Out-String | Write-Host
Get-AppxPackage *WindowsStore* | Out-String | Write-Host

Say "programs"
Add-Type -OutputType WindowsApplication -OutputAssembly "$look\standin.exe" -Path "$PSScriptRoot\standin.cs" -ReferencedAssemblies System.Windows.Forms
Add-Type -OutputType ConsoleApplication -OutputAssembly "$look\probe.exe" -Path "$PSScriptRoot\probe.cs"
Copy-Item "$PSScriptRoot\task.ps1" $look

Say "pictures"
$assets = (New-Item -ItemType Directory "$look\layout\Assets" -Force).FullName
$icons = (Resolve-Path "$PSScriptRoot\..\..\desktop\icons").Path
foreach ($size in 16, 24, 32, 48, 64, 256) {
    foreach ($form in "", "_altform-unplated", "_altform-lightunplated") { Copy-Item "$icons\app\$size.png" "$assets\Square44x44Logo.targetsize-$size$form.png" }
    Copy-Item "$icons\document\$size.png" "$assets\Document.targetsize-$size.png"
}
Add-Type -AssemblyName System.Drawing
function Draw([string] $Name, [int] $Size) {
    $from = [Drawing.Image]::FromFile("$icons\app\512.png")
    $to = New-Object Drawing.Bitmap $Size, $Size
    $on = [Drawing.Graphics]::FromImage($to)
    $on.InterpolationMode = "HighQualityBicubic"
    $on.DrawImage($from, 0, 0, $Size, $Size)
    $to.Save("$assets\$Name.png")
}
Draw "Square44x44Logo.scale-200" 88
Draw "Square150x150Logo.scale-200" 300
Draw "StoreLogo.scale-200" 100
Push-Location "$look\layout"
& "$tools\makepri.exe" createconfig /cf "$look\priconfig.xml" /dq en-US /o
Get-Content "$look\priconfig.xml" | Write-Host
$config = [xml] (Get-Content "$look\priconfig.xml")
$packaging = $config.resources.SelectSingleNode("packaging")
if ($packaging) { [void] $config.resources.RemoveChild($packaging) }
$config.Save("$look\priconfig.xml")
& "$tools\makepri.exe" new /pr "$look\layout" /cf "$look\priconfig.xml" /mn "$look\none.xml" /in app.filekey.FileKey /of "$look\layout\resources.pri" /o
Pop-Location
Get-ChildItem "$look\layout" -Recurse | ForEach-Object { Write-Host "  $($_.FullName) $($_.Length)" }

$subject = "CN=FileKey for a test"
$made = New-SelfSignedCertificate -Type Custom -Subject $subject -KeyUsage DigitalSignature -CertStoreLocation Cert:\CurrentUser\My `
    -NotAfter (Get-Date).AddDays(30) -TextExtension "2.5.29.37={text}1.3.6.1.5.5.7.3.3", "2.5.29.19={text}"
Export-Certificate -Cert $made -FilePath "$look\test.cer" | Out-Null
Import-Certificate "$look\test.cer" -CertStoreLocation Cert:\LocalMachine\TrustedPeople | Out-Null

function Make([string] $Name, [string] $Version, [string] $Program, [switch] $Plain) {
    $folder = "$look\$Name"
    Copy-Item "$look\layout" $folder -Recurse
    Copy-Item $Program "$folder\FileKey.exe"
    Copy-Item "$Built\filekey_explorer.dll" $folder
    $manifest = (Get-Content -Raw "$PSScriptRoot\AppxManifest.xml").Replace('"VERSION"', "`"$Version`"").Replace('"PROCESSOR"', "`"$processor`"")
    if ($Plain) { $manifest = $manifest -replace "(?m)^.*UpdateWhileInUse.*$", "" }
    [IO.File]::WriteAllText("$folder\AppxManifest.xml", $manifest)
    & "$tools\makeappx.exe" pack /d $folder /p "$look\$Name.msix" /o | Select-Object -Last 6 | Write-Host
    & "$tools\signtool.exe" sign /q /fd SHA256 /sha1 $made.Thumbprint "$look\$Name.msix" | Write-Host
}
Say "packages"
Make "standin1" "1.0.0.0" "$look\standin.exe"
Make "standin2" "2.0.0.0" "$look\standin.exe"
Make "plain3" "3.0.0.0" "$look\standin.exe" -Plain
Make "plain4" "4.0.0.0" "$look\standin.exe" -Plain
Make "real5" "5.0.0.0" "$Built\filekey.exe"

function State([string] $When) {
    Write-Host "--- $When"
    Get-AppxPackage app.filekey.FileKey | ForEach-Object { Write-Host "  has $($_.PackageFullName) $($_.Status) $($_.SignatureKind)" }
    Get-Process FileKey -ErrorAction Ignore | ForEach-Object { Write-Host "  runs $($_.Id) $($_.Path)" }
}
function Add([string] $Name, [hashtable] $How = @{}) {
    $timer = [Diagnostics.Stopwatch]::StartNew()
    try { Add-AppxPackage "$look\$Name.msix" @How -ErrorAction Stop; $result = "added" } catch { $result = "failed: $($_.Exception.Message)" }
    Write-Host "  $Name $($How.Keys): $result ($($timer.ElapsedMilliseconds) ms)"
}

Say "installing the stand-in"
Add "standin1"
State "installed"
$family = (Get-AppxPackage app.filekey.FileKey).PackageFamilyName
$app = "shell:AppsFolder\$family!FileKey"
Get-StartApps FileKey | Out-String | Write-Host
$private = "$env:LOCALAPPDATA\Packages\$family"

Say "where a package's files go"
$folders = "$env:LOCALAPPDATA\Look there", "$env:APPDATA\Look there", "$env:USERPROFILE\AppData\LocalLow\Look there", "$env:TEMP", "$env:LOCALAPPDATA\Microsoft\Windows\INetCache", "$env:USERPROFILE\Documents", "$env:LOCALAPPDATA", "$env:PROGRAMDATA\Look there"
foreach ($folder in $folders) { New-Item -ItemType Directory $folder -Force | Out-Null; Set-Content "$folder\there.txt" "there" }
$list = ($folders | ForEach-Object { "`"$_`"" }) -join " "
Invoke-CommandInDesktopPackage -PackageFamilyName $family -AppId FileKey -Command "$look\probe.exe" -Args $list -PreventBreakaway
Start-Sleep 5
Get-Content "$look\probe.txt" | ForEach-Object { Write-Host "  $_" }
Write-Host "--- outside of it"
foreach ($folder in $folders) { Get-ChildItem "$folder\*.txt" -ErrorAction Ignore | Where-Object Name -match "made|renamed|there" | ForEach-Object { Write-Host "  $($_.FullName)" } }
Write-Host "--- in the package's own place"
Get-ChildItem $private -Recurse -ErrorAction Ignore | ForEach-Object { Write-Host "  $($_.FullName)" }

Say "starting it"
explorer.exe $app
Told "from the Start menu"
$files = (New-Item -ItemType Directory "$env:USERPROFILE\Documents\Look here" -Force).FullName
foreach ($name in "a b.filekey", "Übung 100%.filekey", "c.filekey") { Set-Content -LiteralPath "$files\$name" "x" }
Invoke-Item -LiteralPath "$files\a b.filekey"
Told "a file is opened"
$shell = New-Object -ComObject Shell.Application
Write-Host "  type: $($shell.NameSpace($files).ParseName("a b.filekey").Type)"
$items = $shell.NameSpace($files).Items()
$items.Filter(0x40, "*.filekey")
Write-Host "  $($items.Count) files"
$items.InvokeVerbEx("open")
Told "three files are opened"
Write-Host "  alias: $((Get-Command filekey.exe -ErrorAction Ignore).Source)"
& filekey.exe --encrypt "$files\c.filekey"
Told "by its alias"
cmd /c "filekey.exe --version"
Told "by its alias, from cmd"

Say "opening at login"
foreach ($what in "look", "enable", "look") {
    Invoke-CommandInDesktopPackage -PackageFamilyName $family -AppId FileKey -Command powershell.exe -Args "-NoProfile -ExecutionPolicy Bypass -File C:\look\task.ps1 $what" -PreventBreakaway
    Start-Sleep 6
}
Get-Content "$look\task.txt" | ForEach-Object { Write-Host "  $_" }
$data = "HKCU:\Software\Classes\Local Settings\Software\Microsoft\Windows\CurrentVersion\AppModel\SystemAppData\$family"
Get-ChildItem $data -Recurse -ErrorAction Ignore | Out-String | Write-Host
$run = "HKCU:\Software\Microsoft\Windows\CurrentVersion"
New-ItemProperty "$run\Run" "Look" -Value 'cmd /c echo ran >> C:\look\control.txt' -Force | Out-Null
New-Item "$run\Explorer\Serialize" -Force | New-ItemProperty -Name StartupDelayInMSec -Value 0 -PropertyType DWord -Force | Out-Null
Get-ChildItem "$run\Explorer\SessionInfo" -Recurse -ErrorAction Ignore | ForEach-Object { Write-Host "  $($_.Name)" }
foreach ($key in Get-ChildItem "$run\Explorer\SessionInfo" -Recurse -ErrorAction Ignore | Where-Object PSChildName -eq "StartupHasBeenRun") {
    Remove-Item $key.PSPath -Recurse
    Write-Host "  removed $($key.Name)"
}
Remove-Item "$look\told.txt" -ErrorAction Ignore
Stop-Process -Name explorer -Force
Start-Sleep 5
if (-not (Get-Process explorer -ErrorAction Ignore)) { Write-Host "  no explorer by itself"; Start-Process explorer.exe }
Told "after Explorer started again" 60
Write-Host "  an ordinary entry: $(Get-Content "$look\control.txt" -ErrorAction Ignore)"
Get-ChildItem "$run\Explorer\SessionInfo" -Recurse -ErrorAction Ignore | ForEach-Object { Write-Host "  $($_.Name)" }
Get-WinEvent -LogName "Microsoft-Windows-Shell-Core/Operational" -MaxEvents 60 -ErrorAction Ignore | Where-Object TimeCreated -gt (Get-Date).AddMinutes(-3) |
    ForEach-Object { Write-Host "  $($_.TimeCreated.ToString("HH:mm:ss")) $($_.Id) $(($_.Message -split "`n")[0])" }

Say "updating one that puts it off"
Set-Content "$look\stay" ""
explorer.exe $app
Told "it runs"
Add "standin2"
State "updated while it runs"
Start-Sleep 10
State "a while later"
Told "what it was told"
Add "standin2" @{ ForceApplicationShutdown = $true }
State "forced"
Add "standin2" @{ DeferRegistrationWhenPackagesAreInUse = $true }
State "put off by whoever updates"
Remove-Item "$look\stay"
Start-Sleep 5
State "it has quit"
Start-Sleep 20
State "a while later"
explorer.exe $app
Told "started again"
State "started again"
Add "standin2"
State "updated while it doesn't run"

Say "updating one that doesn't"
Add "plain3"
State "installed"
Set-Content "$look\stay" ""
explorer.exe $app
Told "it runs"
Add "plain4"
State "updated while it runs"
Told "what it was told"
Add "plain4" @{ ForceApplicationShutdown = $true }
State "forced"
Told "what it was told" 15
State "a while later"

Say "removing it while it runs"
Get-Process FileKey -ErrorAction Ignore | Out-String | Write-Host
try { Get-AppxPackage app.filekey.FileKey | Remove-AppxPackage -ErrorAction Stop; Write-Host "  removed" } catch { Write-Host "  failed: $_" }
State "removed"
Told "what it was told"
Write-Host "  its folder is there: $(Test-Path $private)"
Remove-Item "$look\stay" -ErrorAction Ignore

Say "the real one"
Add "real5"
State "installed"
explorer.exe $app
Start-Sleep 10
State "opened"
Get-ChildItem $private -Recurse -File -ErrorAction Ignore | ForEach-Object { Write-Host "  $($_.FullName)" }
Write-Host "  outside: $(Test-Path "$env:LOCALAPPDATA\FileKey")"
& filekey.exe --quit
Start-Sleep 5
State "quit"

Say "Microsoft's own check"
$kit = "$kits\App Certification Kit\appcert.exe"
if (Test-Path $kit) {
    & $kit reset | Write-Host
    $timer = [Diagnostics.Stopwatch]::StartNew()
    & $kit test -appxpackagepath "$look\real5.msix" -reportoutputpath "$look\report.xml" | Select-Object -Last 40 | Write-Host
    Write-Host "  took $($timer.Elapsed), exit code $LASTEXITCODE"
    if (Test-Path "$look\report.xml") { Get-Content "$look\report.xml" | Write-Host }
}
