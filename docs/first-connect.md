# The first connection (the live proof)

A stamped desktop was first opened on 2026-12-23. The lines below are not all filled in yet. Until every line below has a result, nothing in the `connect` change counts
as working: the offline tests prove the stamp's own logic, not what the service does. Run it once, in order, and write
**pass** or **fail** and the **exact error text** beside each line. Times go in where a line asks for them.

Run it from a PC that is **not** in the stamp's tenant: one whose Windows sign-in and whose Windows App are signed in
with another organisation's account. That is the case the stamp is built for, and the one most likely to go wrong: the
user name in the link must win over the account the PC is already using.

Before you start:

- An old session can hide a problem. Open the web steps in a **private browser window**, or **sign out first** (of the
  browser profile and of Windows App: its account menu > Sign out) so that nothing is signed in for you silently.
- Every command reads `.stamp/values.json` in this folder. If your values file is somewhere else, add
  `-Values <its path>` to each one.
- Sign in first: `pwsh ./stamp.ps1 signin`. Without it step 1 stops at `operator-not-signed-in`.
- The sign-in rules stay in test mode for this run (do **not** run `stamp enforce`). Once they are enforced, `stamp
  status` says "the sign-in rules block a PC outside this tenant" and `stamp connect` refuses, until the rule that lets
  an outside PC in exists.

| # | Step | Expect | Result (pass / fail, exact error text) |
|---|---|---|---|
| 1 | Delete the device left by the last run. `pwsh ./stamp.ps1 plan` refuses and names it. First check that it is the old desktop and not someone's computer. Clicks: Azure portal > Microsoft Entra ID > Devices > All devices > tick the device with the desktop's name > Delete. Then Intune admin center > Devices > All devices > the same name, if it is there > Delete. | The next plan no longer refuses on the device. It may refuse on `desktop-user-missing`: step 2 fixes that. | |
| 2 | `pwsh ./stamp.ps1 bootstrap`. | (The sign-in before step 1 asked once and did not stop at a subscription list.) Bootstrap says `connect keys found: desktop_user_object_id, desktop_user_upn, avd_service_principal_object_id (values not shown)`, and a line starting `encryption at host:`. Write that line down. | |
| 2a | Only if the line said the feature is not registered yet: wait ten minutes, run bootstrap again. | `encryption at host: the subscription feature reads Registered` (the first time with `Microsoft.Compute registered again`). | |
| 2b | Check that the VM size supports encryption at host (Learn: "Some older VM sizes aren't supported"): (this one line uses your own `az` sign-in, not the stamp's: `az login` first) `az vm list-skus --location <your region> --size Standard_D4as_v5 --query "[0].capabilities[?name=='EncryptionAtHostSupported'].value" --output tsv` | `True`. If it prints `False` or nothing, stop and report: the default size has to change before the desktop is built. | |
| 3 | Turn on Windows Cloud Login (once per tenant). Clicks: Azure portal > Microsoft Entra ID > Devices > Remote connection configuration > Windows Cloud Login > enable > Save. | Saved. | |
| 4 | `pwsh ./stamp.ps1 plan`, then `pwsh ./stamp.ps1 apply`. | The plan says `Remote sign-in: on` and `Disk: encryption at host is on for this desktop`. The list holds three role assignments and `assign_desktop_user`. Apply ends with `0 change(s) not in the plan`. Note how long the `assign_desktop_user` step took. The build can show nothing for many minutes: leave the window open. | |
| 5 | `pwsh ./stamp.ps1 status`, again every minute until it says `ready to connect`. | Power: running. Desktop ready: Available. Assigned: Yours. Device rules: "Not checked yet: the device rules are in test mode". Note the minutes from the end of apply to ready. | |
| 6 | `pwsh ./stamp.ps1 connect` | Windows App opens a Windows desktop, signed in as the desktop user (the operator), **not** as the account this PC uses. Microsoft asks once per new desktop whether to allow the remote connection: answer **Yes**. If it says there is no access or no resource, wait ten minutes (the roles take time to arrive) and try once more. Did it ask for a second factor? **yes / no**. Did it ask for the desktop's password a second time (it should not)? **yes / no**. | |
| 7 | Close the desktop. In the Azure portal: Virtual machines > the desktop > Stop, and wait for "Stopped (deallocated)". Then `pwsh ./stamp.ps1 status` and `pwsh ./stamp.ps1 connect`. | Status still says ready (Power: deallocated). Connect starts the VM by itself and the desktop opens. Note the minutes. | |
| 8 | `pwsh ./stamp.ps1 connect -Web` (in a private window, or signed out first). | The browser opens the Windows App web client on this desktop, with the desktop user's name filled in. Did it ask for a second factor? **yes / no**. | |
| 9 | Only if step 6 failed: before anything else, try the other parameter name. In `data/connect.json`, `launcher.ms_avd.user_parameter`, change `user` to `username`, run `pwsh ./stamp.ps1 connect` again, and put the file back afterwards. (Learn's parameter table says `user`; its example says `username`.) | Say which name worked. | |
| 9a | Only if step 8 landed in the PC's own organisation instead of the stamp's tenant: report it. Learn documents a `?tenant=<tenant id>` part for this address; the stamp does not send it yet. | The exact page or error shown. | |
| 10 | Only when you no longer need the desktop: this removes it. `pwsh ./stamp.ps1 undo`, then `pwsh ./stamp.ps1 verify-clean`, with the desktop having been used. | Undo removes the host pool although a user is assigned to its desktop. verify-clean finds nothing left but what it names as kept (and the device of step 1, again). | |

Two things this run also settles, because Learn does not:

- **A desktop that belongs to someone else.** The stamp never sends `force`. If step 4 is ever run against a session host
  that is assigned to another user, write down what the service answered: the stamp's tests assume it refuses.
- **How long the session host takes to appear.** The assignment waits up to the time in `data/avd.json`
  (`connect_access.session_host.timeout`) for the agent to register the host. Step 4's time says whether that is enough.
