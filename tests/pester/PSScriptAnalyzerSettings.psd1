@{
    Severity     = @('Error', 'Warning')
    ExcludeRules = @(
        # Write-Host is used only in the test runner's own progress lines, not in the wrapper or lib.
        'PSAvoidUsingWriteHost',
        # The wrapper's confirmations are typed phrases from data (design v1k 3.2, 3.3), not -Confirm/-WhatIf;
        # its New-/Remove-/Start- helpers build in-memory objects or run inside that typed gate.
        'PSUseShouldProcessForStateChangingFunctions',
        # Function nouns follow the design's own words: the values file, prior records, clients, rules.
        'PSUseSingularNouns'
    )
}
