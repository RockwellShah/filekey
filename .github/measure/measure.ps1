# What FileKey takes on Windows: memory, time, processor use, handles, and what its part of Explorer's menu takes.
#   measure.ps1 BETA TOOLS PART…
# BETA has the artifacts of a run of desktop.yml, and TOOLS the programs measure.exe, fk.exe and menu.exe. For a computer that nobody uses.
param([Parameter(Mandatory)] [string] $Beta, [Parameter(Mandatory)] [string] $Tools, [string[]] $Parts = @("core", "app", "program", "package"))
$ErrorActionPreference = "Stop"
$processor = if ($env:PROCESSOR_ARCHITECTURE -eq "ARM64") { "arm64" } else { "x64" }
$Beta = (Resolve-Path $Beta).Path
$Tools = (Resolve-Path $Tools).Path
$work = Join-Path $env:RUNNER_TEMP "measure"
[void] (New-Item -ItemType Directory $work -Force)

Add-Type -TypeDefinition @"
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;

public static class Look {
    [StructLayout(LayoutKind.Sequential)] struct Counters {
        public uint cb, faults;
        public UIntPtr peakWorkingSet, workingSet, a, b, c, d, pagefile, peakPagefile, priv, privateWorkingSet;
        public ulong sharedCommit;
    }
    [DllImport("kernel32.dll")] static extern bool K32GetProcessMemoryInfo(IntPtr process, ref Counters counters, uint size);
    [DllImport("kernel32.dll")] static extern bool GetProcessHandleCount(IntPtr process, out uint count);
    [DllImport("user32.dll")] static extern uint GetGuiResources(IntPtr process, uint flags);
    delegate bool Each(IntPtr window, IntPtr extra);
    [DllImport("user32.dll")] static extern bool EnumWindows(Each each, IntPtr extra);
    [DllImport("user32.dll")] static extern bool IsWindowVisible(IntPtr window);
    [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr window, out uint process);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetWindowTextW(IntPtr window, StringBuilder text, int size);
    [DllImport("user32.dll")] static extern bool PostMessageW(IntPtr window, uint message, IntPtr a, IntPtr b);

    static double Mb(UIntPtr bytes) { return bytes.ToUInt64() / 1048576.0; }

    static Counters Of(Process process) {
        var counters = new Counters();
        foreach (var less in new uint[] { 0, 16 }) {
            counters.cb = (uint)Marshal.SizeOf(typeof(Counters)) - less;
            if (K32GetProcessMemoryInfo(process.Handle, ref counters, counters.cb)) break;
        }
        return counters;
    }

    public static string At(Process process) {
        process.Refresh();
        var counters = Of(process);
        uint handles;
        GetProcessHandleCount(process.Handle, out handles);
        return string.Format("{0,5:F1} MB of its own, {1,5:F1} in memory ({2,5:F1} not shared), at most {3,5:F1} | threads {4} handles {5} gdi {6} user {7} | busy for {8:F0} ms since it began",
            Mb(counters.priv), Mb(counters.workingSet), Mb(counters.privateWorkingSet), Mb(counters.peakPagefile), process.Threads.Count, handles,
            GetGuiResources(process.Handle, 0), GetGuiResources(process.Handle, 1), process.TotalProcessorTime.TotalMilliseconds);
    }

    // Runs a program to its end, and says what it took.
    public static string Run(string program, string arguments, string folder) {
        var how = new ProcessStartInfo(program, arguments) { UseShellExecute = false, WorkingDirectory = folder, RedirectStandardOutput = true };
        var clock = Stopwatch.StartNew();
        using (var process = Process.Start(how)) {
            process.StandardOutput.ReadToEnd();
            process.WaitForExit();
            var took = clock.Elapsed;
            var counters = Of(process);
            return string.Format("{0,7:F2} s, busy for {1,6:F2} s ({2:F2} in Windows), at most {3,6:F1} MB of its own, {4,6:F1} in memory{5}", took.TotalSeconds,
                process.TotalProcessorTime.TotalSeconds, process.PrivilegedProcessorTime.TotalSeconds, Mb(counters.peakPagefile), Mb(counters.peakWorkingSet),
                process.ExitCode == 0 ? "" : ", and FAILED with " + process.ExitCode);
        }
    }

    public static List<IntPtr> WindowsOf(int id) {
        var found = new List<IntPtr>();
        EnumWindows((window, extra) => {
            uint owner;
            GetWindowThreadProcessId(window, out owner);
            var text = new StringBuilder(200);
            if (owner == id && IsWindowVisible(window) && GetWindowTextW(window, text, 200) > 0) found.Add(window);
            return true;
        }, IntPtr.Zero);
        return found;
    }

    // How long until a program shows a window, from when something else is started.
    public static double UntilWindow(string program, string arguments, Process running, out Process started) {
        var clock = Stopwatch.StartNew();
        started = Process.Start(new ProcessStartInfo(program, arguments) { UseShellExecute = false });
        while (WindowsOf((running ?? started).Id).Count == 0) {
            if (clock.Elapsed.TotalSeconds > 60) throw new Exception("no window came");
            Thread.Sleep(1);
        }
        return clock.Elapsed.TotalMilliseconds;
    }

    public static void Close(int id) { foreach (var window in WindowsOf(id)) PostMessageW(window, 0x10, IntPtr.Zero, IntPtr.Zero); }

    public static void Write(string path, int megabytes) {
        var block = new byte[1 << 20];
        new Random(7).NextBytes(block);
        using (var file = System.IO.File.Create(path)) for (var n = 0; n < megabytes; n++) file.Write(block, 0, block.Length);
    }

    public static void Folder(string path, int count) {
        var block = new byte[100];
        for (var n = 0; n < count; n++) {
            var at = System.IO.Path.Combine(path, "group " + n / 1000);
            if (n % 1000 == 0) System.IO.Directory.CreateDirectory(at);
            System.IO.File.WriteAllBytes(System.IO.Path.Combine(at, "A file with a usual name " + n.ToString("D7") + ".txt"), block);
        }
    }
}
"@

function Say([string] $What) { Write-Host "RESULT $What" }

$system, $cores = (Get-CimInstance Win32_OperatingSystem), (Get-CimInstance Win32_Processor)
Say "$($system.Caption) $($system.Version), $processor, $($cores[0].Name), $($env:NUMBER_OF_PROCESSORS) threads, $([int] ($system.TotalVisibleMemorySize / 1MB)) GB"
try { $defender = Get-MpComputerStatus; Say "Defender: watches files: $($defender.RealTimeProtectionEnabled)" } catch { Say "Defender: $_" }
Get-PSDrive -PSProvider FileSystem | ForEach-Object { Say "disk $($_.Name): $([int] ($_.Free / 1GB)) GB free" }
Say "work is in $work"

if ($Parts -contains "core") {
    $prf = "11" * 32
    $at = (New-Item -ItemType Directory "$work\core" -Force).FullName
    [Look]::Write("$at\one.bin", 1024)
    foreach ($time in 1..2) {
        Say "core: encrypt 1 GB $([Look]::Run("$Tools\fk.exe", "lock $prf one.bin", $at))"
        [void] (New-Item -ItemType Directory "$at\out" -Force)
        Move-Item "$at\one.bin.filekey" "$at\out\one.bin.filekey"
        Say "core: decrypt 1 GB $([Look]::Run("$Tools\fk.exe", "unlock $prf one.bin.filekey", "$at\out"))"
        Remove-Item "$at\out" -Recurse
    }
    Remove-Item "$at\one.bin"
    foreach ($count in 1000, 10000) {
        $clock = [Diagnostics.Stopwatch]::StartNew()
        [Look]::Folder("$at\Folder", $count)
        Say "core: making a folder of $count files took $($clock.Elapsed.TotalSeconds.ToString("F2")) s"
        Say "core: encrypt a folder of $count files $([Look]::Run("$Tools\fk.exe", "lock $prf Folder", $at))"
        Say "core: copying it with robocopy $([Look]::Run("robocopy.exe", "Folder Copy /E /NFL /NDL /NJH /NJS", $at))"
        Remove-Item "$at\Copy", "$at\Folder" -Recurse
        Say "core: decrypt a folder of $count files $([Look]::Run("$Tools\fk.exe", "unlock $prf Folder.zip.filekey", $at))"
        Remove-Item "$at\*" -Recurse
    }
}

if ($Parts -contains "app") {
    # The app with a passkey that answers by itself.
    foreach ($steps in "home home-closed logs logs-closed idle:10 windows:10", "big:2048 many:1000 folder:10000 idle:5",
        "requests:200 burst:300 refused:1000 refused:3000 failed:300 log:20000 clear progress:5 idle:5") {
        $how = @("$work\app") + $steps.Split(" ")
        & "$Tools\measure.exe" @how 2>&1 | ForEach-Object { Say "app: $_" }
        if ($LASTEXITCODE) { Say "app: FAILED with $LASTEXITCODE" }
    }
}

if ($Parts -contains "program") {
    # FileKey.exe, as people get it.
    $at = (New-Item -ItemType Directory "$work\program" -Force).FullName
    Copy-Item "$Beta\windows-$processor\filekey.exe" "$at\FileKey.exe"
    Copy-Item "$Beta\windows-$processor\filekey_explorer.dll" $at
    $settings = (New-Item -ItemType Directory "$env:LOCALAPPDATA\FileKey" -Force).FullName
    Set-Content "$settings\settings.json" '{"passkey_ready": true, "welcomed": true, "open_at_login_set": true}'
    $filekey = "$at\FileKey.exe"
    Say "program: FileKey.exe has $([int] ((Get-Item $filekey).Length / 1KB)) KB, filekey_explorer.dll $([int] ((Get-Item "$at\filekey_explorer.dll").Length / 1KB)) KB"
    foreach ($time in 1..6) {
        $process = $null
        $took = [Look]::UntilWindow($filekey, "", $null, [ref] $process)
        Say "program: its window shows $([int] $took) ms after it's started"
        Start-Sleep 1
        if ($time -eq 6) { Start-Sleep 2; Say "program: with that open $([Look]::At($process))" }
        & $filekey --quit | Out-Null
        $process.WaitForExit()
    }
    $process = Start-Process $filekey "--at-login" -PassThru
    [void] $process.Handle
    foreach ($seconds in 5, 20, 20) { Start-Sleep $seconds; Say "program: as after a login $([Look]::At($process))" }
    try {
        $counted = Get-Counter "\Thread(filekey/*)\Context Switches/sec" -SampleInterval 5 -MaxSamples 1
        $all = $counted.CounterSamples | Where-Object CookedValue -gt 0
        Say "program: at rest it wakes up $([Math]::Round(($all | Measure-Object CookedValue -Sum).Sum, 2)) times a second ($(($all | ForEach-Object { "$($_.InstanceName): $([Math]::Round($_.CookedValue, 2))" }) -join ", "))"
    } catch { Say "program: no counter: $_" }
    foreach ($time in 1..5) {
        $second = $null
        $took = [Look]::UntilWindow($filekey, "", $process, [ref] $second)
        Say "program: FileKey runs already, and its window shows $([int] $took) ms after it's started again"
        Start-Sleep 1
        [Look]::Close($process.Id)
        Start-Sleep 1
    }
    Say "program: with that closed again $([Look]::At($process))"
    $clock = [Diagnostics.Stopwatch]::StartNew()
    foreach ($time in 1..100) { $second = Start-Process $filekey "--at-login" -PassThru; $second.WaitForExit() }
    Say "program: 100 more copies that go again took $([int] $clock.Elapsed.TotalMilliseconds) ms, and then $([Look]::At($process))"
    & $filekey --quit | Out-Null
    $process.WaitForExit()
    & "$Tools\menu.exe" "$at\filekey_explorer.dll" 2>&1 | ForEach-Object { Say "menu, older: $_" }
}

if ($Parts -contains "package") {
    . "$env:GITHUB_WORKSPACE/desktop/windows/sdk.ps1"
    Import-Module Appx -UseWindowsPowerShell -WarningAction Ignore
    $at = (New-Item -ItemType Directory "$work\package" -Force).FullName
    Copy-Item "$Beta\FileKey-for-Microsoft-Store\FileKey.msixbundle" $at
    Use makeappx unbundle /p "$at\FileKey.msixbundle" /d "$at\bundle"
    Use makeappx unpack /p "$at\bundle\FileKey-$processor.msix" /d "$at\in it"
    $identity = ([xml] (Get-Content -Raw "$at\in it\AppxManifest.xml")).Package.Identity
    $mine = New-SelfSignedCertificate -Type Custom -Subject $identity.Publisher -KeyUsage DigitalSignature -CertStoreLocation Cert:\CurrentUser\My `
        -NotAfter (Get-Date).AddDays(30) -TextExtension "2.5.29.37={text}1.3.6.1.5.5.7.3.3", "2.5.29.19={text}"
    $trusted = [Security.Cryptography.X509Certificates.X509Store]::new("TrustedPeople", "LocalMachine")
    $trusted.Open("ReadWrite")
    $trusted.Add([Security.Cryptography.X509Certificates.X509Certificate2]::new((Get-Item "Cert:\CurrentUser\My\$($mine.Thumbprint)").RawData))
    Use signtool sign /q /fd SHA256 /sha1 $mine.Thumbprint "$at\FileKey.msixbundle"
    Add-AppxPackage "$at\FileKey.msixbundle"
    $package = Get-AppxPackage $identity.Name
    Say "package: $($package.PackageFullName) is $($package.Status)"
    $settings = (New-Item -ItemType Directory "$env:LOCALAPPDATA\Packages\$($package.PackageFamilyName)\LocalCache\Local\FileKey" -Force).FullName
    Set-Content "$settings\settings.json" '{"passkey_ready": true, "welcomed": true, "open_at_login_set": true}'
    $alias = "$env:LOCALAPPDATA\Microsoft\WindowsApps\filekey.exe"
    foreach ($time in 1..3) {
        $clock = [Diagnostics.Stopwatch]::StartNew()
        explorer.exe "shell:AppsFolder\$($package.PackageFamilyName)!FileKey"
        while (-not ($process = Get-Process FileKey -ErrorAction Ignore | Select-Object -First 1) -or [Look]::WindowsOf($process.Id).Count -eq 0) {
            if ($clock.Elapsed.TotalSeconds -gt 60) { throw "no window came" }
            Start-Sleep -Milliseconds 5
        }
        Say "package: its window shows about $([int] $clock.Elapsed.TotalMilliseconds) ms after it's opened from the Start menu"
        Start-Sleep 3
        Say "package: with that open $([Look]::At($process))"
        [Look]::Close($process.Id)
        Start-Sleep 5
        Say "package: with that closed $([Look]::At($process))"
        & $alias --quit | Out-Null
        Start-Sleep 2
    }
    # Windows runs its part of the menu in a process of its own.
    $menu = Start-Process "$Tools\menu.exe" "--package", "15" -PassThru -NoNewWindow -RedirectStandardOutput "$work\menu.txt"
    [void] $menu.Handle
    $host_of = { Get-Process dllhost -ErrorAction Ignore | Where-Object { try { $_.Modules.ModuleName -contains "filekey_explorer.dll" } catch { $false } } | Select-Object -First 1 }
    $most = $null
    while (-not $menu.HasExited) {
        if ($there = & $host_of) { $most = "$([Look]::At($there))"; $last = $there }
        if ((Get-Content "$work\menu.txt" -Raw -ErrorAction Ignore) -match "let go of" -and -not $told) { $told = $true; Say "menu, Windows 11: its process $most" }
        Start-Sleep 1
    }
    Get-Content "$work\menu.txt" | ForEach-Object { Say "menu, Windows 11: $_" }
    $clock = [Diagnostics.Stopwatch]::StartNew()
    while ((& $host_of) -and $clock.Elapsed.TotalSeconds -lt 60) { Start-Sleep 1 }
    Say "menu, Windows 11: its process is $(if (& $host_of) { "still there" } else { "gone" }) after $([int] $clock.Elapsed.TotalSeconds) s"
    $package | Remove-AppxPackage
}
Say "done"
