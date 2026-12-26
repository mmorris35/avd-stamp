# The secure desktop (the live proof)

The offline tests prove the stamp's own logic. They do not prove what the service does. Run this once, in order, after
the merge, and write **pass** or **fail** and the **exact text** beside each step.

Before you start: sign in with `pwsh ./stamp.ps1 signin`. Every command reads `.stamp/values.json` in this folder; add
`-Values <its path>` if yours is somewhere else. The sign-in rules stay in test mode for this run (do **not** run `stamp
enforce`).

What to know first:

- **At 15 minutes without input the desktop disconnects. It does not show a lock screen. That is not a fault.**
  Learn (Configure single sign-on for Azure Virtual Desktop, "Session lock behavior") says:
  "The default behavior is to disconnect the session when it locks."
  Windows App shows a message with a **Reconnect** button; you sign in again and your windows are as you left them.
- `stamp apply` now ends with a wait for the new desktop to register its device with Microsoft Entra ID (up to 15
  minutes). If it stops there it says `the desktop is there, its policies are not on it yet: run stamp workstation`
  and exits with 2. The desktop works; run `pwsh ./stamp.ps1 workstation` a few minutes later. It is safe to run again.
- The record that the policies are on the desktop is kept on this PC only (`.stamp/state/current.json`), not in the
  state account.
- A stamp made by an earlier version has one compliance policy that still checks BitLocker and the device password. The
  plan shows it as one **delete** and one **create**: the new policy leaves those settings out for this profile (a
  cloud desktop cannot meet them; the reasons are in `data/intune.json`).
- Phones and cameras as storage (`devicestoredirect`) and webcams (`camerastoredirect`) are closed like the clipboard. A desktop
  of an earlier version shows them as "Not as the stamp set it" until the next plan and apply; the change counts for the next
  connection. Two things go around these settings, and the stamp installs neither: Microsoft Teams with its own media path,
  and multimedia redirection. Both need extra programs on the desktop.

| # | Step | Expect | Result (pass / fail, exact text) |
|---|---|---|---|
| 1 | `pwsh ./stamp.ps1 plan`. If it refuses with `encryption-at-host-not-registered`, run `pwsh ./stamp.ps1 bootstrap`, wait ten minutes, run bootstrap again, then plan. Once, check the size: (this one line uses your own `az` sign-in, not the stamp's: `az login` first) `az vm list-skus --location <your region> --size <your vm size> --query "[0].capabilities[?name=='EncryptionAtHostSupported'].value" --output tsv` | Bootstrap is needed only if plan asks for it. The size check prints `True`. If it prints `False` or nothing, stop and report the size. | |
| 2 | Read the plan. | `Disk: encryption at host is on for this desktop`. If the desktop was built without it, the plan says instead that the desktop will be **stopped, changed and started again** and that it stays the same desktop. An earlier stamp also shows the compliance policy as one delete and one create. (The plan has no MFA line yet: it comes with `door-check`.) | |
| 3 | `pwsh ./stamp.ps1 apply`. Type the phrase it asks for. | It ends with `workstation: the desktop is in its group and its policies are on it`. If it ends with `run stamp workstation` instead, wait five minutes and run `pwsh ./stamp.ps1 workstation`. Write down which, and the minutes it waited. | |
| 4 | `pwsh ./stamp.ps1 status`. Read every row. | `Disk`: Encrypted at the host. `Device policies`: On this desktop (5 of 5). `What crosses between the PC and the desktop`: "Closed at the host pool, webcam and microphone too. Only security keys and sound cross". Write down any row that says something else. | |
| 5 | Sign out of Windows App (its account menu > Sign out). Sign in again. | Write down whether it asked for a code or a tap on the phone. (This version does not check it for you: `door-check` will.) | |
| 6 | Open the desktop. On the PC, copy a word; in the desktop, paste it into Notepad. Then in the desktop open File Explorer > This PC, and Settings > Bluetooth & devices > Printers & scanners. | Nothing is pasted. No drive of the PC is listed ("Redirected drives and folders" is absent). No printer of the PC is listed. Phone: do this once BEFORE the build that closes it and once after, or "nothing there" proves nothing, because Windows itself lets such devices in only when a policy allows it. Plug a phone into the PC, unlock it and tap Allow; it shows on the PC. Then look under This PC in the desktop: write down what is there, before and after. After the build it is not there. Webcam: open the Camera app in the desktop, also before and after; after the build it finds no camera. | |
| 7 | In the desktop, touch nothing for 15 minutes. | Windows App shows that the session was disconnected, with **Reconnect**. No lock screen. Reconnect asks you to sign in; your windows are still there. | |
| 8 | Intune admin center (intune.microsoft.com) > Devices > All devices > the desktop's name > Device compliance. It can take some hours; to hurry it, restart the desktop once (Azure portal > Virtual machines > the desktop > Restart). | Write down **Compliant** or **Not compliant**, and for Not compliant open the policy and write down which line fails. Send a photo. Not compliant is a finding, not a failure of this run: nothing blocks on it yet. | |
| 9 | In the desktop, play any sound. If you have a security key, sign in to a site that uses one from the desktop's browser. | The sound plays on the PC. The key's prompt shows on the PC and works. | |
| 10 | Stop the desktop (Azure portal > Virtual machines > the desktop > Stop; wait for "Stopped (deallocated)"). Open it from Windows App. | It starts by itself and connects. Write down the minutes. | |
