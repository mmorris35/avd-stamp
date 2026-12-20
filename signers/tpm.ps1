# TPM signer (design v1k section 14): the machine-bound key in the Microsoft Platform Crypto Provider, created
# non-exportable and UI-protected. Not built until spike S2 passes; until then every method refuses by name.
Set-StrictMode -Version Latest

$refusal = 'refused: TPM signer not yet spiked (S2)'

[pscustomobject]@{
    Name          = 'tpm'
    GetSignerInfo = { throw $refusal }.GetNewClosure()
    NewAssertion  = { throw $refusal }.GetNewClosure()
}
