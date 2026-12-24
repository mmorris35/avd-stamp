# A stand-in for the terraform process (tests/pester/Progress.Tests.ps1): it prints one apply line, waits until the progress
# file named by FAKE_TF_PROGRESS holds that resource's event (or FAKE_TF_WAIT_SECONDS pass), says on standard output which
# of the two happened, then prints an attribute line and a completion line that both carry a planted value, writes one
# line to standard error and exits 3. Synthetic values only; it reads nothing but its two environment entries.
$out = [Console]::Out
$out.WriteLine('module.avd.azurerm_virtual_network.stamp: Creating...'); $out.Flush()
$seen = $false
$until = [DateTime]::UtcNow.AddSeconds([double] $env:FAKE_TF_WAIT_SECONDS)
while ([DateTime]::UtcNow -lt $until -and -not $seen) {
    if (Test-Path -LiteralPath $env:FAKE_TF_PROGRESS) {
        try {
            $fs = [System.IO.File]::Open($env:FAKE_TF_PROGRESS, 'Open', 'Read', 'ReadWrite')
            try { $seen = ([System.IO.StreamReader]::new($fs)).ReadToEnd().Contains('module.avd.azurerm_virtual_network.stamp') } finally { $fs.Dispose() }
        } catch { $seen = $false }
    }
    if (-not $seen) { Start-Sleep -Milliseconds 100 }
}
$out.WriteLine($(if ($seen) { 'FIRST-EVENT-SEEN-BEFORE-THE-END' } else { 'FIRST-EVENT-NOT-SEEN' }))
$out.WriteLine('      + admin_password = "PLANTED-SECRET-7c1e"')
$out.WriteLine('      + description = PLANTED-SECRET-7c1e: Creating...')
$out.WriteLine('PLANTED-SECRET-7c1e: Creating... but not from the start of a line an address could be')
$out.WriteLine('module.avd.azurerm_virtual_network.stamp: Still creating... [00m10s elapsed]')
$out.WriteLine('module.avd.azurerm_virtual_network.stamp: Creation complete after 1m5s [id=/subscriptions/PLANTED-ID-41aa/resourceGroups/rg]')
$out.Write('Apply complete! no line end here')
$out.Flush()
[Console]::Error.WriteLine('Error: planted stderr line')
exit 3
