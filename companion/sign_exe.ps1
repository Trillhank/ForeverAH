# Standard Windows Authenticode Self-Signing Script for ForeverAH_Sync.exe
# NOTE: Self-signed certificates satisfy local Authenticode/SmartScreen checks on PCs
# that trust the cert, but Windows 11 Smart App Control (SAC) requires a publicly
# trusted CA certificate (e.g., Microsoft Trusted Signing or SignPath for open-source).
# For local use with SAC enabled, launch Start_ForeverAH_Sync.vbs (signed pythonw.exe).

param(
    [string]$ExePath = "$PSScriptRoot\dist\ForeverAH_Sync.exe",
    [string]$Subject = "CN=ForeverAH Community"
)

if (-not (Test-Path $ExePath)) {
    Write-Error "Executable not found: $ExePath"
    exit 1
}

$cert = Get-ChildItem Cert:\CurrentUser\My -CodeSigningCert |
    Where-Object { $_.Subject -eq $Subject } |
    Select-Object -First 1

if (-not $cert) {
    Write-Host "Creating self-signed code-signing certificate ($Subject)..."
    $cert = New-SelfSignedCertificate `
        -Type CodeSigningCert `
        -Subject $Subject `
        -CertStoreLocation Cert:\CurrentUser\My `
        -NotAfter (Get-Date).AddYears(3)
}

Write-Host "Signing $ExePath..."
$result = Set-AuthenticodeSignature -FilePath $ExePath -Certificate $cert -TimestampServer "http://timestamp.digicert.com"
$result | Format-List Path, Status, StatusMessage
