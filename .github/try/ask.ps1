# One request to Windows' passkey API, in a program of its own with a window, since Windows' window goes over it.
param([string] $Told, [string] $Name, [string] $Do, [int] $Version = 9, [string] $Id = "", [switch] $Enable, [switch] $Extension, [switch] $Eval, [switch] $Salted, [switch] $Rsa)
Add-Type -AssemblyName System.Windows.Forms, System.Drawing
Add-Type -Path "$PSScriptRoot/webauthn.cs"
$text = [Text.StringBuilder]::new()
$form = [System.Windows.Forms.Form]::new()
$form.Text = "Probe"
$form.StartPosition = "CenterScreen"
$form.Show()
[System.Windows.Forms.Application]::DoEvents()
try {
    Add-Type -AssemblyName System.Security.Cryptography.ProtectedData -ErrorAction Ignore
    $sealed = [Security.Cryptography.ProtectedData]::Protect([byte[]] (1..8), $null, "CurrentUser")
    [void] $text.AppendLine("  DPAPI here: $([Security.Cryptography.ProtectedData]::Unprotect($sealed, $null, "CurrentUser") -join ".")")
} catch { [void] $text.AppendLine("  DPAPI here: $_") }
try {
    $old = "$env:PUBLIC\sealed"
    if (Test-Path $old) { [void] $text.AppendLine("  what was sealed before: $([Security.Cryptography.ProtectedData]::Unprotect([IO.File]::ReadAllBytes($old), $null, "CurrentUser") -join ".")") }
} catch { [void] $text.AppendLine("  what was sealed before: $_") }
try {
    $asking = if ($Do -eq "create") { [Hello]::StartCreate($form.Handle, $Name, $Version, $Enable, $Extension, $Eval, ($Rsa ? @(-257) : @(-7, -257)), $text) }
    else { [Hello]::StartSignIn($form.Handle, $Id, $Version, $Salted, $text) }
    while ($asking.IsAlive) { [System.Windows.Forms.Application]::DoEvents(); Start-Sleep -Milliseconds 20 }
} catch { [void] $text.AppendLine("  $_") }
[IO.File]::WriteAllText($Told, $text.ToString())
