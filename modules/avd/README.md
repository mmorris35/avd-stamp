# avd

Azure Virtual Desktop module (job J5, design v1k sections 1, 5 and 12).

Creates, in one resource group (created or existing, `create_resource_group`): a vnet, one subnet and an NSG with no inbound allow rule; a Personal host pool with Direct assignment, Start VM on Connect and the RDP properties from `data/avd.json` (Entra SSO on; drive, clipboard and printer redirection off); a desktop application group and a workspace; one Trusted Launch Windows 11 Enterprise session host (secure boot and vTPM on, no public IP, size and image from inputs); the AVD agent registration by run command (the registration token is sensitive and never an output); a minimal Log Analytics workspace.

`vm_name` has no default: the root passes `data/avd.json` `session_host.vm_name`, the one source the plan gate for a leftover Entra device also reads; the rehearsal root passes its own name.

`entra_join` (default true) adds the AADLoginForWindows extension with Intune enrolment. The rehearsal root passes the literal `false`: no Entra device object, no licence.

Preconditions refuse by name a region, a VM size or an image that is not on the lists in `data/avd.json` (the lists are data, not literals in `.tf`).

Outputs: the desktop object id (the `ms-avd:connect` resourceid), the host pool id and name, the workspace id, the session host id and name, the Entra-join extension count, the Log Analytics workspace id. Nothing secret. The local administrator password comes from `random_password` and is never an output.

Not in this job (brief J5 check 1): role assignments and the personal scaling-plan schedule.

Offline tests: `tests/avd.tftest.hcl` (mock providers) and `tests/pester/AvdModule.Tests.ps1`.
