# Installs FileKey as a person does, uses it from Explorer's right-click menu, updates it, and removes it again. FileKey's settings on
# this computer go too, so it's for a computer that nobody uses:
#   ./tests/installer.ps1 FileKey-Setup.exe
# What an installer brings is in the older menu only, which "Show more options" opens.
param([Parameter(Mandatory)] [string] $Installer)
$there = "$env:LOCALAPPDATA\Programs\FileKey"
$program = "$there\FileKey.exe"
. "$PSScriptRoot/windows.ps1"
$Installer = (Resolve-Path $Installer).Path
$settings = "$env:LOCALAPPDATA\FileKey"
$classes = "HKCU:\Software\Classes"
$windows = "HKCU:\Software\Microsoft\Windows\CurrentVersion"

# Runs an installer that shows nothing, and gives its exit code. Start-Process -Wait would wait for the FileKey that it opens too.
function Silently([string] $Program) {
    $process = Start-Process $Program "/S" -PassThru
    [void] $process.Handle
    if (-not $process.WaitForExit(120000)) { throw "$Program never ended" }
    $process.ExitCode
}

function Use-StandIn([scriptblock] $Work) {
    Move-Item $program "$notes\FileKey.exe"
    Copy-Item "$notes\stand-in.exe" $program
    try { & $Work } finally { Move-Item "$notes\FileKey.exe" $program -Force }
}

# Installing it
Start-Process $Installer
Check "it installs, and then FileKey opens" (Until "FileKey's window" { Get-WindowOf FileKey } 90)
[void] (Until "the installer to end" { -not (Get-Process ([IO.Path]::GetFileNameWithoutExtension($Installer)) -ErrorAction Ignore) })
Check "it's in the Start menu" (Until "the Start menu" { Get-StartApps FileKey })
Check "it's in the list of installed apps" ((Get-ItemProperty "$windows\Uninstall\FileKey").DisplayName -eq "FileKey")
Check "Windows knows its files" ($shell.NameSpace($folder).ParseName("a.txt.filekey").Type -eq "FileKey encrypted file")
Test-Rest "with a window open"
Quit
Set-Used $settings

# Using it
Open-Folder
Use-StandIn {
    foreach ($case in $cases) { Test-OlderMenu $case }
    # Enter opens what's selected, whatever that is.
    $open = @(Get-Process notepad -ErrorAction Ignore).Id
    Select-File "report.txt", "Photos"
    [System.Windows.Forms.SendKeys]::SendWait("{ENTER}")
    Start-Sleep 4
    Check "Enter never encrypts anything" (-not (Get-Told))
    Get-Process notepad -ErrorAction Ignore | Where-Object { $_.Id -notin $open } | Stop-Process
    $explorer.Navigate2($folder)
    [void] (Until "Explorer to be back" { $explorer.Document.Folder.Self.Path -eq $folder })
}
Open-Menu "report.txt" -Older
[OlderMenu]::Press("Encrypt with FileKey")
Test-Passkey "FileKey itself has Windows ask for the passkey"
Open-Menu "a.txt.filekey", "b.txt.filekey" -Older
[OlderMenu]::Press("Decrypt with FileKey")
Test-Decrypt "it takes files to decrypt"
Quit
foreach ($name in "a", "b") { Invoke-Item "$folder\$name.txt.filekey" }
Test-Decrypt "encrypted files open with it, all at once"

# Updating it while it runs, and while Explorer has its library
$library = "$there\filekey_explorer.dll"
$used = [Library]::LoadLibraryW($library)
$first = (Get-Process FileKey).Id
$file = fsutil file queryFileID $library
Check "it updates" ((Silently $Installer) -eq 0)
Check "FileKey runs again" (Until "FileKey" { Get-Process FileKey -ErrorAction Ignore | Where-Object { $_.Id -ne $first } })
Test-Rest "with nothing open"
Check "nothing opened" (-not (Get-WindowOf FileKey))
Check "the library is a new one" ((fsutil file queryFileID $library) -ne $file)
[void] [Library]::FreeLibrary($used)
Quit
Check "it updates while it doesn't run" ((Silently $Installer) -eq 0)
Start-Sleep 2
Check "and doesn't start then" (-not (Get-Process FileKey -ErrorAction Ignore))
# Explorer has had the library since it was used from there, which can go only once Explorer lets go of it.
Check "nothing old is left but that" (@(Get-ChildItem "$there\*.old").Count -le 1)
Use-StandIn { Test-OlderMenu $cases[0] }

# Removing it, while it runs
New-ItemProperty "$windows\Run" "FileKey" -Value "`"$program`" --at-login" -Force | Out-Null
Start-Process $program "--at-login"
Start-Sleep 3
Check "it's removed" ((Silently "$there\Uninstall.exe") -eq 0)
$all = @(
    $there
    $settings
    "$env:APPDATA\Microsoft\Windows\Start Menu\Programs\FileKey.lnk"
    "$windows\Uninstall\FileKey"
    "$windows\App Paths\FileKey.exe"
    "$classes\.filekey"
    "$classes\FileKey.EncryptedFile"
    "$classes\AllFilesystemObjects"
    "$classes\CLSID\{e7fa040e-48e8-4f06-bcd5-15fda973ba97}"
    "$classes\CLSID\{42b65e5a-1e46-4e3a-983b-ff641985f2d6}")
try { [void] (Until "all of it to go" { -not ($all | Where-Object { Test-Path $_ }) }) } catch { Write-Host $_ }
foreach ($what in $all) {
    Check "$what is gone" (-not (Test-Path $what))
    Get-ChildItem $what -Recurse -ErrorAction Ignore | Out-String | Write-Host
}
Check "it no longer opens at login" ($null -eq (Get-Item "$windows\Run").GetValue("FileKey"))
Check "it no longer runs" (-not (Get-Process FileKey -ErrorAction Ignore))
Test-NoMenu
Check "the person's files are still there" ((Get-ChildItem $folder).Count -eq 5)

End-Test
