# FileKey and filekey.app with Windows Hello, on a computer with a TPM: the whole round, with the PIN that the first script set up.
using namespace System.Windows.Automation
$ErrorActionPreference = "Continue"
[Console]::OutputEncoding = [Text.Encoding]::UTF8
$try = "$PSScriptRoot/../try"
. "$try/see.ps1"
$pin = "271828"
Clear-Desktop
$folder = (New-Item -ItemType Directory "C:\FileKey" -Force).FullName
$program = "$folder\filekey.exe"
[void] (Until "FileKey" { Invoke-WebRequest "http://10.0.2.2:8000/filekey.exe" -OutFile $program; Test-Path $program } 600)
. "$try/round.ps1"
Round-FromFileKey
exit 0
