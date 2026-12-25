# The look for a new version (stamp new-version): one GET of this repo's latest release, with no token, through the one
# transport (lib/clients/Http.ps1). Rules: data/live-clients.json "releases". Only the tag is read; the release's own text
# never leaves this file. Every answer that is not a 200 with a tag, and no answer at all, is "nothing known" (an empty tag).
# GitHub: https://docs.github.com/en/rest/releases/releases#get-the-latest-release (404 when there is no release).
Set-StrictMode -Version Latest

function Get-LatestReleaseTag {
    # The tag of the latest release as GitHub wrote it, or '' when nothing is known. It is not checked here: the page
    # (lib/ui/Server.ps1 Get-UiNewVersion) takes only a strict version of three numbers from it.
    param([Parameter(Mandatory)] $Client)
    $r = (Get-LiveClientRules).releases
    $url = ([string] $r.latest_url).Replace('{repository}', [string] $r.repository)
    $request = New-LiveRequest -Method 'GET' -Url $url -Headers @{ 'Accept' = [string] $r.accept; ([string] $r.api_version_header) = [string] $r.api_version } -Resource 'none' -What 'the latest release'
    try {
        $response = Send-LiveRequest -Client $Client -Request $request -Expect @($r.nothing_known_statuses | ForEach-Object { [int] $_ })
        if ([int] $response.status -ne 200) { return '' }
        $tag = Get-LiveField (ConvertFrom-LiveJson -Response $response -What $request.what) ([string] $r.tag_field)
        if ($tag -isnot [string]) { return '' }
        return [string] $tag
    } catch {
        $ex = $_.Exception
        while ($null -ne $ex -and -not ($ex -is [StampRefusal]) -and $null -ne $ex.InnerException) { $ex = $ex.InnerException }
        if ($ex -is [StampRefusal]) { return '' }   # no answer, a redirect, throttled, not JSON: nothing known
        throw
    }
}

function New-LiveReleasesClient {
    # The live client, method for method with the fake (tests/pester/fakes/Clients.ps1 releases). It carries no token of
    # ours (resource 'none': the provider is never asked) and never waits to try again.
    param([scriptblock] $Transport)
    $none = [pscustomobject]@{ name = 'none' }
    $none | Add-Member -MemberType ScriptMethod -Name Get -Value { param([string] $Resource) throw (New-Refusal 'token-empty' "refused: the look for a new version sends no token ($Resource)") }
    $client = [pscustomobject]@{ kind = 'live'; name = 'Releases'; Transport = (New-LiveTransportClient -TokenProvider $none -Transport $Transport -Sleeper { param([int] $Seconds) $null = $Seconds }) }
    $client | Add-Member -MemberType ScriptMethod -Name LatestTag -Value { return (Get-LatestReleaseTag -Client $this.Transport) }
    return $client
}

function Invoke-NewVersionLook {
    # stamp new-version: at most one look in data's every_hours, whoever asks and however often. The time is written down
    # BEFORE the question goes out, the tag after the answer: a look that was broken off is still that day's one. Returns
    # whether it asked. The tag is never logged: it is somebody else's text.
    param([Parameter(Mandatory)] $Releases, [Parameter(Mandatory)][string] $StateDir, [datetime] $Now = [datetime]::UtcNow)
    $r = (Get-LiveClientRules).releases
    $last = Read-NewVersionRecord -StateDir $StateDir
    if ($null -ne $last -and $last.looked_utc -le $Now.AddMinutes(5) -and ($Now - $last.looked_utc).TotalHours -lt [double] $r.every_hours) {
        Write-StampLog 'new-version: the last look is less than a day old; GitHub is not asked again'
        return $false
    }
    $path = Join-Path $StateDir ([string] $r.record_file)
    $record = [ordered]@{ looked_utc = $Now.ToUniversalTime().ToString('o'); tag = '' }
    Write-JsonFile -Path $path -Value $record
    $record.tag = [string] $Releases.LatestTag()
    Write-JsonFile -Path "$path.$PID.tmp" -Value $record
    [System.IO.File]::Move("$path.$PID.tmp", $path, $true)
    Write-StampLog "new-version: asked for the latest release; $(if ($record.tag) { 'an answer came' } else { 'nothing is known' })"
    return $true
}
