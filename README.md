# avd-stamp

> **Status: in development, no release yet.** One desktop runs in a test tenant. It was built on 2026-12-23. On 2026-12-24 its disk was encrypted at the host, its device policies were assigned to it, and it was turned off and on again from the page. The sign-in rules are in report-only mode. [What works today, and what is not built yet](#what-works-today) says which parts you can rely on. Items marked *(planned)* are not built.

avd-stamp builds, or "stamps", a secure Azure Virtual Desktop (AVD) admin environment into a fresh Microsoft Entra tenant. It is configured to **CMMC Level 2 practices** from day one, using the operator's private mapping. Everything is infrastructure as code, so the whole stamp can be undone on demand.

It never claims a tenant is "compliant" or "certified". The organisation's policies, attestations and assessment decide compliance. avd-stamp produces a configuration *aligned to CMMC Level 2 practices*.

## What works today

| Part | State |
|---|---|
| The desktop: network, virtual machine, host pool, your access | built and used in a test tenant |
| Disk encrypted at the host | on, read back from the live machine |
| Device policies: compliance, screen lock, no local administrator account, no Microsoft accounts | assigned to the desktop, 4 of 4 on 2026-12-24; the update rules came after that |
| Clipboard, drives, printers, USB, phones, cameras, webcam and microphone between the PC and the desktop | closed at the host pool; security keys and sound cross on purpose |
| The page: sign in, plan, build, status, stop, start and connect, remove | works on Windows |
| Sign-in rules (Conditional Access) | made in report-only mode; enforcing them would block a PC outside the tenant, because the rule that allows it is not built |
| Undo | plan, apply, undo and the check for leftovers ran live in a test tenant, on a new desktop. Removing one that has been in use has not been tried |
| One program on the desktop, through Intune (`stamp app`) | built, not yet used on a real desktop |
| The stamp's own key in the PC's TPM, renewed and moved with `stamp key` | built and tested offline; not yet run against a tenant or on a PC with a TPM |

**Not built yet:**

- a choice of security features per desktop, from a plain desktop to the CMMC-aligned set, and saving that choice as a file;
- a sign-in rule that lets in only the PC you choose;
- an app with an icon in the Start menu. Today you start the page from PowerShell;
- Global Secure Access, so the CMMC-aligned set is not complete yet;
- everything marked *(planned)* under [What it stamps](#what-it-stamps).

The stamp itself runs on Windows only.

## Every day

You start the page with one line, from the folder you cloned:

```
pwsh -NoProfile -ExecutionPolicy Bypass -File ./ui.ps1 -Values <path to your values file>
```

A window called Stamp opens. Leave the PowerShell window open while you use it.

1. **Start and connect** turns the desktop on, waits until it is ready, and opens it.
2. **Stop** asks once, turns the desktop off and says *Off* when Azure has confirmed it. The charge for the machine ends; [small costs stay](#what-it-costs).
3. Shutting Windows down from inside does **not** end the charge. The page says *Stopped, but still billed*, and Stop ends it.

**Lock your PC when you leave it.** Windows App remembers your account, so whoever uses your unlocked PC can open the desktop without a password.

To look around first, without a tenant: `./ui.ps1 -Offline` shows the same page with made-up data.

## What it costs

When the desktop is mostly off, its disk is the largest part of the bill: as much as about 100 hours of the machine (a Standard_D4as_v5, 0.172 US dollars an hour in westus2, list price of 2026-12-24).

| | While the desktop is on | While it is off |
|---|---|---|
| The virtual machine | by the time it runs | nothing |
| Its disk | yes | yes, the same: 17.92 US dollars a month in westus2, list price of 2026-12-24 for a Premium P10 disk |
| The storage account that holds the stamp's state | very little | very little |
| Data that leaves Azure | by volume | nothing to speak of |
| Log Analytics | by volume; the stamp sends no logs to it yet | the same |

The network, the subnet and the network security group carry no charge of their own. The stamp makes no Azure Firewall, no NAT gateway, no VPN gateway and no public IP address, which are the network parts that cost money by the hour. Licences are separate: see [Minimum licences](#minimum-licences-commercial-cloud).

What you really pay is in the Azure portal: Cost Management > Cost analysis, filtered by the stamp's resource group and the state resource group.

## How it works, in pictures

You run the stamp on your own Windows PC, which does not have to belong to the tenant. The stamp builds a Windows desktop inside the tenant, and you do the tenant's admin work from that desktop.

*These are generic Microsoft screenshots with sample names, not pictures of a stamped tenant. They show where each piece appears.*

**1. Azure: the desktop is built.** You read the plan and type `yes`. The stamp makes the network, the virtual machine and the Azure Virtual Desktop host pool. The first live build took about 14 minutes.

<img src="docs/images/1-azure-deployment.png" width="700" alt="Azure portal: a finished Azure Virtual Desktop deployment">

**2. Entra: the sign-in rules.** The stamp makes Conditional Access policies, such as MFA with a set authentication strength. They start as report-only: they record what they would do and block nobody until you enforce them. **Never enforce them in a tenant where other people have their mail:** the rules cover everybody, and one of them lets people in only from the stamped desktop and approved Windows devices. From then on phones and Macs are blocked too, and the rule that asks for a compliant device doesn't show that beforehand: while it only reports, it leaves them out, so that nobody is asked for a certificate. Today, enforcing them also blocks connecting from a PC outside the tenant. The rule that allows it is not built yet.

<img src="docs/images/2-entra-mfa-rule.png" width="480" alt="Microsoft Entra admin center: a new Conditional Access policy that requires an authentication strength, set to Report-only">

**3. Entra: the desktop is a device in the tenant.** The new machine joins Microsoft Entra, so it shows up in the device list. Your own PC does not have to.

<img src="docs/images/3-entra-devices.png" width="700" alt="Microsoft Entra admin center: the All devices list">

**4. Intune: the device settings.** The stamp makes Intune policies for settings such as the screen lock, and `stamp apply` assigns them to the desktop as its last step. The picture shows how such a policy looks; the stamp does not set screen capture protection yet.

<img src="docs/images/4-intune-settings.png" width="560" alt="Microsoft Intune admin center: a settings catalog profile with screen capture protection">

**5. Connect.** Start and connect on the page, or `stamp connect` in the terminal, turns the desktop on if it is off and opens it in the Windows App, or in your browser if you choose that.

<img src="docs/images/5-windows-app.png" width="700" alt="Windows App in the browser: a desktop with a Connect button">

**6. Sign in.** You sign in with your account in the tenant. The first time, Microsoft asks whether to allow the remote desktop connection.

<img src="docs/images/6-allow-connection.png" width="300" alt="Microsoft sign-in window: Allow remote desktop connection? No or Yes">

**7. You are at a Windows desktop inside the tenant.** The faint QR codes in this picture are Microsoft's optional watermark, which the stamp does not turn on.

<img src="docs/images/7-desktop.png" width="700" alt="A Windows 11 desktop in an Azure Virtual Desktop session window">

Screenshots: Microsoft, from the Microsoft Learn documentation, [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/), resized and one cropped. Sources: [docs/images/SOURCES.md](docs/images/SOURCES.md).

## What it stamps

- **An AVD admin desktop:**
  - a personal host pool with Direct assignment and Start VM on Connect;
  - a Windows 11 Enterprise VM with Trusted Launch, encryption at host, no public IP, Entra joined and Intune enrolled;
  - RDP with Entra single sign-on, and every device redirection named and closed except security keys and sound;
  - a scaling plan that turns the VM off when idle *(planned)*.
- **Conditional Access, in report-only mode:**
  - MFA through a pinned, all-multifactor authentication strength;
  - a compliant device;
  - block legacy authentication, unknown platforms and the device code sign-in (a code typed on another device, often used to trick people);
  - sign-in frequency;
  - MFA for admins on the admin portals, and terms of use if you give one;
  - sign-ins only from Autopilot Windows devices and the stamped VM.
- **Intune:**
  - a Windows compliance policy, and a second one with the oldest Windows version that is let through, with two weeks to update;
  - three settings-catalog policies: screen lock after inactivity, local administrator disabled, Microsoft accounts blocked;
  - more settings, such as removable storage and FIPS, an update ring, Defender onboarding, antivirus and attack surface reduction *(planned)*;
  - the operator's own program on the desktop, as a Win32 app (`stamp app`).
- **Audit:** a Log Analytics workspace. Sending the audit and sign-in logs to it, with retention, is *(planned)*.
- **Global Secure Access:** the Microsoft traffic profile and Conditional Access signaling *(planned)*.

## Architecture

```mermaid
flowchart LR
    subgraph OP["Operator's Windows machine"]
        UI["Local UI<br/>127.0.0.1, one-time token"]
        W["stamp wrapper<br/>PowerShell 7 + Terraform"]
        KEY[("Signing key<br/>in the PC's TPM, or<br/>in the Windows profile")]
        EP["Local assertion endpoint<br/>(per run)"]
        UI --> W
        W --> EP
        EP -- "sign each assertion" --> KEY
    end

    subgraph ENTRA["Microsoft Entra tenant"]
        APP["Stamp app identity<br/>single-tenant, cert credential"]
        CA["Conditional Access<br/>+ authentication strength"]
        BG["Emergency group<br/>(read-only to Terraform)"]
        INT["Intune<br/>compliance, settings, apps"]
        GSA["Global Secure Access, planned<br/>Microsoft traffic + signaling"]
        DEF["Defender, planned"]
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

The stamp's management calls run as its own app identity. A new install makes that identity's key in the PC's TPM (the Microsoft Platform Crypto Provider) and asks for it as not exportable. An install made before has a software key in the operator's Windows profile, marked as not exportable; `stamp key` moves it into the TPM. Where the PC has no TPM, the stamp refuses and says how to choose the software key. A copy of the tool alone has no key, so it can't sign in.

## When a record can't be written or read

The stamp keeps what it has built in `current.json` in the state folder.

- Another program can hold that file (a virus scanner, a sync program). The stamp tries for about half a minute, then ends with `record-not-written` and leaves the whole record beside it. The next verb puts it in place by itself and says so.
- When another run has written a record since, the stamp can't know which is the latest. `stamp apply` and `stamp enforce` refuse `record-unclear` and name the files; the others go on and say it.
- A record that is empty or damaged is never read as "nothing is built". Put a good copy back. Without one, `stamp status`, `stamp stop`, `stamp signout` and `stamp undo` still work; everything else refuses `record-damaged`.
- When another program holds the record so that it can't be read, the stamp waits a few seconds and then ends with `record-held`, `undo` too: try again in a moment.
- A run that waited for its turn, or at a question, while another one ended refuses `record-changed` before it does anything. Start it again.
- `stamp undo` works with a damaged record and with an unclear one. When there is no `current.json` at all, it says where it looked.

## The stamp's own key: `stamp key`

Each computer that runs the stamp has a key of its own, with a certificate on the stamp's app registration. `stamp key` gives this computer a new key in its TPM and a certificate for 360 days. The status card's row "Stamp's own sign-in" shows where the key is and until when; from 14 days before the end it says to run `stamp key`. Both numbers are data (`data/signers.json`, `data/connect.json`).

`stamp key` runs under your own sign-in, not the stamp's, so it also works when the stamp's certificate has ended. You must be allowed to change the stamp's app registration.

**What the TPM holds, and what it doesn't.** The private key is made in the TPM and asked for as not exportable, so a copy of your Windows profile or of the disk does not carry it. That it really can't be taken out has not been tested on a real PC yet (`s2-spike/`). No PIN is asked, so a program running as you on this PC can use the key while you are signed in. The certificate, the values file and the state folder are ordinary files.

**These files belong to this PC:** the values file; its copy `<values file>.bak`, which `stamp key` writes with the same access rights as the values file because it holds the same tenant ids (the access rules, never the owner: a values file made in an elevated window may belong to Administrators, and the copy belongs to you); and the state folder (`state_dir`) with `key.json`, the plan records and the run bundles. None of them holds a key.

### 1. Renew this computer's key, or move it into the TPM

1. `pwsh ./stamp.ps1 signin -Values <path>`
2. `pwsh ./stamp.ps1 key -Values <path>`
3. `pwsh ./stamp.ps1 plan -Values <path>`
4. `pwsh ./stamp.ps1 key -Remove <old thumbprint> -Values <path>`, and type the words it asks for. Step 2 prints this line with the thumbprint filled in.

Step 2 does this, in this order: it makes the key and signs a test with it; it reads the app registration's certificates and sends them back with the new one added, then reads again and checks that none is missing; it gets a token with the new key alone for Microsoft Graph, Azure and Azure Storage, and waits up to 10 minutes while Entra does not know the new certificate yet; only then it writes the new key's name into the values file. It never removes the old key. If it stops at any point, the key that worked before still works: run the same line again and it goes on from where it stopped, with the same new key.

Step 4 is refused until a plan has been made with the new key. It takes the old certificate off the app registration, checks that the new key still signs in, and then deletes the old key from this PC.

When this computer's key is in the TPM already and its certificate is good for more than those 14 days, `stamp key` says so and stops: each further run would make another key and another certificate. To make a new one all the same: `pwsh ./stamp.ps1 key -Renew -Values <path>`, and type the words it asks for.

A word without its hyphen is refused, on every verb, before anything is read: `stamp key list` does nothing, `stamp key -List` lists. After a change, the app registration can answer with the older list for a while; `stamp key` reads again up to 6 times, 10 seconds apart, before it refuses (`data/key.json`).

### 2. A second computer

1. Copy the values file and the state folder (`state_dir`) to the second computer, and put the values file's paths right for it.
2. `pwsh ./stamp.ps1 signin -Values <path>`
3. `pwsh ./stamp.ps1 key -Name <a name for this computer> -Values <path>`
4. `pwsh ./stamp.ps1 plan -Values <path>`

The first computer's key stays and goes on working. The copied values file names the first computer's key, and the copied `key.json` is the first computer's record; neither makes that key this computer's. A certificate counts as this computer's own only when its key is in this PC's store, so `stamp key`, `-List`, `-Remove` and the status card never offer the first computer's certificate as this PC's old key, and the first computer's name can't be given to this one. The name may have letters, digits, spaces, dots, hyphens and underscores, up to 40; without `-Name` the computer's own name is used. `pwsh ./stamp.ps1 key -List -Values <path>` shows every computer, until when its certificate is valid, and which one is this one. A certificate made before `stamp key` existed is shown as "no name". The names are shown on the terminal only: the log, the read-back and the run bundle hold counts.

The run lock is a file on this one PC. With several computers, two of them can stop, start and plan at the same time; only Terraform's own lock holds between PCs.

### 3. A computer that is lost, dead, or has a cleared TPM

A key in a TPM that was cleared, or on a PC that is gone, can't be brought back. Someone who may change the app registration mends it from another PC, or from the same PC after the TPM was cleared:

1. That PC needs a copy of the values file and of the state folder (`state_dir`). Without the state folder the stamp can't plan against what it has built.
2. `pwsh ./stamp.ps1 signin -Values <path>`
3. `pwsh ./stamp.ps1 key -Name <a new name for this computer> -Values <path>`. The lost key's certificate still has the old name until step 5, and two can't have the same one.
4. `pwsh ./stamp.ps1 plan -Values <path>`
5. `pwsh ./stamp.ps1 key -List -Values <path>`, then `pwsh ./stamp.ps1 key -Remove <name or thumbprint> -Values <path>` for the computer that is gone.

`-Remove` never takes off the certificate this computer uses now, and never the last one that is still valid. For another computer's certificate it says that a run going on there would stop and that the computer can't use the stamp any more afterwards, and asks for the typed words.

**Not there yet.** `stamp key` does not check whether Terraform's state is locked by a run on another PC. The state account is closed between runs and is opened by the stamp's own sign-in, which may be the one that has ended, so `stamp key` can't read that lock under your sign-in. It holds this PC's run lock. Don't run it while another PC runs `stamp apply` or `stamp undo`. Signing in with a key in a real TPM, the change to a real app registration, and Entra's delay for a new certificate are tested offline only.

## The run: plan, apply report-only, enforce

```mermaid
sequenceDiagram
    autonumber
    actor O as Operator
    participant S as stamp
    participant F as Settings review
    participant E as Entra / Intune / Azure
    O->>S: stamp plan (writes nothing)
    S->>E: read tenant, licences, emergency group, existing objects
    S-->>O: plan + preconditions (named refusals) + gates
    O->>S: stamp apply (say yes to the plan)
    S->>F: were these settings reviewed, and how long ago?
    F-->>S: OK, ask for the words, or refuse by name
    S->>E: create everything, Conditional Access REPORT-ONLY
    S->>E: read back every object
    S-->>O: read-back OK / MISSING (non-zero on any MISSING)
    O->>S: stamp enforce (type "enforce")
    S->>E: check: the operator's own sign-ins would have passed every rule,<br/>and a recent sign-in of every emergency account
    S->>E: switch policies to enforced
    S->>E: read back
    S-->>O: read-back, mode, profile
```

### The settings review

What the desktop, the sign-in rules, the device rules and the stamp's own rights are built with is looked at setting by setting against the makers' own pages. That review ships with the stamp: `data/settings-review.json` holds its day, what was found for every setting in the eleven data files that hold some, and a fingerprint of each of these files.

- **A changed setting without a review** refuses `stamp apply`, `stamp enforce`, `stamp bootstrap` and `stamp breakglass -Create` by name. `stamp plan` only says it.
- **A review older than 30 days** does not refuse: `stamp apply` and `stamp enforce` ask you to type `build with settings last checked on <day>`. Update Stamp first. If there is no newer version, the delay is on our side and nothing on your desktop is wrong. `stamp bootstrap` and `stamp breakglass -Create` ask nothing and only say it.
- **You changed a setting for your own use.** The licence allows it. Look at the setting yourself, then write an entry into `own-settings-review.json` beside your values file: `{ "entries": [ { "file": "avd", "fingerprint": "...", "day": "2026-12-25", "checked": "what you checked, in your words" } ] }`. The refusal prints the file, its fingerprint and the place. No command writes it. It holds until the next change, and the plan and the run's record then say "reviewed by you, not by the makers of Stamp".
- **After a plan** the settings must stay as they are: `stamp apply` refuses `settings-changed-since-plan`.
- `start`, `stop`, `connect`, `status`, `undo`, `key`, `workstation` and `breakglass` without `-Create` never ask. They have to work always, or build nothing new from the settings. The status card shows when the settings were last checked.

It is a gate against an accident, not against somebody who changes a setting and the review together. What you set in the values file (the compliance overrides, the size, the optional phone sign-in) is outside every review, and so is a value that is fixed in the code.

**What the makers recommend and the stamp does not do today** stands in the same file under `recommended_not_done`, each with its page: Defender for Cloud and endpoint detection, time limits for idle sessions, control of which programs may run, token protection, more protection for the state account, and a way out to the internet of the desktop's own.

### The gates, enforce, undo and the cycle (J7)

Every rule below is data (`data/gates.json`): the window, the accepted sign-in results, the licence plans, the stages, the cap.

- **Plan-time gates** (`stamp plan`, each a named refusal, `lib/gates/Gates.ps1`): the signed-in tenant id AND subscription id equal the values file; every required licence service plan is on an enabled SKU, plus Entra ID P2 or ID Governance for the break-glass role reads (NB13); the emergency group exists with the data minimum of members; the operator is in the stamp-admin group; the stamp's device group holds nothing but the stamped desktop, because everything in it gets the stamp's policies and programs (`apply` looks again); no existing object carries a name the stamp would create. `apply`, `undo` and `enforce` run the account guard before the typed confirmation.
- **The leftover device** (`vm-name-device-exists`): deleting a VM leaves its Entra device object, and a new VM can't join Microsoft Entra while a device has its name. The session host's name has one source, `data/avd.json` `session_host.vm_name`. If no stamp VM with that name is in the resource group and Graph holds a device with that name, plan refuses before anything is made and says what to do: check that it is the old stamp VM and not someone's computer, then delete it in Entra ID > Devices > All devices and its Intune record in the Intune admin center. If the VM exists, the device is its own and the plan goes on. A device read that fails is an error, never "none". The stamp never deletes a device: it holds read permission only (`data/gates.json` `vm_name_device`).
- **Security Defaults already off** (a tenant with its own Conditional Access): plan says so, and the first apply asks the operator to type that it was off before the stamp, then records that value; undo leaves it off. With something already stamped and no record, apply still refuses.
- **Enforce is on hold:** this version refuses it on a real tenant (`enforce-on-hold`), because an `enforce` that stops half way can't be finished by running it again. What it does is described here all the same.
- **Enforce** (`stamp enforce`, the tenant check plus the typed phrase, `lib/gates/Enforce.ps1`): the only verb that turns the Conditional Access state flag on, and the only place Security Defaults goes off. Terraform is the only writer of CA state (review B1): the root input `ca_enforced` (from the stamp's current record, `TF_VAR_ca_enforced`) makes `modules/ca` hold every policy enabled or report-only, and the wrapper never PATCHes a policy. Every stamped policy must be report-only; the operator's sign-ins over the data window are read with `Prefer: include-unknown-enum-members` and, for every policy, must exist and hold only `reportOnlySuccess` or `reportOnlyNotApplied` (anything else, including zero sign-ins, refuses by name); each break-glass account must have a sign-in test inside the cadence. Then, in order: the CA stage applied with `ca_enforced=true` and the policies read back enabled (the flag recorded in `current.json`, carried forward by every later `stamp apply`, so a plain re-apply plans no change to CA state; an apply whose record says report-only while a policy reads enabled refuses by name, and one whose record says enforced while the MFA policy does not read enabled refuses by name too, review C1, so a policy set back by hand is never silently re-enabled; the same rule is a precondition in `modules/tenant-singletons`), Intune objects assigned to the device group and read back, Security Defaults off through the singletons module with `allow_change` (its own precondition refuses unless the MFA policy reads enabled, review N1) and read back.
- **Undo** (`lib/undo/Undo.ps1`): the reverse. Before the confirmation it prints what protection remains (Security Defaults as the record will restore it, enabled MFA policies outside the stamp, break-glass accounts); if Security Defaults was changed since the first build, it says that undo sets it back for everybody in the tenant; if neither CA MFA nor Security Defaults would remain, the phrase `leave this tenant without MFA` is required. Then the CA stage applied with `ca_enforced=false` (policies back to report-only, read back, the record updated), Security Defaults restored from its record, Intune unassigned, destroy in two stages (identity, then everything with AVD last). Break-glass is never touched. The print repeats after undo from the read-back.
- **verify-clean**: polls the Graph and ARM listings to the data cap (eventually consistent), names the break-glass objects as kept, and never reads an error as empty. It also names any Entra device that still carries the session host's name (kept, `leftover_devices`; not counted as left, and the exit code does not change), with what to do before the next stamp.
- **Run bundle**: every run writes `<state_dir>/bundles/<run_id>/` with the log and the read-back JSON, scanned for secret shapes.
- **cycle.ps1 -Offline**: plan, apply, readback, undo, verify-clean, one refused re-plan (the deleted VM's Entra device is still there; the cycle then removes it from the fake tenant, as the operator would), re-apply, one refused enforce, a passing enforce, readback, a plain plan + apply after enforce (the policies must stay enabled, Security Defaults off, no CA state write), undo, verify-clean, against the fakes; every step's exit code is asserted. After every apply the cycle asserts that the read-back counts 0 changes that were not in the plan.

### The live clients (J8a, J8b)

Behind one seam (`lib/Clients.ps1`), every client has a fake (`tests/pester/fakes/Clients.ps1`, the contract) and a live build, method for method; CI's live-seam check (`ci/live-seam.ps1`) refuses a placeholder in `lib/`, `stamp.ps1` or `cycle.ps1` and proves that `stamp plan` with the fakes unset runs the live seam and refuses at sign-in, never at "not built". Graph, OperatorGraph, Storage, Network and Arm are REST clients ruled by `data/live-clients.json`. Terraform (`lib/clients/Terraform.ps1`, ruled by `data/terraform.json`) runs the pinned CLI (`terraform version -json` must equal the pin) with `-chdir=<repository root>`, `CHECKPOINT_DISABLE=1`, `TF_IN_AUTOMATION=1` and `TF_INPUT=0`: `init` once with the backend names (`state_storage_account`, container `tfstate`, key `avd-stamp.tfstate`, Entra ID auth), then per stage `plan -out=<file>`, `show -json <file>` for the summary, `apply <file>`. The per-run assertion endpoint's URL and token reach Terraform through the child process environment only (`TF_VAR_oidc_request_url` / `TF_VAR_oidc_request_token` for the providers, `ARM_OIDC_REQUEST_URL` / `ARM_OIDC_REQUEST_TOKEN` for the backend), never argv, a second file or the operator's session, and are scrubbed from every logged line. The root inputs (`variables.tf`) are read from the values file as `data/terraform.json` `root_variables` names them (`emergency_group_id`, `vm_device_ids`, `resource_group_name` and the rest); a required one missing refuses by name before any process starts. An optional `terraform_path` names the binary; otherwise the one in the stamp's own folder (`stamp tools -Get`), then `terraform` on PATH. Every run gets `TF_DATA_DIR` set to `terraform-data` under the state folder, so Terraform writes its providers and its backend settings there and never a `.terraform` beside `stamp.ps1`.

**The fakes refuse what the service refuses.** `tests/pester/fakes/live-service.json` holds one entry per fact about the live service, each with its source (a Learn page, or the live error text and its date): the strength's description limit, that its combinations can't be patched and come back in another order, that a strength a policy references can't be deleted, that the strength and its policies go in one destroy stage, and that a VM can't join while a device has its name. The fakes take their limits from that file, never from `data/`, so a wrong value in data fails a test instead of moving the fake's limit with it. The fake Terraform answers with addresses against a fake state, not a constant count.

**Plan summary before the confirmation.** `stamp plan` records, and `stamp apply` prints before it asks for a yes, every Conditional Access policy whose state the apply would change (`will re-enable: <names>` / `will set report-only: <names>`, from `terraform show -json`), so a policy someone set by hand is never changed back silently.

**The plan says what changes, never to which value.** Each resource has a line with its address and `create`, `update`, `delete` or `replace`. An update or a replace has a second line with the names of what changes in it, for example `encryption_at_host_enabled`. The values stay out of the log, the plan record and the bundle. The plan also names the version of Stamp that made it and the one that last built the desktop (`stamp_commit`, from the folder's `.git`; a copy without one says that it is not on record).

**The size of the desktop** is `vm_size` in the values file, for example `"vm_size": "Standard_D8as_v5"`; without it, it is the stamp's standard size. The allowed sizes and the standard one are in `data/avd.json`, and any other is refused at the plan. Changing the size of a desktop that exists turns it off, changes it and starts it again if it was running; the plan says so. Nothing on it is lost. If Azure has no room for the new size, the build stops and the desktop stays off: put the old size back into the values file, then press Start and connect (or run `stamp connect`). Another size has another price.

**Nothing is deleted or replaced that the plan did not list.** `stamp apply` makes a new plan for each stage and applies it. If that plan would delete or replace something the plan on record does not list with the same address and action, the stage is refused (`plan-changed`) before anything of it is done: run `stamp plan` again and look at it. A create or an update that was not listed goes on and is named. When the plan on record removes or replaces the desktop or its pool, `stamp apply` asks for a phrase of its own first, because everything saved on the desktop is lost.

**The plan shows what apply will do.** `stamp plan` passes Terraform the same variables `stamp apply` will, built by one function (`Get-StampTerraformVariables`): the recorded Conditional Access flag and, for Security Defaults, the held and the current value. Plan reads the held value (the verified record, or with no record the current value); it never writes a record and never asks for a phrase. Every resource a stage changes is logged on one line: the stage, the Terraform address and the action (create, update, delete, replace), never an attribute value, so no secret can reach the log this way. The plan record keeps the list and `stamp apply` prints it before it asks for a yes; a plan record from before the list says that it holds none. After the apply, every address it changed that the plan did not list is named (`changed but not in the plan`) and counted in the read-back (`changes_not_in_plan`). That is a line and a count, not a refusal: the stage has already run.

## Undo

If a destroy stage fails, undo says so in one line: which stage stopped, that no later stage ran, and that the way on is `stamp undo` again once the cause is fixed. The record of what is stamped is still there.

```mermaid
sequenceDiagram
    autonumber
    actor O as Operator
    participant S as stamp
    participant E as Entra / Intune / Azure
    O->>S: stamp undo
    S->>E: all policies to REPORT-ONLY, read back
    S->>E: restore recorded prior values (Security Defaults)
    S-->>O: destroy plan + "what protection remains after undo"
    O->>S: type the undo phrase (and the extra one if no MFA would remain)
    S->>E: terraform destroy (only what is in state)
    S->>E: verify-clean: nothing tagged or created by the stamp is left
    S-->>O: final read-back
    Note over O,E: Later, a separate confirmed step, planned: stamp decommission<br/>removes the stamp's own app identity (undo never deletes<br/>the identity it runs as). Planned: break-glass accounts<br/>the stamp created are removed last.
```

*(Planned: licences the stamp assigned sit outside state and are returned only on a typed confirmation per user, so mail never breaks by surprise. Accounts the stamp discovered rather than created are never changed or deleted.)*

## Profiles, and modes *(modes planned)*

```mermaid
stateDiagram-v2
    [*] --> ChooseProfile
    ChooseProfile --> CustomerEnclave: profile = customer-enclave
    ChooseProfile --> PersonalResearch: profile = personal-research

    state CustomerEnclave {
        [*] --> NewTenantOnly
        NewTenantOnly --> Stamped
        Stamped --> HandedOver: stamp handover, planned<br/>(customer admins proven first)
    }
    state PersonalResearch {
        [*] --> TempStamped
        TempStamped --> Expired: expires_on passed, planned<br/>(reminder only)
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

- **customer-enclave** *(closed until the location fence is built)*: long-lived, and only in a new tenant. Handover *(planned)* moves administration to the customer's own admins and break-glass custodians, and the operator's access is removed only after the customer's admins are proven to sign in.
- **personal-research:** temporary. Destroy when done, with a final check that nothing the stamp created is left. An optional expiry date, as a reminder that never destroys anything, is *(planned)*.
- **CMMC mode** applies the CMMC Level 2 aligned catalog. **SECURE mode** adds security-only settings, for example phishing-resistant MFA once methods are registered. SECURE is configuration only; the documents and the claim stay "aligned to CMMC Level 2 practices".

## Opening the desktop

`stamp apply` makes the desktop something a person can open: the desktop's user (the signed-in operator, unless the values file names another member user) gets the *Desktop Virtualization User* role on the application group and *Virtual Machine User Login* on the VM, the Azure Virtual Desktop service gets *Desktop Virtualization Power On Contributor* on the resource group (Start VM on Connect), and the user is assigned to the personal desktop once the agent has registered it. No role sits above the resource group, and all three are roles the stamp identity was already allowed to assign. `stamp bootstrap` finds the three values this needs and writes them into the values file; the log names the keys and never the values.

Six verbs go with it:

- **`stamp signin`**: the only place the stamp starts a sign-in. `az login` for the values file's tenant, in the browser, then the values file's subscription, then the same account guard every verb uses. The CLI's output is dropped, because it names accounts. The stamp keeps this sign-in in a folder of its own (`%LOCALAPPDATA%\avd-stamp\azure`, on Linux `~/.local/share/avd-stamp/azure`), so your other work with `az` keeps its sign-in and its default subscription, and a plain `az login` does not sign the stamp in. An `AZURE_CONFIG_DIR` that you set yourself is used instead. A version before this one used the normal folder and left the stamp's subscription as the default there: `az account show` tells, and `az account set --subscription <yours>` puts it back.
- **`stamp signout`** (Sign out on the page): removes the stamp's own Azure sign-in from this PC. Other work with `az` keeps its sign-in. When the desktop still runs, it asks once whether to turn it off too. Windows App keeps its own sign-in, and nothing can end that from outside: open it, click your picture at the top right, then Sign out. Status, start, stop and connect go on working, because they run with the stamp's own key: a sign-out is no lock on the desktop. In a folder you named with `AZURE_CONFIG_DIR` it refuses, because other work may use it.
- **`stamp status`**: reads only (no state account, no firewall change, no write) and writes a read-back with a `card`: Power, Desktop ready, Assigned (`yours`, `someone-else` or `nobody`), Device rules and Remote sign-in. Each row has a value and the time it was read, or `no-evidence` and a reason; a read that failed is never "off". `connect_ready` uses three rows only: Assigned is `yours`, and either the VM runs and the session host reads Available or NeedsAssistance, or the VM is off, starting or stopping (`stamp connect` then starts it, or waits for it, first). The Device rules row is about the desktop, not the PC in front of you, and says "Not checked yet: the device rules are in test mode" until both of the stamp's compliance policies are assigned. A desktop whose Windows is older than the limit has two weeks to update before the row says "Does not meet the device rules"; installing the updates on the desktop and restarting it brings it back. The card holds no user name, domain or id.
- **`stamp connect [-Web]`**: checks `connect_ready`, starts the desktop when it is off and waits until Azure Virtual Desktop says that this start is ready, then opens the desktop on this machine: the Windows App link (`ms-avd:`) where its handler is registered, otherwise, or with `-Web`, the Windows App web client in the default browser. Nothing is embedded and no `.rdp` file is written. The address holds a user name, so it is never logged; the log says which way it opened.
- **`stamp start`**: that same start, and nothing is opened.
- **`stamp stop`**: turns the desktop off so that Azure stops charging for the machine (deallocate). Small costs stay: the disk and a little storage. It asks once and says whether someone has work open there: a disconnected session counts, and sessions that could not be read are said, never taken for "nobody". It ends well only when Azure says the machine is deallocated. A desktop that was shut down from inside Windows is off but still charged for: the card says so, and the same stop ends that without a question.

Stop and start act on the one virtual machine with the stamp's tag (two are refused by name), as the stamp identity, with the Contributor role it already has on the stamp's resource group. Each wait has its own limit and its own refusal in `data/connect.json` (`power`), and a retry never sends a second start to a desktop that runs. Stop, start and the workstation step take the same lock as plan, apply and undo, so none of them overlaps another, whether a terminal or the page started it. Start the desktop before a plan is applied to it or before `stamp undo`: neither has been tried on a desktop that is off.

Single sign-on to the desktop needs Windows Cloud Login turned on for the tenant. The stamp does not set it; `stamp plan` and `stamp status` read it under the operator's sign-in and print the clicks when it is off.

**Encryption at host** is on from the first desktop, when the subscription feature `Microsoft.Compute/EncryptionAtHost` is registered. `stamp bootstrap` registers it under the operator's sign-in (a registration, not a purchase) and waits; if it is not registered in time, bootstrap says so and ends well, and `stamp plan` refuses (`encryption-at-host-not-registered`) until it is: run bootstrap again. No desktop is ever built without it. Once a desktop has it, no plan ever sends "off". The value a plan decided is kept in the plan record, and `stamp apply` passes that one.

The first stamped desktop was opened on 2026-12-23. [docs/first-connect.md](docs/first-connect.md) is the operator's live proof, line by line.

### Giving the desktop to another account

Use the desktop with a daily account that has no admin role, and an admin account only for changes. `stamp move-user -To <user name>`, signed in as the admin, gives an existing desktop to another member of the tenant:

1. It checks that person: a member whose account is on, with a licence for the desktop. An admin role asks for typed words. It also says when Entra's report shows no second factor for that person; the report can be up to 36 hours old, so that alone does not stop the move. It counts text messages and calls too, which the stamp's own sign-in rule does not accept. What can't be read is said, not guessed.
2. It asks once and writes the values file, with the old name kept beside the new one. Nothing has changed in Azure yet.
3. `stamp plan` shows exactly three things: two role assignments are deleted and made again, and the assigned user changes. `stamp apply` does it.

Nobody may be signed in to the desktop, and no programs left open on it: Azure takes the new person only with its `force` parameter, and what that does to an open session is not known. Files of the old account stay on the desktop, in a folder the new one can't open, and the new account starts with an empty desktop. The way back is the same command with the old name. An account that was only renamed in Entra is not handled here: the command sees the same account and does nothing. Not run on a live desktop yet; the assignment itself was rehearsed on 2026-12-24.

## Putting a program on the desktop

`stamp app -Msi <path> -Sha256 <hash>` puts one program on the desktop through Intune, and the same command with a newer MSI updates it in place. `stamp app -Remove` takes it off again, and `stamp app` alone looks. It works for any MSI made for the whole machine; a per-user one is refused, because Intune installs under SYSTEM.

- **What it does.** It compares the file with the sha256 you give, reads name, publisher and version from the MSI, shows them with the group it goes to, and asks once. Then it uploads the file to Intune as a Win32 app and assigns it as required to the stamp's device group, and to nothing else. An update changes content, version and detection rule in one step, so the old version stays in place until the new one is complete.
- **When it is done.** Only when the desktop itself lists that version. The Intune agent looks for new programs about once an hour and after a restart; the stamp offers a restart as a question of its own. The wait can end before the program arrives: then `stamp app` looks again later.
- **Who does it.** The stamp identity, with the Intune and Azure rights it already has. The file is encrypted in memory before the upload; no token of the stamp goes to the upload address.
- **What it leaves alone.** An app without the stamp's mark in its notes, and an app that somebody assigned to anything else: refused by name, never changed.
- `stamp undo` takes these programs out of Intune, so that none lands on the next desktop.

## Watching a run

`stamp <verb> -Progress <file>` appends one JSON object per line to the file while the verb runs: `utc`, `kind`, `id`, `state` (`started`, `working`, `done`, `failed`) and `seconds`.

| kind | id | when |
|---|---|---|
| `stage` | the verb, with `run` (the run id) | the verb starts |
| `stage` | `terraform <step>` | each Terraform step starts, then ends or fails |
| `resource` | the resource address, with `action` (`create`, `update`, `delete`) | Terraform starts a resource, is still working on it, finishes it |
| `confirm` | the NAME of the phrase about to be asked for, never its words | just before the stamp reads a typed line |
| `end` | the verb, with `reason` (the refusal's name) when it was refused | the verb ends |

Terraform's output is read line by line as it comes; the patterns that turn a line into a resource event are in `data/terraform.json`. Only the address, the action and the seconds are taken from a line, so no id and no attribute value reaches the file. A line that matches nothing makes no event. A progress file that cannot be written is one warning in the log and never stops a run. Without the switch nothing changes.

## The page

`ui.ps1 -Values <path>` starts a small server on this PC and opens one page in a window of its own, with no tabs and no address bar: Sign in, Plan, Build, Check, Your desktop, Remove. At the top there is one sentence that says where things stand and one button for the next thing to do.

- **It runs the same verbs.** The page starts `stamp.ps1 <verb>` as a child process and shows what the verb wrote: its progress events, its read-back and its plan record. It calls nothing else and decides nothing: every label, order, state sentence and allowed action is in `data/ui.json`.
- **Build shows where it is.** "12 of 33 done", from the plan's list, with the plain name of the item it is on and how long that item has been running; when several run at once, the one that has run longest. Build is offered only for a plan this window has shown (`stamp apply -ExpectPlan <run id>` refuses `plan-not-shown` otherwise).
- **It never starts** `enforce`, `bootstrap` or `breakglass`. The page says "Sign-in rules: test mode" from the read-back.
- **Typed words stay typed.** Removing asks for its words and the page never fills them in. Only the "yes" of building and of stopping can be sent by a button.
- **A refusal is shown by its name**, with a plain message and what to do next from `data/ui.json`. The stamp's own sentence, which can hold tenant names, is only in the log. "Show the log" is one click away on every screen, under the line "This may show tenant names."
- **Stop, and Start and connect.** Stop turns the desktop off after one question, and without one when Windows was shut down already. While the desktop is off, the Connect button says "Start and connect" and does both, and the page says which step it is waiting for. A run goes on when the page is closed, and what the page shows about the power is always what Azure said at the last read.
- **Your desktop** shows the card from `stamp status`, row by row; policies that are not on the desktop have a button that runs `stamp workstation`; a row the page does not know shows by its own name. The device rules row is about the stamped desktop, not the PC in front of you. The status is read when the screen opens, on Refresh, and every 60 seconds while the screen is in front; for five minutes after a change, or after you come back to the window, every 15 seconds (`stamp status -Timed`: no run bundle, only the newest read-back kept).
- **Who is signed in** stands at the top of every screen: the account and the tenant's name, with a warning when it is not the right tenant. When the desktop belongs to another account, that one is named too. That name goes nowhere else: not into the log, a read-back or a run bundle.
- **Times** on the page and in the terminal are this PC's own. Read-backs, records and run bundles keep UTC, with a Z.
- **Who can talk to it.** It listens on 127.0.0.1 only, on a free port. The address it prints works once and is swapped for a cookie; without the cookie every route answers 403. The `Host` header must be ours and a button must carry our `Origin`, so another website cannot drive it. Nothing is loaded from the internet. The only things the page can send are an action name from the list in `data/ui.json` and a typed line.
- **The window.** The page opens in Microsoft Edge as one window titled "Stamp", in a private session with a folder of its own, so no other account, tab or extension is near it; the folder is deleted at the end. Where Edge is missing, the page opens in the default browser and the one-time address is printed. The PowerShell window has to stay open. Press Enter in it to open the page again: the old one stops working, and a run in progress goes on. Closing the page does not stop a run. There is no button that ends a run, because a killed run leaves the state locked; Ctrl+C in the window during a run warns once first.

`ui.ps1 -Offline` is the same page on made-up data, for showing it or trying it: a banner across the top of every screen says "Practice mode: made-up data. Nothing here touches a tenant", and Connect says what it would open and opens nothing.

- **One page for each state folder.** A second `ui.ps1` on the same `state_dir` is refused by name (`ui-already-running`): the first one holds a file under `state_dir/ui` open for as long as it lives.
- **A new version.** Once a day at most, the page runs `stamp new-version`, which asks GitHub for the tag of this repo's latest release (one GET to api.github.com, with no sign-in; GitHub sees this PC's address) and writes it into the state folder. When the tag is a version of three numbers and higher than `data/version.json`, the page says so, with one button that opens the release page in your browser. Nothing of the answer but those three numbers is shown, nothing is downloaded and nothing updates by itself. `"check_for_new_version": false` in the values file switches the look off. Practice mode never looks.

### A program that owns the page: `ui.ps1 -App`

`ui.ps1 -App -Values <path>` (or `-App -Offline`) is for a program that starts the server as a child and shows the page itself. It opens no window and prints the one-time address. The program talks to it over standard input and output; the words of every line are in `data/ui.json` under `app`.

| The program writes | The server does |
|---|---|
| an empty line | prints a new one-time address (the old page stops working) |
| `close`, and nothing is running | stops, exit code 0 |
| `close`, and a run waits for a person's answer | answers "no" (an empty line, as if nothing was typed), waits for the run's end and stops, exit code 0 |
| `close`, and a sign-in is waiting | ends the sign-in, which changes nothing, and stops, exit code 0 |
| `close`, and something is running | writes one line, `running {...}`, with the sentence and the two button texts to show, and goes on |
| nothing more: standard input ends (the program was closed, crashed or was killed) | finishes the run in progress and never kills it (a sign-in is ended instead), answers every question the run asks with "no" at once, starts nothing new, and stops |

The server writes `front` before an action that opens another program's window (the sign-in, Connect, the download page), `question {...}` with a sentence when a run asks something, `ended {...}` when a run has ended and nothing follows it, and `refused {...}` with the refusal's name when it could not start. After its owner was killed its output leads nowhere; no write to it ends the server or a run. Under `-App` a sign-in that nobody finishes is ended after the time in `data/ui.json` (`actions.signin.limit_seconds`): it writes nothing, so nothing is left behind. Only the run's own PowerShell and the Azure CLI below it are ended (the names in `app.end_with_run`); the browser stays open, with the person's other tabs. No other run is ever ended.

### The programs Stamp needs: `stamp tools`

Stamp needs two programs it does not ship: Terraform and the Azure CLI. `data/tools.json` is the only list: for each its version, its maker's address, the archive's size and sha256, its licence and the program inside.

```
pwsh ./stamp.ps1 tools -Values <path>         # what is there: right, another version, or missing
pwsh ./stamp.ps1 tools -Values <path> -Get    # fetch what is missing
```

| Program | Version | From | Size | Licence |
|---|---|---|---|---|
| Terraform | the one `data/terraform.json` pins (`cli.version`) | releases.hashicorp.com | 34 MB | Business Source License 1.1 |
| Azure CLI | 2.94.1, the ZIP for 64-bit Windows | azcliprod.blob.core.windows.net | 89 MB, 277 MB unpacked | MIT License |

- **What `-Get` does.** One download for each, with no token, through the same transport as every other request (`lib/clients/Http.ps1`): straight to disk, counted, stopped above the size the list names, given up after 60 seconds without a byte (there is no limit on the whole), and no redirect is followed. The archive's size and sha256 are checked before anything is unpacked; a wrong one is refused by name and deleted. An archive with a path that leads out of its folder is refused whole. Then the folder gets its name: `%LocalAppData%\avd-stamp\tools\<name>-<version>`. A download that was broken off leaves nothing: the next try starts clean. No administrator is asked, and PATH is not changed. We hand on nobody else's program: each comes from its maker, under its maker's licence.
- **Which copy is used**, by every verb: the full path the values file names (`terraform_path`; on Windows also `az_path`, the path of `az.cmd`), then the stamp's own folder, then PATH. A Terraform in another version counts as missing, because Stamp runs the pinned version only. An Azure CLI that an administrator installed is found on PATH and is enough, in any version.
- **The page.** When one is missing, the top says so, with what would be fetched, from whom, how large and under which licence, and one button, "Get them". While they are fetched, the line under it says how far it is. In practice mode there is no such line: practice mode needs neither program.
- **Other systems.** The list holds Windows programs for 64-bit Intel or AMD. Anywhere else `stamp tools` says what is there and what is missing, `-Get` refuses (`tools-system`), and the page has no button: install both yourself and put them on PATH.
- **A work PC may block it.** A proxy that answers instead of the maker's site, or no connection at all, is refused by name (`tools-download-blocked`, `tools-no-connection`); so is a rule against programs in a person's own folder (`tools-program-blocked`). Each says the next step: ask your administrator to allow it, or to install the program for you. A program that does not run is taken away again, so that one on PATH is used. Terraform's providers are programs too, and they lie in the state folder (`terraform-data`): a rule against programs in a person's own folder has to allow that folder as well.
- **The Azure CLI's ZIP is a preview.** Microsoft Learn calls the ZIP package a preview; the installer (MSI) is the released form. An Azure CLI installed with the MSI works as well.
- **Not checked.** The files of a fetched program are checked as one archive when they arrive, not at each start. Somebody who can write into your own folder can change them afterwards, as they could change Stamp itself.
- **Updates.** Stamp never updates these programs by itself. A new version of Stamp can name a new version; `stamp tools` then says "another version" or "missing", and `-Get` fetches it beside the old one, which nothing removes.
- **The values file names one that is not there, or in another version.** Then nothing is fetched, and the page says which line to correct or take out.
- **An older copy of Stamp** kept Terraform's files in `.terraform` beside `stamp.ps1`. Nothing uses that folder any more; it can be deleted. The file `.terraform.lock.hcl` beside it has to stay.

### The Windows app (`app/`)

Stamp as a program of its own: one window, no browser and no PowerShell window beside it. It is a small .NET 10 WinForms program with one WebView2. It starts `ui.ps1 -App` hidden, with the PowerShell that lies beside it, and shows the same page. It runs no verb itself and decides nothing about a run: whether something runs, whether the window may close and what the words are, the server answers. Every word the app shows before the server answers is in `data/ui.json` under `shell`.

It is installed with one MSI, by an administrator, for the whole PC; see "The installer" below. The program expects two folders beside `Stamp.exe`: `stamp` (the stamp's own files) and `pwsh` (PowerShell 7). One script lays that folder out whole; see "The folder for the installer" below.

The program alone, from the folder of this repository:

```
cd app
dotnet publish Stamp.csproj -c Release -o <folder>
```

The whole folder, from the folder of this repository too:

```
pwsh ./build/New-StampFolder.ps1 -Out <an empty folder>
```

- **The first start.** With no values file known, a plain window offers "Look around in practice mode" and "I have a values file". Practice mode is `ui.ps1 -App -Offline`: made-up data, no tenant, no Terraform, no Azure CLI. The values file's path is remembered. The menu has "Choose another values file" and, in practice mode, "Leave practice mode"; both are refused while something runs.
- **Closing the window.** With nothing running, the server stops and the app ends. During a run the window asks, in the server's words: keep the window, or close it while the work goes on. Then an icon near the clock says that Stamp is working; a click on it, or starting Stamp again, brings the window back. When the run has ended, the icon says once how it ended, and the app ends a few seconds later; a click on the icon or on that sentence, or starting Stamp again, in that time brings the window back instead. If the server does not answer the close at all, closing the window once more after ten seconds ends the app, and the server finishes by itself.
- **Windows signs out or shuts down during a run.** The app asks Windows to wait and gives the reason; a window that was closed comes back first, because Windows lets only a program with a visible window hold a shutdown back. The app is asked before the server and the run below it (shutdown level `0x3FF`). Windows may still end the run. If you go on anyway, the run is killed, and a killed run can leave the stamp's records locked; nothing more can be done from here. When the run has ended behind a closed window and a sign-out is then cancelled, the app does what it does without one: it says once how the run ended, and ends.
- **The app is ended or crashes during a run.** The server finishes the run by itself and then stops. A Stamp that is started meanwhile says that an earlier one is still working, and goes on when it is done.
- **The server stops by itself.** The window stays and says so, with "Start again" and "Show details". The details are the server's own lines and may show tenant names; they are shown only after that click and are never written to the app's log.
- **The page inside.** WebView2 runs in private mode, in a folder of its own that is deleted at the end. It can only show the server's own address: no other site, no new window, no download, no camera, microphone, location or clipboard. The release build has no developer tools and no context menu. If WebView2 crashes, the app loads the page again and the run goes on. If WebView2 is missing, the window says so and opens Microsoft's download page; if it is there and does not start, the window says that instead, with "Start again".
- **Where it keeps things.** `%LOCALAPPDATA%\avd-stamp\app`: `settings.json` (the values file's path and the window's place), `app.log` (what the app did, in its own fixed words: no name, no address, no line of the server) and WebView2's folder while it runs. `STAMP_APP_DATA` names another folder. The program never writes into its own folder.
- **One for each Windows user.** A second start brings the first window to the front.
- **The title says UNSIGNED** for as long as a copy that was laid out for the installer carries no signature of ours (`build.json` says `signed: false`); the word is in `data/ui.json`. A copy started from a clone has no build file and says nothing.
- **The version.** The menu shows it, the foot of the page shows it with the commit, and every read-back holds both (`stamp_version`, `stamp_commit`). The page and the read-backs ask one function; the menu is there before the server is, so the app reads the same files itself, by the same rule.
- **Where PowerShell refuses scripts that are not signed,** Stamp can't start: its scripts are not signed yet. That is so where an administrator's policy lets signed scripts run only (AllSigned), and also under PowerShell's own default on Windows (RemoteSigned) when Windows has marked the files as coming from the internet, as it does with a ZIP that a browser fetched. The window says that in words and names both causes. It learns it from PowerShell's own words when the server ended before it gave its address; it asks nothing and starts nothing for it.

**Not there yet.** Nothing is signed yet: not the program, not its scripts, not the MSI. First-time setup (`bootstrap`, `breakglass`) and `enforce` are not in the app; they stay typed commands. A relative `state_dir` in a values file is read from the folder a program was started in, and the app starts the server in its own data folder while the verbs run in the program's: under `-App` such a values file is refused (`state-dir-not-full`), and the window says to write the whole path. Plain `ui.ps1` takes it as before. Windows 11, 64-bit Intel or AMD only; on macOS and Linux `ui.ps1` works as before. The Start menu entry carries the page's picture, and so do the window and the icon near the clock; `Stamp.exe` itself has none yet, so Explorer shows Windows' own picture for that file.

### The folder for the installer (`build/New-StampFolder.ps1`)

The installer holds this folder and nothing else. One script lays it out into an empty folder, from a clone of this repository:

| Part | What | From |
|---|---|---|
| the folder itself | the app, published self-contained for 64-bit Windows (never the twin build the tests use), with the .NET runtime `data/folder.json` pins | `dotnet restore`, the fetched packages held against data's sha256 sums, then `dotnet publish --no-restore` of `app/` |
| `pwsh` | PowerShell 7.6.11, the long-term line | Microsoft's portable ZIP from github.com/PowerShell/PowerShell, refused unless its size and sha256 are the ones in `data/folder.json` |
| `stamp` | the stamp's own files: the two scripts, `lib`, `data`, the signers, the page, the Terraform root and its modules, and of `tests/` the four files practice mode loads | this clone's commit, file by file from the list in `data/folder.json` |
| `stamp/build.json` | this copy's version and commit, and `signed`: whether the program carries a signature that the build read back as valid (`false` today: signing is switched off) | written by the script |
| `licences` | the licence of each thing the folder hands on, its list of third-party notices, and `contents.json` | this clone, the ZIP, and the NuGet packages `dotnet publish` restored |

- **The list is data.** `data/folder.json` names the stamp's own files one by one. PowerShell's files are the entries of its ZIP, and the app's are what `dotnet publish` wrote. Nothing else may be there: `tests/folder` holds the finished folder against that both ways, byte for byte, and a file too many fails as a file too few does. The other tests, `ops`, `rehearsal`, `s2-spike`, `ci`, `docs` and `cycle.ps1` are not on the list.
- **It is the commit, not the working folder.** git writes the commit out into a folder of its own, and the app and every file of the stamp are taken from there. So a file git does not know never gets into the program, and on Windows the files have the commit's line ends.
- **Version and commit.** An installed copy has no `.git`. The script writes the version (from `data/version.json`) and the commit of the clone into `build.json`, the one file nothing else writes, and Stamp reads it where there is no `.git`. In a clone `.git` says the commit and `data/version.json` the version, so a `build.json` forgotten in a clone never speaks. The script refuses where there is no clone, and when a file of the clone was changed.
- **What the folder hands on**, each with its licence text in `licences`:

| Name | Version | Licence | Source |
|---|---|---|---|
| avd-stamp | `data/version.json` | PolyForm Free Trial 1.0.0 (`LICENSE.md`) | this repository |
| PowerShell | 7.6.11 | MIT, with its third-party notices | github.com/PowerShell/PowerShell |
| .NET runtime | 10.0.16, pinned in `data/folder.json` | MIT, with its third-party notices | github.com/dotnet/dotnet, as the NuGet package `Microsoft.NETCore.App.Runtime.win-x64` |
| .NET Windows Desktop runtime | the same | MIT; its package holds no list of notices | the NuGet package `Microsoft.WindowsDesktop.App.Runtime.win-x64` |
| Microsoft Edge WebView2 SDK | the one `app/Stamp.csproj` pins | BSD 3-Clause, with its notices | the NuGet package `Microsoft.Web.WebView2` |

  `licences/contents.json` says the same for the folder at hand, with the exact versions and the sha256 of each text. WebView2 itself (the runtime) is part of Windows 11 and is not in the folder; Terraform and the Azure CLI are not in it either (`stamp tools`).
- **Stamp says that it runs.** `stamp.ps1`, `ui.ps1` and `Stamp.exe` hold a named mutex for as long as they live (`Global\` and the upgrade code in `data/folder.json`), so that the installer can refuse to change the program's files while they are in use: a build whose server was killed, a verb in a terminal, a fetch of the tools, another Windows user's Stamp, the app's first window with no server yet, and the window that stays when the server has ended all count. Whoever makes it has every right on it; everybody else may wait on it and no more. Nobody ever waits on it or owns it: only that it is there counts. If Stamp can neither open nor make it, it says why and does not start (`stamp-running-mark`). The app's own mutex (one window for each Windows user) is another one. On macOS and Linux there is none.
- **The program never writes into this folder.** The tests run Stamp from it with the folder read-only for everybody, as a Windows user who is no administrator: practice mode with a whole build, `plan` as far as its refusal without a sign-in, `bootstrap`, `breakglass` and `tools`. Afterwards the folder is byte for byte the same.
- **The .NET runtime is pinned by version and by sha256.** `dotnet publish` alone takes the newest runtime the build machine's SDK knows, so two machines would lay out two folders. The version stands in `data/folder.json` (`app.runtime`) and reaches the build as `RuntimeFrameworkVersion`. Every package that restore fetches beside those of the lock file has a row there with its version and the sha256 of its `.nupkg`: the runtime, the Windows Desktop runtime, the app host, and an ASP.NET runtime pack that restore fetches although nothing of it goes into the folder. The build runs `dotnet restore`, holds the files in NuGet's folder against the rows, and only then runs `dotnet publish --no-restore`. A fetched package without a row is refused (`folder-runtime-no-row`), and so is another sum (`folder-runtime-sha256`) and another version. `Microsoft.Web.WebView2` is held by `app/packages.lock.json` as before.
  One thing is held by version only: an SDK that brings exactly the pinned version of the app host itself fetches no package for it, and then the program's first bytes are that SDK's. The build says so in its output ("not fetched here"). The two packs the compiler reads come with the SDK, in its version; nothing of them goes into the folder.
- **A shipped PowerShell and a shipped runtime mean that their security fixes are ours to ship.** A newer patch is a new version and new sums in `data/folder.json` (`docs/release-checklist.md`).
- **Not tried:** a signature of a real certificate on the program or on the scripts (a test certificate of CI's Windows machine is), a start by double click from Explorer, and a PC whose policy comes from a domain. The folder's tests run on CI's Windows machine only; nothing of the folder is uploaded from there.

### The installer (`build/New-StampInstaller.ps1`)

One MSI, `Stamp-<version>-UNSIGNED.msi`, made around the folder above. An administrator installs it, for everybody on the PC. Using Stamp needs no administrator.

**The first copies are unsigned and are for our own test PCs only.** Neither the MSI nor the program nor its scripts carry a signature yet, and the file's name and the window's title say so. Windows will warn: SmartScreen may hold the file back ("Windows protected your PC"), and the question for an administrator names an unknown publisher. The first copy for anybody else is a signed one.

| | |
|---|---|
| By hand | double-click the file; Windows asks for an administrator. Or `msiexec /i Stamp-<version>-UNSIGNED.msi` from a terminal that runs as administrator |
| Silent | `msiexec /i Stamp-<version>-UNSIGNED.msi /qn /norestart`, as administrator |
| With a log | add `/l*v "%TEMP%\stamp-install.log"` |
| Where | `%ProgramFiles%\Stamp` |
| Start menu | everybody's |
| Remove | Settings, Apps, Installed apps, Stamp, Uninstall; or `msiexec /x Stamp-<version>-UNSIGNED.msi /qn`, as administrator |

- **Never for one person alone.** An install for one person, asked for on the command line (`ALLUSERS=""`, or `ALLUSERS=2 MSIINSTALLPERUSER=1`), is refused in words (`refused: stamp-whole-pc`). Somebody without an administrator's rights gets Windows' own sentence and nothing changes: error 1925 for an install, 1730 for an update or an uninstall.
- **Intune.** Add the MSI as a line-of-business app or wrap it as a Win32 app, with "App install context: Device" (for a Win32 app: install behavior "System"). The install command is the silent line of the table.
- **While Stamp is open, the installer refuses**: install, update, repair and uninstall, silent ones too. Stamp is open when its window is open (also the first window, and the window that says that the server has ended), when a run is still working behind a closed window or after the app has gone, and when anybody on the PC runs a verb in a terminal. The installer never closes Stamp and never asks it to close; Windows' Restart Manager is switched off in the MSI. A person who double-clicked reads the reason in a window. A silent install ends with exit code **1603**, and its log (`/l*v`) holds one line that begins `refused: stamp-running`. A custom action can't return a code of its own, so 1603 it is.
  Intune tries a required app again by itself at a later check-in. For a quicker try, in a Win32 app add return code 1603 with the code type "Retry".
- **A newer version replaces the older one.** An older one over a newer one is refused in words (`refused: stamp-newer-installed`), and so is **the same version again** from another build (`refused: stamp-same-version`: "this version is installed already, remove it first"): Windows would list two copies otherwise. An update that fails half way puts the old version back whole.
- **Uninstall removes the program, and nothing else.** These stay, for the next install or for you to delete:

  | What | Where |
  |---|---|
  | the app's settings and log | `%LocalAppData%\avd-stamp\app` |
  | the fetched tools (Terraform, the Azure CLI) | `%LocalAppData%\avd-stamp\tools` |
  | Stamp's own Azure sign-in | `%LocalAppData%\avd-stamp\azure` |
  | your values file, and its copy `<values file>.bak` | where you keep it |
  | the state folder, with Terraform's own folder `terraform-data` in it | the folder your values file names as `state_dir` |

  Sign out first (`stamp signout`, or the page) if the sign-in should not stay on the PC. Never delete the state folder of a desktop that still stands: without it the stamp can't plan against what it has built.
- **First-time setup from an installed copy.** `bootstrap`, `breakglass` and `enforce` are still typed commands, and a person who installed Stamp has no `pwsh` on PATH. Use the PowerShell that came with Stamp, by its whole path. In a Command Prompt:

  ```
  "%ProgramFiles%\Stamp\pwsh\pwsh.exe" -NoProfile -File "%ProgramFiles%\Stamp\stamp\stamp.ps1" bootstrap -Values "C:\path\to\values.json"
  ```

  `breakglass` and `enforce` go the same way, with the verb's name in place of `bootstrap`. In Windows PowerShell put `&` before the first quote and write `$env:ProgramFiles` for the name between percent signs. Stamp writes nothing into its own folder, so the copy under Program Files needs no administrator for this.
- **Signing is one switch, and it says off.** `data/folder.json` `signing.on` is `false`. The step is in the build already, in two halves: before the folder's plan is made it signs the program, its library and our scripts as the copies in the build's work folder, so the plan and the folder carry the signed bytes; after the MSI is made it signs the MSI, before anybody takes its sha256. Switched on without a certificate, the build fails by name (`signing-no-certificate`). `signed` in `build.json` is never true because the switch is on: the build reads the program's signature back and writes what it found. No service, no key and no secret is named anywhere yet; which ones depends on the certificate, and whoever switches signing on asks the owner first. Tested on CI's Windows machine with a certificate that machine made for itself and trusts alone.
- **How it is made.** `build/New-StampInstaller.ps1 -Layout <file> -Out <folder>`, on Windows, after `build/New-StampFolder.ps1` (the layout file holds that script's last line). The MSI has one file row for each row of the folder's plan, the same list the folder was laid out from: the script holds the folder against that plan first, both ways and byte for byte, and refuses a difference; nothing can switch that off. It is made with WiX 3.14.1, fetched from its makers and refused unless its size and sha256 are the ones in `data/folder.json`; no WiX of the machine is used, no WiX extension, and nothing of WiX is in the MSI. Windows Installer's own checks (the ICEs) all run, and a warning is an error. No file is uploaded anywhere by the build or by CI.
- **The one custom action** is a small DLL of ours (`build/installer/running.c`), compiled where the MSI is made with that machine's own Visual Studio C compiler; its source is in this repository, the DLL is not. It is not elevated. The name it looks for is compiled in from `data/folder.json` and can't be given on a command line. The check itself can be skipped there: `UPGRADINGPRODUCTCODE=x` does it, for an administrator who has to update while somebody else's Stamp holds the mark. Without a compiler the script refuses (`installer-no-compiler`): there is never an MSI without the check. It does not run when an old version is removed inside an update, so a fault in an old check can't block later updates. It does one more thing: when no Stamp runs and nobody set `REINSTALLMODE`, it sets it to `amus`, so that every file of the new version is written whatever its own version number says. Without that, Windows Installer leaves out a file whose version number went down between two versions and then deletes the old one with the old product. (A row in the MSI's Property table would do the same and is a warning of Windows Installer's own checks, ICE40.)
- **Tested on CI's Windows machine** (`tests/installer`): the MSI's tables; `msiexec /a` unpacked and held against the plan; small MSIs from the same script for update, downgrade, the same version twice, a failed update, a Windows user who is no administrator, and every case of "Stamp is open"; and the whole MSI installed for the whole PC, used by a Windows user who is no administrator, and removed. That machine is a Windows Server; its policy against installs by people who are no administrators (`DisableMSI`) is switched off for the test, as it is on Windows 11, so that the refusal seen is Windows Installer's own.
- **Limits.**
  - Between the installer's check and the moment it writes its files, a person can still start Stamp. Windows offers no clean way for a program to learn that an installation of one particular product is running: the mutex `Global\_MSIExecute` says that some installation runs, of anything. So Stamp does not look for it, and this gap stays. A Stamp started in that moment may find files half replaced and end with a fault; start it again when the installer has finished.
  - A click on the Start menu entry lets Windows Installer look whether the program's files are all there, and repair them when one is missing. While Stamp is open that repair is refused like any other.
  - Not tried on a real PC: the double click with Windows' question for an administrator, Windows' warning for an unsigned file, the Start menu entry and its picture, an update while Stamp is open, and Intune.

### A release (`.github/workflows/release.yml`)

There is no release yet. This is how one is made, and by whom.

1. **The owner** goes through `docs/release-checklist.md`, sets the version in `data/version.json` through a pull request, and, when that is merged, pushes the tag `v` and that version on the merged commit.
2. **The workflow**, one job on GitHub's Windows machine, refuses unless the tag is exactly `v` and the version, the version is one Windows Installer can hold, and the tag's commit is on `main`. Then it lays out the folder, makes the MSI, and runs every test of the installer (`tests/folder`, `tests/installer`, `tests/release`); a test that is skipped, inconclusive or not run makes the run red, not only one that fails. It keeps the MSI the tests have used, the list of contents (`Stamp-<version>-contents.json`) and `SHA256SUMS`.
3. Its last two steps: it looks for a release or a draft of that tag, refuses when one is there (nothing is ever written over), and makes a **draft** with the three files; then it asks GitHub for a build attestation of the MSI and the list of contents. If the attestation fails, the run is red and the draft stays without one.
4. **A person** publishes the draft, after the lines of the checklist: a draft without an attestation isn't published, and the first one isn't published before somebody has double-clicked its MSI on a real PC.

- **By hand** (`workflow_dispatch`, from `main` only) the same run stops after the tests: no draft, no attestation. An attestation goes into a public log for ever.
- **Nothing is handed on inside GitHub.** No artifact and no cache ever holds the MSI, the folder or a part of them: the repository is public, and both can be read from outside. That is why it is one job, and so every step of that job could ask for an attestation. The job has three rights and no other (`contents: write`, `id-token: write`, `attestations: write`), the checkout keeps no credentials, the token is given to the one step that makes the draft, every action is named by its commit, and the tag's name reaches the script through the environment.
- **SHA256SUMS shows a damaged file, not a replaced one**: whoever can replace the MSI in a release can replace the sums beside it. The attestation says which workflow run, from which commit, made a file with that sha256 (`gh attestation verify <file> --repo <this repository>`).
- **The first copies are unsigned** (see the installer above): signing is switched off, and the file's name says so.
- **Not seen yet:** a run on a real tag. No tag and no release was made to build this. The decisions (the tag's checks, the draft that is there already, the files and their sums) are one script with tests that run on every pull request, with GitHub's answers scripted; the draft itself, the upload of a file of 120 MB within the transport's 100 seconds, and the attestation were never run.

### What contacts whom

Stamp is several programs, and each makes its own connections. What has a switch is off. This table says what we know and where we know it from; it does not say that nothing else is contacted.

| Program | Contacts | When | Switch | Source |
|---|---|---|---|---|
| Stamp's own code (the app, `ui.ps1`, `stamp.ps1`) | api.github.com: one GET for the tag of the latest release. GitHub sees this PC's address | once a day at most, from the page | off with `"check_for_new_version": false` in the values file; practice mode never looks | `lib/clients/Releases.ps1`, `data/live-clients.json` releases |
| the same | the tenant's own services, for the work itself: login.microsoftonline.com, graph.microsoft.com, management.azure.com, the state account at blob.core.windows.net; and the two services that say this PC's public address | when a verb runs | none: that is the work. The hosts are `data/live-clients.json` | `lib/clients/Http.ps1`, the one transport; `ci/one_transport.py` |
| the same | releases.hashicorp.com and azcliprod.blob.core.windows.net: the two archives | only on "Get them" or `stamp tools -Get` | not asked: nothing is fetched | `data/tools.json` |
| the app itself (`Stamp.exe`, the .NET runtime in it) | nothing by its own code: it has no HTTP client, and the test R1 holds that. The .NET runtime inside a program sends no usage data; that is a matter of the SDK's own commands, which are not in the folder | | | `tests/pester/AppShell.Tests.ps1` R1; learn.microsoft.com/dotnet/core/tools/telemetry |
| PowerShell (`pwsh`, started by the app) | usage data to Microsoft | at its start, and from time to time while it runs | off: `POWERSHELL_TELEMETRY_OPTOUT=1`, set by the app for the server and everything below it | learn.microsoft.com/powershell/module/microsoft.powershell.core/about/about_telemetry; `data/ui.json` shell.server_environment |
| PowerShell | a look for a newer PowerShell | only in a session a person types into, which the server is not | off all the same: `POWERSHELL_UPDATECHECK=Off` | about_update_notifications, same site |
| PowerShell that you start yourself (`pwsh ./stamp.ps1` in a terminal) | both of the above | as you have set it | yours: Stamp sets nothing in your own PowerShell | the same pages |
| WebView2 (the page's window) | crash data to Microsoft | when it crashes | off: `IsCustomCrashReportingEnabled` | learn.microsoft.com/microsoft-edge/webview2/concepts/data-privacy |
| WebView2 | SmartScreen: asks Microsoft about addresses a page visits | on a navigation | off: `IsReputationCheckingRequired = false`; the page has one address, on this PC, and a request elsewhere is answered inside the app | the same page; `app/WebRules.cs` |
| WebView2 | its own updates (it belongs to Windows and updates itself with Edge), and whatever else the runtime sends by itself: optional diagnostic data follows Windows' own setting | at any time | not ours: Windows' settings and your administrator's policies for Microsoft Edge WebView2 | the same page. NOT CHECKED: we have not watched the wire, so what the runtime sends besides is not known to us |
| Azure CLI (`az`, started by the verbs) | the sign-in and token addresses of your tenant | at a sign-in and before each call | none: that is the work | learn.microsoft.com/cli/azure/authenticate-azure-cli-interactively |
| Azure CLI | usage data to Microsoft | each command | off: `AZURE_CORE_COLLECT_TELEMETRY=false`, for every az process Stamp starts | learn.microsoft.com/cli/azure/azure-cli-configuration (`collect_telemetry`); `data/live-clients.json` operator.az_environment |
| Azure CLI | a look for its own updates, extensions it might install | not by the commands Stamp runs, as far as its documentation says | NOT CHECKED on the wire | the same page (`auto-upgrade` is off unless you turn it on) |
| Terraform | checkpoint.hashicorp.com: a look for a newer version and for security notices | each run | off: `CHECKPOINT_DISABLE=1` | developer.hashicorp.com/terraform/cli/commands (disabling Checkpoint); `data/terraform.json` cli.environment |
| Terraform | registry.terraform.io and the providers' release hosts: the providers, checked against `.terraform.lock.hcl` | at `init`, when they are not in the state folder yet | none: that is the work | developer.hashicorp.com/terraform/cli/commands/init |
| Terraform's providers (azurerm, azuread, msgraph and the others in `versions.tf`) | Azure and Graph, for the work itself. Whether a provider sends anything besides is NOT CHECKED | each plan and apply | | the providers' own documentation |
| Windows itself | certificate checks when a signed program starts, and whatever your PC's own protection does with a new program | at a start | not ours | NOT CHECKED |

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
    DEV -- "the PC you chose<br/>(planned)" --> ALLOW4["Allowed, with MFA<br/>(planned)"]
    DEV -- "anything else: other Windows,<br/>macOS, iOS, Android, Linux, unknown" --> BLOCK2["Blocked"]
    APPID["Stamp app identity<br/>(workload, not a user)"] --> LOC{"Workload-identity CA<br/>location fence, planned:<br/>licensed?"}
    LOC -- yes --> FENCE["Only from the named location"]
    LOC -- no --> EXC["Runs, and the gap is named"]
```

This is how it will be once the rules are enforced. Today they are in report-only mode. The compliant-device rule holds for everybody, the operator too, so enforcing it now would lock out a PC that is not in the tenant; the rule that lets in the one PC you chose is *(planned)*. The operator is left out of the two device-class rules only, never of MFA or of the compliant-device rule. Nobody else is excluded except the emergency group: a module check refuses any other exclusion.

## Minimum licences (commercial cloud)

Checked against Microsoft Learn on 2026-12-19. Lines marked *not yet cited* will be confirmed before release.

| Need | Licence |
|---|---|
| AVD with Windows 11 Enterprise, per user | Microsoft 365 Business Premium, E3, E5, A3, A5 or F3; or Windows Enterprise E3/E5; or Windows VDA per user (Learn: AVD licensing) |
| Conditional Access and authentication strengths | Microsoft Entra ID P1 (included in the plans above that carry it) |
| `stamp plan`, in every mode: reading the roles of the emergency accounts | **Microsoft Entra ID P2 or ID Governance.** Without one of them plan refuses |
| Global Secure Access *(planned)* (Microsoft traffic profile, compliant network) | Entra ID P1. No separate Internet Access licence is needed |
| Intune and Defender | included in Business Premium or E3/E5 *(not yet cited)* |
| Azure | any subscription; pay-as-you-go is fine |
| Break-glass accounts | none (kept unlicensed) |

**Optional:**
- Workload Identities Premium, for a location fence on the stamp's app identity *(planned)*.

**SECURE mode adds:**
- Entra ID P2 or ID Governance, for Privileged Identity Management;
- Entra ID P2, for risk-based Conditional Access.

**Note:** Microsoft requires the device a user connects *from* to be licensed for Windows or Microsoft 365. That fits the Autopilot-Windows-only rule above.

## Safety rules

- **Plan first.** `stamp plan` writes nothing. Every verb that changes the tenant first checks that the signed-in tenant is the one in the values file, and prints its domain. Nobody types a domain or an id; bootstrap writes the ids it makes into the values file.
- **Staged enforcement.** Policies are created report-only, and enforced only by a separate `stamp enforce` after sign-in evidence shows the operator won't be locked out.
- **The emergency group** is never managed by the stamp and is excluded from every policy by invariant.
- **Break-glass:** the emergency group is read-only to Terraform. `stamp breakglass` finds the group and its accounts, and with `-Create` adds what is missing, outside the stamp's state. Their MFA (hardware OATH) is set up by the operator. `stamp enforce` refuses when one of them has had no sign-in for 90 days. *(Planned: a software MFA method allowed to start.)*
- **Private by design:** the operator's mapping, values, exceptions and state never enter this repository. CI refuses state files, non-example tfvars, practice identifiers and private names.
- **Nothing outside state is touched.** A conflicting existing object is a named refusal, and import is never automatic.

## Licence

Stamp is under the [PolyForm Free Trial License 1.0.0](LICENSE.md): anybody may try it, and change it for that, for less than 32 days in a row, free of charge. These lines say what that means here, and what the owner allows on top; the licence itself is unchanged.

- **Longer than that, or for a customer:** only with the owner's written permission. Building in a customer's tenant always needs it, also within the 32 days.
- **Taking it down again is always allowed:** you may run `stamp undo` and `stamp verify-clean` at any time, also after the trial.
- **How to ask:** open an issue in this repository. Issues are public, so put no company or tenant details in one. An issue is only a request: permission is always a message from the owner directly, never a comment by somebody else.
- **Not covered:** the pictures in `docs/images` are Microsoft's, under [CC BY 4.0](docs/images/SOURCES.md). Terraform, its providers and the Azure CLI come from their makers under their own licences.

Use a test tenant. Stamp changes the sign-in rules of a whole tenant, and nothing here claims that a tenant is compliant.

## Repository checks

- `ci/neutral_names.py` refuses private names in files, commit messages and pull-request text. The list holds keyed hashes and the key is not in the repository, so the names can't be read or guessed from it. Without the key the check refuses. A pull request from a fork gets no key, so that check fails there: a maintainer reads the change and pushes it to a branch here.
- `ci/repo_gate.py` refuses Terraform state and plan files, tfvars files other than `example.tfvars.json`, and compliance practice identifiers.
- `ci/strength_order.py` plans `modules/authstrength` with the real msgraph provider, no sign-in and no network, against a state that holds the strength's combinations in another order: the module must plan no change, and a copy without its `ignore_changes` line must plan one.
- `ci/staged_moves.ps1` runs the client's stages with real Terraform against a state whose resources moved in the code: the stage must write the new addresses into the state first, change nothing else, and fail without that step.
- `ci/settings_review.ps1` asks how old the settings review is. A daily job goes red from 20 days on (`-For watch`). From 30 days on `stamp apply` asks for a typed phrase before it builds. `-For release` asks the same for a release; no workflow runs it yet.
- `tests/release` holds what the release workflow decides (the tag, the version, the commit that is not on `main`, the draft that is there already, SHA256SUMS) and the workflow file's own rules; the CI job `installer` runs it.
- Each gate has twins (`ci/test_*.py`) that must fail when the gate is removed.

## Status and roadmap

Done:

1. The design, the wrapper, the state account, the stamp's identity, the desktop, the sign-in rules in report-only mode, the device policies, undo and the page.
2. The first live cycle in a test tenant: plan, apply, read back, undo, check for leftovers.
3. The first desktop that is really used, with stop, start and connect.

Next, in this order:

1. The stamp's key in the PC's TPM: built (`stamp key`); the first run against a tenant and on a PC with a TPM is next.
2. A choice of security features per desktop, which can be saved to a file and loaded again.
3. An app with an icon, no PowerShell window.
4. The sign-in rule for one chosen PC, then enforcing the sign-in rules.
5. Global Secure Access, which the CMMC-aligned set needs before it is complete.
6. Documents for a customer, made from the same data: what will be built, which settings they can choose, and what was built.

## The secure desktop: `stamp workstation`

`stamp apply` ends by putting the desktop's device into the stamp's device group and assigning the stamp's Intune
policies to that group. `pwsh ./stamp.ps1 workstation` runs that step alone and is safe to run again. If apply stops in
it, the desktop still works, the log says `the desktop is there, its policies are not on it yet: run stamp workstation`,
and the exit code is 2. Every device redirection is named in `data/avd.json` and read back from the live host pool;
encryption at host is read back from the live virtual machine, and the plan refuses with
`encryption-at-host-not-registered` when the subscription feature is not registered. The operator's live proof, in
clicks: [docs/secure-desktop.md](docs/secure-desktop.md).
