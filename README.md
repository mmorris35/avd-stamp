# avd-stamp

> **Status: design, not yet built.** This README describes the agreed design. Nothing here is released code yet. Items marked *(planned)* are agreed but not yet in the reviewed design.

avd-stamp builds, or "stamps", a secure Azure Virtual Desktop (AVD) admin environment into a fresh Microsoft Entra tenant. It is configured to **CMMC Level 2 practices** from day one, using the operator's private mapping. Everything is infrastructure as code, so the whole stamp can be undone on demand.

It never claims a tenant is "compliant" or "certified". The organisation's policies, attestations and assessment decide compliance. avd-stamp produces a configuration *aligned to CMMC Level 2 practices*.

## What it stamps

- **An AVD admin desktop:**
  - a personal host pool with Direct assignment and Start VM on Connect;
  - a Windows 11 Enterprise VM with Trusted Launch, no public IP, Entra joined and Intune enrolled;
  - RDP with Entra single sign-on and every redirection off;
  - a scaling plan that deallocates the VM when idle.
- **Conditional Access:**
  - MFA through a pinned, all-multifactor authentication strength;
  - a compliant device;
  - block legacy authentication and unknown platforms;
  - sign-in frequency;
  - admin portals for admins only;
  - sign-ins only from Autopilot Windows devices and the stamped VM.
- **Intune:**
  - a Windows compliance policy;
  - settings-catalog policies (removable storage, FIPS, screen lock and more);
  - an update ring;
  - Defender onboarding, antivirus and attack surface reduction;
  - the operator's own app, delivered to the VM as a Win32 app.
- **Global Secure Access:** the Microsoft traffic profile and Conditional Access signaling, with a compliant-network control.
- **Audit:** the unified audit log, and Entra logs to Log Analytics with retention.

## Architecture

```mermaid
flowchart LR
    subgraph OP["Operator's Windows machine"]
        UI["Local UI<br/>127.0.0.1, one-time token"]
        W["stamp wrapper<br/>PowerShell 7 + Terraform"]
        TPM[("TPM<br/>non-exportable,<br/>UI-protected key")]
        EP["Local assertion endpoint<br/>(per run)"]
        UI --> W
        W --> EP
        EP -- "sign each assertion" --> TPM
    end

    subgraph ENTRA["Microsoft Entra tenant"]
        APP["Stamp app identity<br/>single-tenant, cert credential"]
        CA["Conditional Access<br/>+ authentication strength"]
        BG["Emergency group<br/>(read-only to Terraform)"]
        INT["Intune<br/>compliance, settings, apps"]
        GSA["Global Secure Access<br/>Microsoft traffic + signaling"]
        DEF["Defender"]
    end

    subgraph SUB["Azure subscription"]
        STATE[("Private state account<br/>Entra auth only,<br/>public access off")]
        subgraph RG["Stamp resource group"]
            HP["AVD host pool<br/>personal, Direct"]
            VM["Windows 11 Enterprise VM<br/>Trusted Launch, no public IP"]
            LAW["Log Analytics"]
        end
    end

    AP["Autopilot Windows devices<br/>(compliant)"]

    EP -- "client assertion<br/>(Terraform providers)" --> APP
    APP --> CA
    APP --> INT
    APP --> GSA
    APP --> HP
    W -- "state" --> STATE
    INT --> VM
    DEF --> VM
    HP --> VM
    VM --> LAW
    CA -. "excludes" .-> BG
    AP -- "Windows App / ms-avd:connect" --> HP
    UI -- "Connect" --> HP
```

The stamp's management calls run as its own app identity. That identity's certificate key lives in the operator machine's TPM and can't be exported. A copy of the installed tool on another machine has no key, so it can't sign in. The operator confirms their presence (Windows Hello or PIN) once per run.

## The run: plan, apply report-only, enforce

```mermaid
sequenceDiagram
    autonumber
    actor O as Operator
    participant S as stamp
    participant F as Freshness gate (planned)
    participant E as Entra / Intune / Azure
    O->>S: stamp plan (writes nothing)
    S->>E: read tenant, licences, emergency group, existing objects
    S-->>O: plan + preconditions (named refusals) + gates
    O->>S: stamp apply (say yes to the plan)
    S->>F: dated security review on file and matching this catalog? (planned)
    F-->>S: OK, or refuse by name
    S->>E: create everything, Conditional Access REPORT-ONLY
    S->>E: read back every object
    S-->>O: read-back OK / MISSING (non-zero on any MISSING)
    O->>S: stamp enforce (type "enforce")
    S->>E: check: operator's sign-in shows no report-only failure,<br/>Autopilot device and VM compliant<br/>(break-glass sign-in test: planned)
    S->>E: switch policies to enforced
    S->>E: read back
    S-->>O: read-back, EXCEPTIONS (n), mode, profile
```

### The gates, enforce, undo and the cycle (J7)

Every rule below is data (`data/gates.json`): the window, the accepted sign-in results, the licence plans, the stages, the cap.

- **Plan-time gates** (`stamp plan`, each a named refusal, `lib/gates/Gates.ps1`): the signed-in tenant id AND subscription id equal the values file; every required licence service plan is on an enabled SKU, plus Entra ID P2 or ID Governance for the break-glass role reads (NB13); the emergency group exists with the data minimum of members; the operator is in the stamp-admin group; no existing object carries a name the stamp would create. `apply`, `undo` and `enforce` run the account guard before the typed confirmation.
- **Security Defaults already off** (a tenant with its own Conditional Access): plan says so, and the first apply asks the operator to type that it was off before the stamp, then records that value; undo leaves it off. With something already stamped and no record, apply still refuses. `cycle.ps1 -Live` reads the setting before it starts and asks for every phrase its steps will need.
- **Enforce** (`stamp enforce`, the tenant check plus the typed phrase, `lib/gates/Enforce.ps1`): the only verb that turns the Conditional Access state flag on, and the only place Security Defaults goes off. Terraform is the only writer of CA state (review B1): the root input `ca_enforced` (from the stamp's current record, `TF_VAR_ca_enforced`) makes `modules/ca` hold every policy enabled or report-only, and the wrapper never PATCHes a policy. Every stamped policy must be report-only; the operator's sign-ins over the data window are read with `Prefer: include-unknown-enum-members` and, for every policy, must exist and hold only `reportOnlySuccess` or `reportOnlyNotApplied` (anything else, including zero sign-ins, refuses by name); each break-glass account must have a sign-in test inside the cadence. Then, in order: the CA stage applied with `ca_enforced=true` and the policies read back enabled (the flag recorded in `current.json`, carried forward by every later `stamp apply`, so a plain re-apply plans no change to CA state; an apply whose record says report-only while a policy reads enabled refuses by name, and one whose record says enforced while the MFA policy does not read enabled refuses by name too, review C1, so a policy set back by hand is never silently re-enabled; the same rule is a precondition in `modules/tenant-singletons`), Intune objects assigned to the device group and read back, Security Defaults off through the singletons module with `allow_change` (its own precondition refuses unless the MFA policy reads enabled, review N1) and read back.
- **Undo** (`lib/undo/Undo.ps1`): the reverse. Before the confirmation it prints what protection remains (Security Defaults as the record will restore it, enabled MFA policies outside the stamp, break-glass accounts); if neither CA MFA nor Security Defaults would remain, the phrase `leave this tenant without MFA` is required. Then the CA stage applied with `ca_enforced=false` (policies back to report-only, read back, the record updated), Security Defaults restored from its record, Intune unassigned, destroy in two stages (identity, then everything with AVD last). Break-glass is never touched. The print repeats after undo from the read-back.
- **verify-clean**: polls the Graph and ARM listings to the data cap (eventually consistent), names the break-glass objects as kept, and never reads an error as empty.
- **Run bundle**: every run writes `<state_dir>/bundles/<run_id>/` with the log and the read-back JSON, scanned for secret shapes.
- **cycle.ps1 -Offline**: plan, apply, readback, undo, verify-clean, re-apply, one refused enforce, a passing enforce, readback, a plain plan + apply after enforce (the policies must stay enabled, Security Defaults off, no CA state write), undo, verify-clean, against the fakes; every step's exit code is asserted.

### The stamp identity's signer, its fence, and what stays closed until proven (J11)

- **Which signer is in use.** `signers/software.ps1` (the Windows software key storage provider, non-exportable; allowed for `personal-research` only) and `signers/tpm.ps1` (the Microsoft Platform Crypto Provider, the TPM; the only signer `customer-enclave` may use). Both carry the same interface; `data/profiles.json` `allowed_signers` is the one rule. The TPM signer creates a NON-EXPORTABLE RSA key (`-KeyExportPolicy NonExportable`, read back as `CngExportPolicies.None`; refuses by name if the key is exportable, in another provider, or not a CNG key) and never falls back to the software signer. The assertion algorithm is the first of the signer's data order the key accepts (`data/signers.json` `<signer>.algorithms`: RS256 first for the TPM, which refused RSA-PSS in S1; PS256 first for software); the header names it and `Test-ClientAssertion` accepts both.
- **Unproven until S2.** `signers/tpm.ps1` stays on `data/live-seam.json` `known_unbuilt` until the operator runs `s2-spike/Test-S2TpmKey.ps1` on the install PC (creates a throwaway TPM key, proves each export attempt works on an exportable control key and FAILS on the TPM key, signs and verifies one assertion, deletes the key; PASS/FAIL per step; no network). UI protection of the key (a PIN per signing, design 14 B3(a)) is decided in data as **deferred** (`data/signers.json` `tpm.ui_protection`; `data/live-seam.json` `deferred`): unattended cycle steps would block on the prompt.
- **The identity location fence** (`lib/identity/Fence.ps1`, rules `data/identity-fence.json`). `stamp bootstrap` reads the licence first: with Microsoft Entra Workload ID Premium it creates one named location from the values file's `allowed_ip_ranges` and one Conditional Access policy targeting exactly the stamp's service principal, every location except the named one, grant block, **report-only**; without the licence it creates nothing and prints `workload-identity CA: NOT AVAILABLE (licence)` (listed in EXCEPTIONS). A fence that exists but differs from data (target, location, ranges, grant, or any condition bootstrap did not write) is a named refusal, never corrected. `stamp bootstrap -EnableFence` is the separate typed step (the phrase `enable the identity location fence`) that switches it on; it refuses from an address outside the ranges, and is run after a sign-in from inside the range is proven. Bootstrap uploads this machine's certificate once and removes nothing: an extra credential on the app is reported (`identity-extra-credential`) for the operator to remove.
- **Fail-closed plan gate** (`data/gates.json` `fail_closed`). `stamp plan` refuses by name (`fail-closed`) for every profile except `personal-research` while any of these stands: the signer the values file names is not allowed for the profile or is listed unbuilt; the fence is not ON (missing, report-only, disabled, no ranges, or NOT AVAILABLE for licence; the typed exception phrase is deferred by name, so no profile talks its way past it); the app or its service principal holds any credential (certificate, secret or federated) beyond this machine's signer certificate. A failed fence read (403) is `fence-unreadable`, never "no fence". `personal-research` proceeds and every run ends with `EXCEPTIONS (n): <codes>`, also in the read-back.
- **Known-unbuilt and deferred are printed every run** by `ci/live-seam.ps1` with reason, detail and what they block; an entry whose file no longer carries a marker fails the check (twin c).

### The operator's own Graph sign-in (J12)

`stamp breakglass` and the identity fence half of `stamp bootstrap` run as the signed-in operator, and the Azure CLI's Graph token cannot carry what they need: its scope set is fixed (`tests/pester/fixtures/live-clients/az-cli-graph-scopes.json`, published, not read from our tenant) and lacks every break-glass scope and every `Policy.*` scope, so both refused `scope-missing` on the first live run. Those two verbs therefore get a browser sign-in of their own (one per run; a run longer than the token's life, about an hour, asks again) (`lib/clients/OperatorSignIn.ps1`, every parameter, text and bound in `data/operator-signin.json`): OAuth 2.0 authorization code with PKCE (S256), the public client **Microsoft Graph Command Line Tools** (Microsoft's own, present in every tenant; no app registration is created, no secret exists; a tenant with its own public client changes one data value), the system browser, `redirect_uri` `http://localhost:<random port>` with no trailing slash, `response_mode=form_post` (required: from 2027-02-23 Microsoft stops accepting the query response for this client), `prompt=select_account`. The listener is a raw loopback socket on 127.0.0.1 and ::1 (no HTTP.sys URL reservation, so no administrator rights on Windows), answers one valid POST and closes; a wrong state, a GET carrying a code, an error answer, an oversized body or no answer within the data timeout each refuse by name with nothing redeemed. The token is accepted only when its `tid` equals the values file's `tenant_id`, its `oid` equals the account behind the current `az login` (a service principal sign-in is refused before the browser opens) and its `appid` equals the data client id, and the id token carries this sign-in's nonce. It lives in memory for the run: no `offline_access`, no refresh token, nothing on disk; the code, the verifier and the tokens never appear in output.

The scopes come from data, chosen by what the verb may do in this run before its first call: break-glass from `data/breakglass.json` `delegated_scopes` (plus `create` with `-Create`), the fence from `data/identity-fence.json` `delegated_scopes` (`Policy.Read.All` to read; `Policy.Read.All` and `Policy.ReadWrite.ConditionalAccess` to create or switch on, the pair Learn's create-policy and create-named-location pages list). `data/live-clients.json` `operator` and `data/bootstrap-client.json` `endpoints` decide who uses it: the OperatorGraph client always; the bootstrap client only under `https://graph.microsoft.com/v1.0/identity/conditionalAccess/` (the longest matching prefix, on the parsed scheme, host and port), everything else staying on the CLI's token with the same arguments as before. The browser opens lazily, on the first call that needs the token; a bootstrap on a tenant without the Workload ID Premium licence never opens it. Before the browser opens the operator is told which verb is asking, the tenant, the permissions, that the page will say "Microsoft Graph Command Line Tools", and **do not tick "Consent on behalf of your organization"**. The consent you give stays in the tenant after the run: any later use of this client by the same person can get the same permissions without a new prompt. To remove it: Entra admin center > Enterprise apps > Microsoft Graph Command Line Tools > Permissions > User consent ([Learn: review and revoke permissions](https://learn.microsoft.com/en-us/entra/identity/enterprise-apps/manage-application-permissions)). `s3-spike/Test-S3OperatorSignIn.ps1 -Values <path>` is the operator's read-only proof on a real tenant: `Policy.Read.All` only, the scope names, the tenant and client checks and the Conditional Access policy count, PASS or FAIL per step.

### The live clients (J8a, J8b)

Behind one seam (`lib/Clients.ps1`), every client has a fake (`tests/pester/fakes/Clients.ps1`, the contract) and a live build, method for method; CI's live-seam check (`ci/live-seam.ps1`) refuses a placeholder in `lib/`, `stamp.ps1` or `cycle.ps1` and proves that `stamp plan` with the fakes unset runs the live seam and refuses at sign-in, never at "not built". Graph, OperatorGraph, Storage, Network and Arm are REST clients ruled by `data/live-clients.json`. Terraform (`lib/clients/Terraform.ps1`, ruled by `data/terraform.json`) runs the pinned CLI (`terraform version -json` must equal the pin) with `-chdir=<repository root>`, `CHECKPOINT_DISABLE=1`, `TF_IN_AUTOMATION=1` and `TF_INPUT=0`: `init` once with the backend names (`state_storage_account`, container `tfstate`, key `avd-stamp.tfstate`, Entra ID auth), then per stage `plan -out=<file>`, `show -json <file>` for the summary, `apply <file>`. The per-run assertion endpoint's URL and token reach Terraform through the child process environment only (`TF_VAR_oidc_request_url` / `TF_VAR_oidc_request_token` for the providers, `ARM_OIDC_REQUEST_URL` / `ARM_OIDC_REQUEST_TOKEN` for the backend), never argv, a second file or the operator's session, and are scrubbed from every logged line. The root inputs (`variables.tf`) are read from the values file as `data/terraform.json` `root_variables` names them (`emergency_group_id`, `vm_device_ids`, `resource_group_name` and the rest); a required one missing refuses by name before any process starts. An optional `terraform_path` names the binary; otherwise `terraform` on PATH.

**Plan summary before the confirmation.** `stamp plan` records, and `stamp apply` prints before it asks for a yes, every Conditional Access policy whose state the apply would change (`will re-enable: <names>` / `will set report-only: <names>`, from `terraform show -json`), so a policy someone set by hand is never changed back silently.

- **cycle.ps1 -Live -Values <path>**: the operator's first live session (L1): plan, apply, readback, undo, verify-clean as separate `stamp.ps1` processes with the live clients. It refuses by name without a values file, with `STAMP_FAKE_CLIENTS` set, or unless the operator types the undo phrase, asked once at the start; the first step with an unexpected exit stops it.

## Undo

```mermaid
sequenceDiagram
    autonumber
    actor O as Operator
    participant S as stamp
    participant E as Entra / Intune / Azure
    O->>S: stamp undo
    S->>E: all policies to REPORT-ONLY, read back
    S->>E: restore recorded prior values (GSA settings, Security Defaults)
    S-->>O: destroy plan + "what protection remains after undo"
    O->>S: type the undo phrase (and the extra one if no MFA would remain)
    S->>E: terraform destroy (only what is in state)
    S->>E: verify-clean: nothing tagged or created by the stamp is left (planned)
    S-->>O: final read-back
    Note over O,E: Later, a separate confirmed step: stamp decommission<br/>removes the stamp's own app identity (undo never deletes<br/>the identity it runs as). Planned: break-glass accounts<br/>the stamp created are removed last.
```

Licences the stamp assigned sit outside state. They're returned only on a typed confirmation per user, so mail never breaks by surprise. *(Planned: accounts the stamp discovered rather than created are never changed or deleted.)*

## Profiles, and modes *(modes planned)*

```mermaid
stateDiagram-v2
    [*] --> ChooseProfile
    ChooseProfile --> CustomerEnclave: profile = customer-enclave
    ChooseProfile --> PersonalResearch: profile = personal-research

    state CustomerEnclave {
        [*] --> NewTenantOnly
        NewTenantOnly --> Stamped
        Stamped --> HandedOver: stamp handover<br/>(customer admins proven first)
    }
    state PersonalResearch {
        [*] --> TempStamped
        TempStamped --> Expired: expires_on passed<br/>(reminder only)
        TempStamped --> Clean: stamp undo + verify-clean
        Expired --> Clean: stamp undo + verify-clean
    }

    state Mode {
        CMMC --> SECURE: planned diff (adds security-only items)
        SECURE --> CMMC: planned diff (removes them)
    }
    Stamped --> Mode
    TempStamped --> Mode
```

- **customer-enclave:** long-lived, and only in a new tenant. Handover moves administration to the customer's own admins and break-glass custodians, and the operator's access is removed only after the customer's admins are proven to sign in.
- **personal-research:** temporary. Destroy when done, with a final check that nothing the stamp created is left. The optional expiry date is a reminder only and never auto-destroys.
- **CMMC mode** applies the CMMC Level 2 aligned catalog. **SECURE mode** adds security-only settings from the pre-run freshness review, for example phishing-resistant MFA once methods are registered. SECURE is configuration only; the documents and the claim stay "aligned to CMMC Level 2 practices".

## Who can connect

```mermaid
flowchart TD
    S["Sign-in attempt"] --> BG{"Emergency group?"}
    BG -- yes --> ALLOW1["Excluded from every stamp policy"]
    BG -- no --> MFA{"Passes the MFA<br/>authentication strength?"}
    MFA -- no --> BLOCK1["Blocked"]
    MFA -- yes --> DEV{"Device?"}
    DEV -- "Autopilot Windows,<br/>compliant" --> ALLOW2["Allowed"]
    DEV -- "the stamped AVD VM" --> ALLOW3["Allowed"]
    DEV -- "operator account<br/>(named exception, listed in EXCEPTIONS)" --> ALLOW4["Allowed on any device,<br/>with phishing-resistant MFA"]
    DEV -- "anything else: other Windows,<br/>macOS, iOS, Android, Linux, unknown" --> BLOCK2["Blocked"]
    APPID["Stamp app identity<br/>(workload, not a user)"] --> LOC{"Workload-identity CA<br/>location fence licensed?"}
    LOC -- yes --> FENCE["Only from the named location"]
    LOC -- no --> EXC["Runs; gap listed in EXCEPTIONS,<br/>enforce needs a typed phrase"]
```

The operator is never excluded from the MFA policies, only from the device-class policies, and must use phishing-resistant MFA. That exception is printed on every read-back. Only the stamp's app identity is bound to the operator's machine; the operator's own user account is not. Nobody else may be excluded except the emergency group: a module check refuses any other exclusion.

## Minimum licences (commercial cloud)

Checked against Microsoft Learn on 2026-12-19. Lines marked *not yet cited* will be confirmed before release.

| Need | Licence |
|---|---|
| AVD with Windows 11 Enterprise, per user | Microsoft 365 Business Premium, E3, E5, A3, A5 or F3; or Windows Enterprise E3/E5; or Windows VDA per user (Learn: AVD licensing) |
| Conditional Access and authentication strengths | Microsoft Entra ID P1 (included in the plans above that carry it) |
| Global Secure Access as used here (Microsoft traffic profile, compliant network) | Entra ID P1. No separate Internet Access licence is needed |
| Intune and Defender | included in Business Premium or E3/E5 *(not yet cited)* |
| Azure | any subscription; pay-as-you-go is fine |
| Break-glass accounts | none (kept unlicensed) |

**Optional:**
- Workload Identities Premium (Microsoft Entra Workload ID), for the location fence on the stamp's app identity (Learn: required to create or modify Conditional Access policies scoped to service principals). Without it `personal-research` still runs and lists the gap in EXCEPTIONS; every other profile is refused at plan until the licence is present and the fence is on.

**SECURE mode adds:**
- Entra ID P2 or ID Governance, for Privileged Identity Management;
- Entra ID P2, for risk-based Conditional Access.

**Note:** Microsoft requires the device a user connects *from* to be licensed for Windows or Microsoft 365. That fits the Autopilot-Windows-only rule above.

## Safety rules

- **Plan first.** `stamp plan` writes nothing. Every verb that changes the tenant first checks that the signed-in tenant is the one in the values file, and prints its domain. Nobody types a domain or an id; bootstrap writes the ids it makes into the values file.
- **Staged enforcement.** Policies are created report-only, and enforced only by a separate `stamp enforce` after sign-in evidence shows the operator won't be locked out.
- **The emergency group** is never managed by the stamp and is excluded from every policy by invariant.
- **Break-glass:** the emergency group is read-only to the stamp, and its accounts and their MFA (hardware OATH) are set up by the operator, outside the stamp's state. *(Planned: discovering or creating break-glass accounts, a software MFA method allowed to start, and a sign-in test required before enforce.)*
- **Private by design:** the operator's mapping, values, exceptions and state never enter this repository. CI refuses state files, non-example tfvars, practice identifiers and private names.
- **Nothing outside state is touched.** A conflicting existing object is a named refusal, and import is never automatic.

## Repository checks

- `ci/neutral_names.py` refuses private names in files, commit messages and pull-request text. The list is hashed, so the names don't appear here.
- `ci/repo_gate.py` refuses Terraform state and plan files, tfvars files other than `example.tfvars.json`, and compliance practice identifiers.
- Each gate has twins (`ci/test_*.py`) that must fail when the gate is removed.

## Status and roadmap

1. Design agreed and reviewed.
2. Spikes first: prove each Terraform provider can authenticate through the TPM-bound identity (write and delete one object per module family), and prove the key can't be exported or used without the operator present.
3. Then modules, one at a time: the wrapper, state bootstrap, identity and AVD; Conditional Access and authentication strength; Intune; GSA, audit and the app slot; the UI.
4. First live test on a cleaned test tenant (apply, enforce, undo, re-apply) before any other tenant.
