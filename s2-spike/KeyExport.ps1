# The export attempts of spike S2 (s2-spike/Test-S2TpmKey.ps1) and the exportable key that proves each attempt works. Windows only.
Set-StrictMode -Version Latest

function New-ExportableControlCertificate {
    # An ephemeral software RSA key that may be exported, with a self-signed certificate. Nothing is stored; Dispose ends it.
    param([Parameter(Mandatory)][int] $KeyLength)
    $p = [System.Security.Cryptography.CngKeyCreationParameters]::new()
    $p.ExportPolicy = [System.Security.Cryptography.CngExportPolicies]::AllowExport -bor [System.Security.Cryptography.CngExportPolicies]::AllowPlaintextExport
    $p.Parameters.Add([System.Security.Cryptography.CngProperty]::new('Length', [BitConverter]::GetBytes($KeyLength), [System.Security.Cryptography.CngPropertyOptions]::None))
    $rsa = [System.Security.Cryptography.RSACng]::new([System.Security.Cryptography.CngKey]::Create([System.Security.Cryptography.CngAlgorithm]::Rsa, $null, $p))
    $request = [System.Security.Cryptography.X509Certificates.CertificateRequest]::new('CN=avd-stamp S2 export control', $rsa, [System.Security.Cryptography.HashAlgorithmName]::SHA256, [System.Security.Cryptography.RSASignaturePadding]::Pkcs1)
    $now = [datetime]::UtcNow
    return $request.CreateSelfSigned($now.AddMinutes(-5), $now.AddDays(1))
}

function Get-KeyExportAttempts {
    # Tries to take the private key out in each way; returns rows @{ name; exported; error (the exception type) }. The bytes are
    # dropped at once and never printed. Callers wrap the result in @().
    param([Parameter(Mandatory)] $Certificate)
    $key = [System.Security.Cryptography.X509Certificates.RSACertificateExtensions]::GetRSAPrivateKey($Certificate)
    $attempts = [ordered]@{
        'PFX export'              = { $null = $Certificate.Export([System.Security.Cryptography.X509Certificates.X509ContentType]::Pfx) }
        'CNG RSA private blob'    = { $null = $key.Key.Export([System.Security.Cryptography.CngKeyBlobFormat]::new('RSAFULLPRIVATEBLOB')) }
        'CNG PKCS#8 private blob' = { $null = $key.Key.Export([System.Security.Cryptography.CngKeyBlobFormat]::Pkcs8PrivateBlob) }
    }
    foreach ($name in $attempts.Keys) {
        $why = ''
        try { & $attempts[$name] } catch { $why = $_.Exception.GetBaseException().GetType().Name }
        [ordered]@{ name = $name; exported = ($why -eq ''); error = $why }
    }
}
