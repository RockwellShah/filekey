# Signs FileKey's package with a certificate that's made for it here, so that it can be tried on a computer that's told to trust that:
#   ./tests/sign.ps1 FileKey.msix PUBLISHER CERTIFICATE
# PUBLISHER is what make-package.ps1 was given, and CERTIFICATE is where the certificate goes, for tests/installer.ps1.
param([Parameter(Mandatory)] [string] $Package, [Parameter(Mandatory)] [string] $Publisher, [Parameter(Mandatory)] [string] $Certificate)
$ErrorActionPreference = "Stop"
$processor = if ($env:PROCESSOR_ARCHITECTURE -eq "ARM64") { "arm64" } else { "x64" }
$tools = Get-Item "${env:ProgramFiles(x86)}\Windows Kits\10\bin\10.*\$processor\signtool.exe"
$tool = $tools | Sort-Object { [version] $_.Directory.Parent.Name } | Select-Object -Last 1

$made = New-SelfSignedCertificate -Type Custom -Subject $Publisher -KeyUsage DigitalSignature -CertStoreLocation Cert:\CurrentUser\My `
    -NotAfter (Get-Date).AddDays(30) -TextExtension "2.5.29.37={text}1.3.6.1.5.5.7.3.3", "2.5.29.19={text}" # for signing code only
try {
    Export-Certificate -Cert $made -FilePath $Certificate | Out-Null
    & $tool sign /q /fd SHA256 /sha1 $made.Thumbprint $Package
    if ($LASTEXITCODE) { throw "the package couldn't be signed" }
} finally {
    Remove-Item $made.PSPath -DeleteKey
}
