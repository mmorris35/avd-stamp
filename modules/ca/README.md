# ca

Stub for Conditional Access and the custom authentication strength (job J4). The module will create the policy templates in report-only mode, each excluding the emergency-access group as an invariant, plus the pinned multifactor strength. The emergency group id is required and non-empty at plan time, so no policy can be planned without a break-glass exclusion. It creates no resources yet.
