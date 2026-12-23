param([Parameter(Mandatory)] [string] $Built)
$ErrorActionPreference = "Continue"
$look = "C:\look"
New-Item -ItemType Directory $look -Force | Out-Null
icacls $look /grant "Everyone:(OI)(CI)F" | Out-Null
function Say([string] $What) { Write-Host "`n=== $(Get-Date -Format HH:mm:ss) $What" }
function Told([string] $What, [int] $Seconds = 6) {
    Start-Sleep $Seconds
    Write-Host "--- $What"
    if (Test-Path "$look\told.txt") { Get-Content "$look\told.txt" | ForEach-Object { Write-Host "  $_" }; Remove-Item "$look\told.txt" } else { Write-Host "  (nothing)" }
}
$processor = if ($env:PROCESSOR_ARCHITECTURE -eq "ARM64") { "arm64" } else { "x64" }
$kits = "${env:ProgramFiles(x86)}\Windows Kits\10"
$tools = (Get-Item "$kits\bin\10.*\$processor\makeappx.exe" | Sort-Object { [version] $_.Directory.Parent.Name } | Select-Object -Last 1).DirectoryName

Say "the screen"
Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
public static class Display {
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    public struct Mode {
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] public string device;
        public short specVersion, driverVersion, size, driverExtra; public int fields, x, y, orientation, fixedOutput;
        public short color, duplex, yResolution, ttOption, collate;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] public string form;
        public short logPixels; public int bits, width, height, flags, frequency, icm, icmIntent, media, dither, r1, r2, panX, panY;
    }
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern bool EnumDisplaySettingsW(string device, int which, ref Mode mode);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int ChangeDisplaySettingsW(ref Mode mode, int flags);
    static Mode Empty() { var mode = new Mode(); mode.size = (short)Marshal.SizeOf(mode); return mode; }
    public static string Now() { var mode = Empty(); EnumDisplaySettingsW(null, -1, ref mode); return mode.width + "x" + mode.height + "x" + mode.bits; }
    public static List<string> All() {
        var found = new List<string>();
        var mode = Empty();
        for (int n = 0; EnumDisplaySettingsW(null, n, ref mode); n++) { var name = mode.width + "x" + mode.height; if (!found.Contains(name)) found.Add(name); }
        return found;
    }
    public static int Set(int width, int height) {
        var mode = Empty(); EnumDisplaySettingsW(null, -1, ref mode);
        mode.width = width; mode.height = height; mode.fields = 0x80000 | 0x100000;
        return ChangeDisplaySettingsW(ref mode, 0);
    }
}
'@
Write-Host "  now $([Display]::Now()), can be $([Display]::All() -join " ")"
Write-Host "  1920x1080: $([Display]::Set(1920, 1080)), now $([Display]::Now())"
quser | Write-Host

Say "a package"
$winmd = "$kits\UnionMetadata\$(Split-Path (Split-Path $tools) -Leaf)\Windows.winmd"
$facade = Get-ChildItem "${env:ProgramFiles(x86)}\Reference Assemblies\Microsoft\Framework\.NETFramework\v4.*\Facades\System.Runtime.dll" | Select-Object -Last 1
Write-Host "  $winmd $(Test-Path $winmd), $($facade.FullName)"
$compiler = "$env:SystemRoot\Microsoft.NET\Framework64\v4.0.30319\csc.exe"
if (-not (Test-Path $compiler)) { $compiler = "$env:SystemRoot\Microsoft.NET\FrameworkArm64\v4.0.30319\csc.exe" }
& $compiler /nologo /target:winexe "/out:$look\standin.exe" "/r:$winmd" "/r:$($facade.FullName)" "$PSScriptRoot\standin.cs" | Write-Host
Copy-Item "$PSScriptRoot\task.ps1", "$PSScriptRoot\first.ps1" $look
$folder = "$look\standin1"
$assets = (New-Item -ItemType Directory "$folder\Assets" -Force).FullName
$icons = (Resolve-Path "$PSScriptRoot\..\..\desktop\icons").Path
foreach ($name in "Square44x44Logo", "Square150x150Logo", "StoreLogo", "Document") { Copy-Item "$icons\app\256.png" "$assets\$name.png" }
Copy-Item "$look\standin.exe" "$folder\FileKey.exe"
Copy-Item "$Built\filekey_explorer.dll" $folder
$manifest = (Get-Content -Raw "$PSScriptRoot\AppxManifest.xml").Replace('"VERSION"', '"1.0.0.0"').Replace('"PROCESSOR"', "`"$processor`"")
[IO.File]::WriteAllText("$folder\AppxManifest.xml", $manifest)
& "$tools\makeappx.exe" pack /d $folder /p "$look\standin1.msix" /o | Select-Object -Last 3 | Write-Host
$made = New-SelfSignedCertificate -Type Custom -Subject "CN=FileKey for a test" -KeyUsage DigitalSignature -CertStoreLocation Cert:\CurrentUser\My `
    -NotAfter (Get-Date).AddDays(30) -TextExtension "2.5.29.37={text}1.3.6.1.5.5.7.3.3", "2.5.29.19={text}"
Export-Certificate -Cert $made -FilePath "$look\test.cer" | Out-Null
Import-Certificate "$look\test.cer" -CertStoreLocation Cert:\LocalMachine\TrustedPeople | Out-Null
& "$tools\signtool.exe" sign /q /fd SHA256 /sha1 $made.Thumbprint "$look\standin1.msix" | Write-Host
Add-AppxPackage "$look\standin1.msix"
$family = (Get-AppxPackage app.filekey.FileKey).PackageFamilyName
explorer.exe "shell:AppsFolder\$family!FileKey"
Told "from the Start menu"
Set-Content "$look\a.filekey" "x"
Invoke-Item "$look\a.filekey"
Told "a file is opened"
& filekey.exe --encrypt "$look\a.filekey"
Told "by its alias"
Invoke-CommandInDesktopPackage -PackageFamilyName $family -AppId FileKey -Command powershell.exe -Args "-NoProfile -ExecutionPolicy Bypass -File C:\look\task.ps1 enable" -PreventBreakaway
Start-Sleep 8
Get-Content "$look\task.txt" | ForEach-Object { Write-Host "  $_" }

Say "Explorer starts again"
$run = "HKCU:\Software\Microsoft\Windows\CurrentVersion"
New-Item "$run\Run" -ErrorAction Ignore | Out-Null
New-ItemProperty "$run\Run" "Look" -Value 'cmd /c echo an ordinary entry ran >> C:\look\told.txt' -Force | Out-Null
New-Item "$run\Explorer\Serialize" -Force | New-ItemProperty -Name StartupDelayInMSec -Value 0 -PropertyType DWord -Force | Out-Null
foreach ($key in Get-ChildItem "$run\Explorer\SessionInfo" -Recurse -ErrorAction Ignore | Where-Object PSChildName -in "StartupHasBeenRun", "RunStuffHasBeenRun", "UserInitHasBeenRun") {
    Remove-Item $key.PSPath -Recurse
    Write-Host "  removed $($key.Name)"
}
Stop-Process -Name explorer -Force
Start-Sleep 5
if (-not (Get-Process explorer -ErrorAction Ignore)) { Write-Host "  no explorer by itself"; Start-Process explorer.exe }
Told "after Explorer started again" 75

if ($processor -ne "x64") { return }
Say "another person logs in"
$password = "Look 1 " + [guid]::NewGuid()
New-LocalUser looker -Password (ConvertTo-SecureString $password -AsPlainText -Force) | Out-Null
Add-LocalGroupMember Administrators looker
$server = "HKLM:\SYSTEM\CurrentControlSet\Control\Terminal Server"
Set-ItemProperty $server fDenyTSConnections 0
Get-Service TermService | Out-String | Write-Host
Start-Service TermService
Enable-NetFirewallRule -DisplayGroup "Remote Desktop" -ErrorAction Continue
New-Item "HKCU:\Software\Microsoft\Terminal Server Client" -Force | New-ItemProperty -Name AuthenticationLevelOverride -Value 0 -PropertyType DWord -Force | Out-Null
cmdkey /generic:TERMSRV/127.0.0.2 "/user:$env:COMPUTERNAME\looker" "/pass:$password" | Out-Null
function Photo([string] $Name) {
    Add-Type -AssemblyName System.Windows.Forms, System.Drawing
    $area = [Windows.Forms.SystemInformation]::VirtualScreen
    $picture = New-Object Drawing.Bitmap $area.Width, $area.Height
    [Drawing.Graphics]::FromImage($picture).CopyFromScreen($area.Location, [Drawing.Point]::Empty, $area.Size)
    $small = New-Object Drawing.Bitmap $picture, 960, ([int] (960 * $area.Height / $area.Width))
    $kept = New-Object IO.MemoryStream
    $small.Save($kept, [Drawing.Imaging.ImageFormat]::Jpeg)
    Write-Host "PHOTO $Name $([Convert]::ToBase64String($kept.ToArray()))"
}
function Connect {
    Start-Process mstsc "/v:127.0.0.2 /w:1280 /h:800"
    foreach ($n in 1..60) {
        Start-Sleep 2
        $session = (Get-Process explorer -IncludeUserName -ErrorAction Ignore | Where-Object UserName -like "*\looker").SessionId | Select-Object -First 1
        if ($session) { Write-Host "  $(Get-Date -Format HH:mm:ss) in, session $session"; return $session }
    }
    Write-Host "  never got in"
    quser | Write-Host
    Photo "stuck"
}
$session = Connect
if (-not $session) { return }
Start-Sleep 20
Photo "in"
$action = New-ScheduledTaskAction -Execute powershell.exe -Argument "-NoProfile -ExecutionPolicy Bypass -File C:\look\first.ps1"
Register-ScheduledTask look -Action $action -Principal (New-ScheduledTaskPrincipal -UserId looker -LogonType Interactive) | Out-Null
Start-ScheduledTask look
foreach ($n in 1..45) { Start-Sleep 2; if (Test-Path "$look\first.done") { break } }
Get-Content "$look\first.txt" -ErrorAction Ignore | ForEach-Object { Write-Host "  $_" }
Get-Content "$look\task.txt" -ErrorAction Ignore | ForEach-Object { Write-Host "  $_" }
Told "in their first session"
Say "they log out"
logoff $session
Start-Sleep 10
quser | Write-Host
Get-Process mstsc -ErrorAction Ignore | Stop-Process
Told "until then" 1
Say "they log in again"
$session = Connect
Told "at login" 60
Photo "at-login"
Told "a while later" 60
Get-WinEvent -LogName "Microsoft-Windows-Shell-Core/Operational" -MaxEvents 200 -ErrorAction Ignore | Where-Object { $_.TimeCreated -gt (Get-Date).AddMinutes(-3) -and $_.Message -match "startup|Run|FileKey|logon" } |
    ForEach-Object { Write-Host "  $($_.TimeCreated.ToString("HH:mm:ss")) $($_.Id) $(($_.Message -split "`n")[0])" }
if ($session) { logoff $session }
exit 0
