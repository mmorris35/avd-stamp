# Release checklist

Owner of every line: the repository's owner. How a release is made is in the README ("A release").

Monthly, and before every release:

1. Compare the pinned versions of PowerShell (`data/folder.json` powershell), the .NET runtime (`data/folder.json`
   app.runtime), Terraform (`data/terraform.json`) and the Azure CLI (`data/tools.json`) with their latest patch
   releases. A shipped PowerShell and a shipped runtime mean that their security fixes are ours to ship: a newer patch is
   a new version and new sha256 sums in data, and a new release.
2. WiX 3 gets no more fixes. It runs on the build machine only and nothing of it is in the MSI. Look for new WiX 3
   advisories before each release.

For each release:

3. A person publishes the draft. The workflow makes a draft and nothing more, and nothing else ever publishes.
4. A draft without an attestation isn't published. When the run was red after the draft was made (a file is missing, or
   the attestation is), delete the draft and the tag and make the release again.
5. Before the first draft is published, a person has double-clicked its MSI on a real PC, once as an administrator and
   once as somebody who is none, and has written down what Windows said and whether Stamp was installed. Until then it
   stays a draft.
