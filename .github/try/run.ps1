# Which condition for a right-click item tells files that are called *.filekey from folders that are.
$ErrorActionPreference = "Stop"
$folder = (New-Item -ItemType Directory "$env:USERPROFILE\Documents\Trial").FullName
foreach ($name in "a.txt", "a.txt.filekey", "B.FILEKEY") { Set-Content "$folder\$name" "a" }
foreach ($name in "Photos", "Old.filekey") { [void] (New-Item -ItemType Directory "$folder\$name") }
Compress-Archive "$folder\a.txt" "$folder\a.zip"
$whens = @(
    'System.FileName:"*.filekey"'
    'NOT System.FileName:"*.filekey"'
    'System.ItemType:=".filekey"'
    'NOT System.ItemType:=".filekey"'
    'System.ItemType:.filekey'
    'NOT System.ItemType:.filekey'
    'System.FileExtension:=".filekey"'
    'NOT System.FileExtension:=".filekey"'
    'System.FileName:"*.filekey" AND System.IsFolder:=System.StructuredQueryType.Boolean#False'
    'System.FileName:"*.filekey" AND NOT System.IsFolder:=System.StructuredQueryType.Boolean#True'
    'NOT System.FileName:"*.filekey" OR System.IsFolder:=System.StructuredQueryType.Boolean#True'
    'NOT (System.FileName:"*.filekey" AND System.IsFolder:=System.StructuredQueryType.Boolean#False)'
    'System.FileName:"*.filekey" AND NOT System.Kind:=System.Kind#Folder'
    'NOT System.FileName:"*.filekey" OR System.Kind:=System.Kind#Folder')
$n = 0
foreach ($when in $whens) {
    $n++
    $key = "HKCU:\Software\Classes\AllFilesystemObjects\shell\Try.$n"
    [void] (New-Item "$key\command" -Force -Value "notepad.exe")
    Set-Item $key "Try $("{0:00}" -f $n)"
    [void] (New-ItemProperty $key "AppliesTo" -Value $when)
}
$shell = New-Object -ComObject Shell.Application
function Show-Items([string] $How) {
    Write-Host "--- $How"
    $has = @{}
    foreach ($item in $shell.NameSpace($folder).Items()) { $has[$item.Name + $(if ($item.IsFolder) { "\" })] = @($item.Verbs() | ForEach-Object Name) }
    $n = 0
    foreach ($when in $whens) {
        $n++
        $on = @($has.Keys | Sort-Object | Where-Object { $has[$_] -contains "Try $("{0:00}" -f $n)" })
        Write-Host "$when  =>  $($on -join ", ")"
    }
}
Show-Items "Windows doesn't know the files"

# A crash's leftover, made up by the installer's test, and a FileKey that finds it.
$settings = "$env:LOCALAPPDATA\FileKey"
$text = Get-Content "$PSScriptRoot\installer.ps1" -Raw
Invoke-Expression ([regex]::Match($text, "(?ms)^function New-Leftover \{.*?^\}").Value)
$setup = Start-Process (Resolve-Path desktop\built\FileKey-Setup.exe).Path "/S" -PassThru
[void] $setup.WaitForExit(120000)
Show-Items "FileKey is installed"
$left = New-Leftover
Get-ChildItem "$settings\Scratch" | ForEach-Object { Write-Host $_.Name; Get-Content $_.FullName | Write-Host }
Write-Host "it's there: $(Test-Path "$left\folder\secret.txt")"
Start-Process "$env:LOCALAPPDATA\Programs\FileKey\FileKey.exe" "--at-login"
Start-Sleep 5
Write-Host "it's still there: $(Test-Path $left)"
Write-Host "records: $(@(Get-ChildItem "$settings\Scratch").Count)"
Get-ChildItem $settings -Recurse | Select-Object FullName | Out-String | Write-Host
Start-Process "$env:LOCALAPPDATA\Programs\FileKey\FileKey.exe" "--quit" -Wait

# What Explorer says of things that are in no folder.
Add-Type @"
using System;
using System.Runtime.InteropServices;
public static class Shell {
    [DllImport("shell32.dll", CharSet = CharSet.Unicode, PreserveSig = false)]
    static extern void SHParseDisplayName(string name, IntPtr context, out IntPtr list, uint ask, out uint told);
    [DllImport("shell32.dll", PreserveSig = false)]
    static extern void SHCreateItemFromIDList(IntPtr list, [MarshalAs(UnmanagedType.LPStruct)] Guid id, [MarshalAs(UnmanagedType.IUnknown)] out object item);
    [ComImport, Guid("43826d1e-e718-42ee-bc55-a1e261c37bfe"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IShellItem {
        void BindToHandler(IntPtr a, ref Guid b, ref Guid c, out IntPtr d);
        void GetParent(out IntPtr a);
        [PreserveSig] int GetDisplayName(uint form, out IntPtr name);
        [PreserveSig] int GetAttributes(uint mask, out uint has);
        void Compare(IntPtr a, uint b, out int c);
    }
    public static string About(string name) {
        IntPtr list; uint told; object made;
        SHParseDisplayName(name, IntPtr.Zero, out list, 0, out told);
        SHCreateItemFromIDList(list, typeof(IShellItem).GUID, out made);
        var item = (IShellItem) made; IntPtr path; uint has;
        int a = item.GetAttributes(0x60000000 | 0x00400000, out has);
        int b = item.GetDisplayName(0x80058000, out path);
        return String.Format("{0}: attributes {1:x} ({2:x}), path {3} ({4:x})", name, has, a, b == 0 ? Marshal.PtrToStringUni(path) : "none", b);
    }
}
"@
foreach ($name in "$folder\a.txt", "$folder\a.zip", "$folder\a.zip\a.txt", "$folder\Old.filekey", "$folder\a.txt.filekey", "::{20D04FE0-3AEA-1069-A2D8-08002B30309D}") {
    try { Write-Host ([Shell]::About($name)) } catch { Write-Host "${name}: $_" }
}
