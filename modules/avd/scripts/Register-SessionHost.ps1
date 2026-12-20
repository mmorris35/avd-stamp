# Runs ON the session host through an Azure run command (Windows PowerShell 5.1): installs the AVD agent with
# the registration token, then the agent boot loader. The two download links and the token arrive as run
# command parameters (data/avd.json agent.*; the token is a protected parameter), so this file holds no URL and
# no secret. Source: learn.microsoft.com/azure/virtual-desktop/add-session-hosts-host-pool, command-line tab.
param(
    [Parameter(Mandatory)][string] $AgentUrl,
    [Parameter(Mandatory)][string] $BootloaderUrl,
    [Parameter(Mandatory)][string] $SignerOrganization,
    [Parameter(Mandatory)][string] $RegistrationToken
)
$ErrorActionPreference = 'Stop'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

$work = Join-Path $env:SystemDrive 'avd-agent'
New-Item -ItemType Directory -Path $work -Force | Out-Null
$agentMsi = Join-Path $work 'RDAgent.msi'
$bootloaderMsi = Join-Path $work 'RDAgentBootLoader.msi'
Invoke-WebRequest -Uri $AgentUrl -UseBasicParsing -OutFile $agentMsi
Invoke-WebRequest -Uri $BootloaderUrl -UseBasicParsing -OutFile $bootloaderMsi
Unblock-File -Path $agentMsi
Unblock-File -Path $bootloaderMsi

# Both MSIs must carry a Valid Authenticode signature from the organisation named in data (agent.signer_organization)
# BEFORE the registration token is used: a redirect or a tampered download never receives it.
foreach ($msi in @($agentMsi, $bootloaderMsi)) {
    $sig = Get-AuthenticodeSignature -FilePath $msi
    if ($sig.Status -ne 'Valid') { throw "refused: $(Split-Path -Leaf $msi) signature status is $($sig.Status), not Valid" }
    $subject = [string] $sig.SignerCertificate.Subject
    $org = if ($subject -match '(?:^|,\s*)O=([^,]+)') { $Matches[1].Trim().Trim('"') } else { '' }
    if ($org -cne $SignerOrganization) { throw "refused: $(Split-Path -Leaf $msi) is signed by '$org', not '$SignerOrganization'" }
}

# The token is passed to msiexec only; it is never written to the run command's output.
$agent = Start-Process -FilePath 'msiexec.exe' -ArgumentList @('/i', $agentMsi, '/quiet', '/norestart', "REGISTRATIONTOKEN=$RegistrationToken") -Wait -PassThru
if ($agent.ExitCode -ne 0 -and $agent.ExitCode -ne 3010) { throw "agent install exit code $($agent.ExitCode)" }
$bootloader = Start-Process -FilePath 'msiexec.exe' -ArgumentList @('/i', $bootloaderMsi, '/quiet', '/norestart') -Wait -PassThru
if ($bootloader.ExitCode -ne 0 -and $bootloader.ExitCode -ne 3010) { throw "boot loader install exit code $($bootloader.ExitCode)" }
Write-Output "agent exit $($agent.ExitCode); boot loader exit $($bootloader.ExitCode)"
