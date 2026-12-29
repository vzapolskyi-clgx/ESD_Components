[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string] $BaseUrl,

    [string] $Sources,

    [string] $Target = 'ESDAPP',

    [switch] $DryRun,

    [System.Management.Automation.PSCredential] $Credential,

    [switch] $ResetCredentials
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0

$site = $null
if (-not [Uri]::TryCreate($BaseUrl, [UriKind]::Absolute, [ref] $site) -or
    $site.Scheme -ne 'https' -or $site.UserInfo -or $site.Query -or
    $site.Fragment -or $site.AbsolutePath.Trim('/') -ne '') {
    throw 'BaseUrl must be an HTTPS Jira site URL without a path, credentials, query, or fragment.'
}
$siteUrl = $site.GetLeftPart([UriPartial]::Authority)

if ($Target -notmatch '^[A-Za-z][A-Za-z0-9_]*$') {
    throw 'Target must be a project key.'
}
$cleanup = -not $PSBoundParameters.ContainsKey('Sources')
$showAllItems = $PSBoundParameters.ContainsKey('Verbose') -and [bool] $PSBoundParameters['Verbose']
if ($cleanup) {
    if (-not $PSBoundParameters.ContainsKey('Target')) {
        throw 'Specify Sources for synchronization or explicitly specify Target for cleanup.'
    }
}
else {
    $sourceKeys = @($Sources.Split(',') | ForEach-Object { $_.Trim() })
    if ($sourceKeys.Count -eq 0 -or @($sourceKeys | Where-Object { $_ -notmatch '^[A-Za-z][A-Za-z0-9_]*$' }).Count -gt 0) {
        throw 'Sources must be a comma-separated list of non-empty project keys.'
    }
    $sourceKeys = @($sourceKeys | Select-Object -Unique)
}

if ($ResetCredentials -and $Credential) {
    throw 'Do not combine -ResetCredentials with -Credential.'
}
if (-not $Credential) {
    if ([Environment]::OSVersion.Platform -ne [PlatformID]::Win32NT) {
        throw 'Saved credentials require Windows user encryption. On other platforms, provide -Credential.'
    }
    if ([string]::IsNullOrWhiteSpace($env:LOCALAPPDATA)) {
        throw 'LOCALAPPDATA is not set; cannot store Jira credentials securely.'
    }
    $credentialDirectory = Join-Path $env:LOCALAPPDATA 'BulkFieldsOps'
    $credentialPath = Join-Path $credentialDirectory 'jira-credential.xml'

    if ($ResetCredentials -and (Test-Path -LiteralPath $credentialPath)) {
        Remove-Item -LiteralPath $credentialPath -Force
        Write-Host 'Removed the saved Jira credential. Enter the replacement when prompted.'
    }
    if (Test-Path -LiteralPath $credentialPath) {
        try {
            $Credential = Import-Clixml -LiteralPath $credentialPath -ErrorAction Stop
        }
        catch {
            throw "Could not decrypt saved Jira credentials at '$credentialPath'. Use -ResetCredentials to replace them. Details: $($_.Exception.Message)"
        }
        if ($Credential -isnot [System.Management.Automation.PSCredential] -or
            [string]::IsNullOrWhiteSpace($Credential.UserName) -or $Credential.Password.Length -eq 0) {
            throw "Saved Jira credentials at '$credentialPath' are invalid. Use -ResetCredentials to replace them."
        }
        Write-Host "Using saved Jira credentials for $($Credential.UserName)."
    }
    else {
        $email = Read-Host 'Atlassian account email'
        $token = Read-Host 'Atlassian API token (input is hidden)' -AsSecureString
        if ([string]::IsNullOrWhiteSpace($email) -or $null -eq $token -or $token.Length -eq 0) {
            throw 'An Atlassian email and API token are required.'
        }
        $Credential = New-Object -TypeName System.Management.Automation.PSCredential -ArgumentList $email, $token
        if ([string]::IsNullOrWhiteSpace($Credential.GetNetworkCredential().Password)) {
            throw 'An Atlassian email and API token are required.'
        }
        New-Item -ItemType Directory -Path $credentialDirectory -Force | Out-Null
        $Credential | Export-Clixml -LiteralPath $credentialPath -ErrorAction Stop
        Write-Host "Saved Jira credentials for $email under your Windows user profile."
    }
}
if (-not $Credential -or [string]::IsNullOrWhiteSpace($Credential.UserName) -or
    [string]::IsNullOrWhiteSpace($Credential.GetNetworkCredential().Password)) {
    throw 'An Atlassian email and API token are required.'
}
$authBytes = [Text.Encoding]::UTF8.GetBytes(('{0}:{1}' -f $Credential.UserName, $Credential.GetNetworkCredential().Password))
$headers = @{
    Authorization = 'Basic ' + [Convert]::ToBase64String($authBytes)
    Accept = 'application/json'
}

function Invoke-Jira {
    param(
        [string] $Method,
        [string] $Path,
        [object] $Body
    )

    $request = @{
        Uri = $siteUrl + $Path
        Method = $Method
        Headers = $headers
        UseBasicParsing = $true
        MaximumRedirection = 0
        ErrorAction = 'Stop'
    }
    if ($null -ne $Body) {
        $request.ContentType = 'application/json; charset=utf-8'
        $request.Body = [Text.Encoding]::UTF8.GetBytes(($Body | ConvertTo-Json -Depth 10 -Compress))
    }
    try {
        $response = Invoke-WebRequest @request
        return $response.Content
    }
    catch {
        throw "Jira $Method $Path failed: $($_.Exception.Message)"
    }
}

function Read-JiraJson {
    param([string] $Path, [string] $ExpectedStart)
    $content = Invoke-Jira -Method GET -Path $Path
    if ([string]::IsNullOrWhiteSpace($content) -or -not $content.TrimStart().StartsWith($ExpectedStart)) {
        throw "Jira returned an unexpected response for $Path."
    }
    return ($content | ConvertFrom-Json)
}

function Get-TargetComponents {
    $components = @{}
    $startAt = 0
    do {
        $path = "/rest/api/3/project/$([Uri]::EscapeDataString($Target))/component?startAt=$startAt&maxResults=50"
        $page = Read-JiraJson -Path $path -ExpectedStart '{'
        if ($null -eq $page.values -or $null -eq $page.isLast -or $page.startAt -ne $startAt) {
            throw "Jira returned an invalid component page at offset $startAt."
        }
        $values = @($page.values)
        foreach ($component in $values) {
            if ([string]::IsNullOrWhiteSpace($component.name) -or [string]::IsNullOrWhiteSpace("$($component.id)")) {
                throw 'Jira returned a component without a name or ID.'
            }
            if ($components.ContainsKey($component.name)) {
                throw "Jira returned duplicate component name '$($component.name)'."
            }
            $components[$component.name] = $component
        }
        if (-not $page.isLast -and $values.Count -eq 0) {
            throw "Jira returned an empty non-final component page at offset $startAt."
        }
        $startAt += $values.Count
    } while (-not $page.isLast)
    return $components
}

function Write-Section {
    param([string] $Title)
    Write-Host ''
    Write-Host "=== ${Title}: ==="
}

function Get-ComponentIssueCount {
    param([string] $Id, [string] $Name)
    $counts = Read-JiraJson -Path "/rest/api/3/component/$Id/relatedIssueCounts" -ExpectedStart '{'
    $issueCount = [long] 0
    if (-not $counts.PSObject.Properties['issueCount'] -or
        -not [long]::TryParse([string] $counts.issueCount, [ref] $issueCount) -or $issueCount -lt 0) {
        throw "Jira returned an invalid issue count for component '$Name'."
    }
    return $issueCount
}

Write-Section 'Run'
if ($DryRun) {
    Write-Host 'Mode: DRY RUN - no changes will be made'
}
else {
    Write-Host 'Mode: LIVE - changes will be applied'
}
if ($cleanup) {
    Write-Host "Operation: Cleanup | Target: $Target"
}
else {
    Write-Host "Sources: $($sourceKeys -join ', ') | Target: $Target"
}

# Verify authentication: several Jira endpoints allow anonymous access.
Write-Host 'Verifying Jira authentication...'
$me = Read-JiraJson -Path '/rest/api/3/myself' -ExpectedStart '{'
if ([string]::IsNullOrWhiteSpace($me.accountId)) {
    throw 'Jira did not return an authenticated account.'
}

if ($cleanup) {
    Write-Host "Reading components from $Target..."
    $components = Get-TargetComponents
    $staleNames = @($components.Keys | Where-Object { $_.EndsWith('zzz', [StringComparison]::OrdinalIgnoreCase) } | Sort-Object)
    $deletions = @()
    $retained = 0
    $deleted = 0
    Write-Section 'Planned cleanup'
    Write-Host 'DELETE permanently removes an unreferenced stale component.'
    if ($staleNames.Count -eq 0) {
        Write-Host '(none)'
    }
    foreach ($name in $staleNames) {
        $id = [Uri]::EscapeDataString([string] $components[$name].id)
        $issueCount = Get-ComponentIssueCount -Id $id -Name $name
        if ($issueCount -gt 0) {
            Write-Host "KEEP    $name ($issueCount related issues)"
            $retained++
        }
        else {
            Write-Host "DELETE  $name"
            $deletions += [pscustomobject]@{ Name = $name; Id = $id }
        }
    }
    if (-not $DryRun -and $deletions.Count -gt 0) {
        Write-Section 'Cleanup results'
        foreach ($deletion in $deletions) {
            $name = $deletion.Name
            $id = $deletion.Id
            $operation = 'CHECK RELATED ISSUES'
            try {
                # Recheck immediately before deleting: issues may have changed since planning.
                $issueCount = Get-ComponentIssueCount -Id $id -Name $name
                if ($issueCount -gt 0) {
                    Write-Host "KEEP    $name ($issueCount related issues; changed since planning)"
                    $retained++
                    continue
                }
                $operation = 'DELETE'
                $null = Invoke-Jira -Method DELETE -Path "/rest/api/3/component/$id"
            }
            catch {
                Write-Section 'Cleanup failed'
                Write-Host "Failed action: $operation $name"
                Write-Host "Completed: $deleted delete | Retained: $retained"
                Write-Host 'Stopped. Completed deletions are not rolled back.'
                throw
            }
            $deleted++
            Write-Host "DELETED $name"
        }
    }
    $summaryTitle = if ($DryRun) { 'Dry-run cleanup summary' } else { 'Cleanup summary' }
    Write-Section $summaryTitle
    Write-Host "Stale components: $($staleNames.Count)"
    Write-Host "Planned: $($deletions.Count) delete"
    if (-not $DryRun) { Write-Host "Completed: $deleted delete" }
    Write-Host "Retained: $retained"
    if ($DryRun) { Write-Host 'No changes made.' } else { Write-Host 'Cleanup completed successfully.' }
    return
}

$desired = @{}
$requestTypes = @()
$workTypes = @{}
$canonicalSources = @{}
$sourceProjects = @()
foreach ($key in $sourceKeys) {
    Write-Host "Reading source project $key..."
    $project = Read-JiraJson -Path "/rest/api/3/project/$([Uri]::EscapeDataString($key))" -ExpectedStart '{'
    if (-not $project.id -or -not $project.key -or $project.key -ne $key -or "$($project.id)" -notmatch '^\d+$' -or
        -not $project.PSObject.Properties['projectTypeKey'] -or [string]::IsNullOrWhiteSpace($project.projectTypeKey)) {
        throw "Jira returned an unexpected project for source '$key'."
    }
    $canonicalSources[[string] $project.key] = $true
    $sourceProjects += $project
}

foreach ($project in $sourceProjects) {
    $canonicalKey = [string] $project.key
    if ($project.projectTypeKey -ne 'service_desk') {
        Write-Host "${canonicalKey}: (not a service project)"
        continue
    }

    Write-Host "Reading request types from $canonicalKey..."
    $serviceDesk = [Uri]::EscapeDataString("projectKey:$canonicalKey")
    $start = 0
    $count = 0
    do {
        $path = "/rest/servicedeskapi/servicedesk/$serviceDesk/requesttype?start=$start&limit=50"
        $page = Read-JiraJson -Path $path -ExpectedStart '{'
        if ($null -eq $page.values -or $page.isLastPage -isnot [bool] -or $page.start -ne $start) {
            throw "Jira returned an invalid request type page for '$canonicalKey' at offset $start."
        }
        $values = @($page.values)
        foreach ($requestType in $values) {
            if ($null -eq $requestType -or [string]::IsNullOrWhiteSpace($requestType.name)) {
                throw "Jira returned a request type without a name for '$canonicalKey'."
            }
            $name = '{0}:{1}' -f $canonicalKey, $requestType.name
            if (-not $requestType.PSObject.Properties['id'] -or [string]::IsNullOrWhiteSpace([string] $requestType.id) -or
                -not $requestType.PSObject.Properties['issueTypeId'] -or [string]::IsNullOrWhiteSpace([string] $requestType.issueTypeId)) {
                throw "Jira returned a request type without an ID or associated work type ID for '$name'."
            }
            if (-not $requestType.PSObject.Properties['groupIds'] -or $requestType.groupIds -isnot [array] -or
                @($requestType.groupIds | Where-Object { [string]::IsNullOrWhiteSpace([string] $_) }).Count -gt 0) {
                throw "Jira returned invalid portal group information for request type '$name'."
            }
            $hidden = $requestType.groupIds.Count -eq 0
            if ($name.EndsWith('zzz', [StringComparison]::OrdinalIgnoreCase)) {
                throw "Customer request type '$name' ends in the reserved stale suffix 'zzz'."
            }
            $requestTypes += [pscustomobject]@{
                Id = [string] $requestType.id
                Name = $name
                ProjectKey = $canonicalKey
                WorkTypeId = [string] $requestType.issueTypeId
                WorkTypeKey = '{0}:{1}' -f $canonicalKey, $requestType.issueTypeId
                Hidden = $hidden
            }
        }
        if (-not $page.isLastPage -and $values.Count -eq 0) {
            throw "Jira returned an empty non-final request type page for '$canonicalKey' at offset $start."
        }
        $start += $values.Count
        $count += $values.Count
    } while (-not $page.isLastPage)
    if ($count -eq 0) {
        Write-Host "${canonicalKey}: (no accessible customer request types)"
    }
}

foreach ($project in $sourceProjects) {
    $canonicalKey = [string] $project.key
    Write-Host "Reading work types from $canonicalKey..."
    $types = @(Read-JiraJson -Path "/rest/api/3/issuetype/project?projectId=$($project.id)" -ExpectedStart '[')
    foreach ($type in $types) {
        if ($null -eq $type -or [string]::IsNullOrWhiteSpace($type.name) -or
            -not $type.PSObject.Properties['id'] -or [string]::IsNullOrWhiteSpace([string] $type.id)) {
            throw "Source '$canonicalKey' returned a work type without a name or ID."
        }
        $workTypeKey = '{0}:{1}' -f $canonicalKey, $type.id
        if ($workTypes.ContainsKey($workTypeKey)) {
            throw "Source '$canonicalKey' returned duplicate work type ID '$($type.id)'."
        }
        $workTypes[$workTypeKey] = $type
    }
}

$eligibleRequestTypes = @()
$excludedRequestTypes = @()
foreach ($requestType in @($requestTypes | Sort-Object Name, Id)) {
    $name = $requestType.Name
    $reasons = @()
    $workTypeName = '(not found)'
    if ($requestType.Hidden) { $reasons += 'Hidden from portal' }
    if ($workTypes.ContainsKey($requestType.WorkTypeKey)) {
        $workType = $workTypes[$requestType.WorkTypeKey]
        $workTypeName = [string] $workType.name
        if ($workType.name -eq 'ESD: Non-Submittable') {
            $reasons += 'Associated work type is ESD: Non-Submittable'
        }
        elseif (-not ("$($requestType.ProjectKey):" + $workType.name).StartsWith($name, [StringComparison]::OrdinalIgnoreCase)) {
            $reasons += "Associated work type '$workTypeName' does not start with the request-type name"
        }
    }
    else {
        $reasons += "Associated work type ID '$($requestType.WorkTypeId)' is absent from fetched project work types"
    }
    if ($showAllItems) {
        Write-Verbose "$name [$($requestType.Id)] -> $workTypeName [$($requestType.WorkTypeId)] | Hidden: $($requestType.Hidden)"
    }
    if ($reasons.Count -eq 0) {
        $eligibleRequestTypes += $requestType
        $desired[$name] = $true
    }
    else {
        $excludedRequestTypes += [pscustomobject]@{ Name = $name; Id = $requestType.Id; Reasons = $reasons }
    }
}

if ($showAllItems) {
    Write-Section 'Work types'
    foreach ($key in @($workTypes.Keys | Sort-Object)) {
        Write-Host "$key - $($workTypes[$key].name)"
    }
    if ($workTypes.Count -eq 0) { Write-Host '(none)' }
}
Write-Section 'Eligible request types'
foreach ($requestType in $eligibleRequestTypes) {
    Write-Host "$($requestType.Name) [$($requestType.Id)]"
}
if ($eligibleRequestTypes.Count -eq 0) { Write-Host '(none)' }

Write-Section 'Excluded request types'
foreach ($requestType in $excludedRequestTypes) {
    Write-Host "$($requestType.Name) [$($requestType.Id)]"
    foreach ($reason in $requestType.Reasons) {
        Write-Host "  Reason: $reason"
    }
}
if ($excludedRequestTypes.Count -eq 0) { Write-Host '(none)' }

Write-Host "Reading components from $Target..."
$components = Get-TargetComponents

# Plan and validate every change before issuing any write requests.
$actions = @()
foreach ($name in @($desired.Keys | Sort-Object)) {
    if ($components.ContainsKey($name)) {
        $actions += [pscustomobject]@{ Kind = 'Skip'; Name = $name; Id = $null; NewName = $null }
    }
    elseif ($components.ContainsKey($name + 'zzz')) {
        $actions += [pscustomobject]@{ Kind = 'Restore'; Name = $name + 'zzz'; Id = $components[$name + 'zzz'].id; NewName = $name }
    }
    else {
        $actions += [pscustomobject]@{ Kind = 'Create'; Name = $name; Id = $null; NewName = $null }
    }
}
foreach ($name in @($components.Keys | Sort-Object)) {
    $separator = $name.IndexOf(':')
    if ($separator -lt 1 -or -not $canonicalSources.ContainsKey($name.Substring(0, $separator)) -or
        $desired.ContainsKey($name) -or $name.EndsWith('zzz', [StringComparison]::OrdinalIgnoreCase)) {
        continue
    }
    $newName = $name + 'zzz'
    if ($components.ContainsKey($newName)) {
        throw "Cannot mark '$name' stale: component '$newName' already exists."
    }
    $actions += [pscustomobject]@{ Kind = 'Retire'; Name = $name; Id = $components[$name].id; NewName = $newName }
}

$planned = @{ Create = 0; Restore = 0; Retire = 0; Skip = 0 }
$completed = @{ Create = 0; Restore = 0; Retire = 0 }
foreach ($action in $actions) { $planned[$action.Kind]++ }
foreach ($key in $sourceKeys) {
    $sourceRetirements = @($actions | Where-Object { $_.Kind -eq 'Retire' -and $_.Name.StartsWith("${key}:", [StringComparison]::OrdinalIgnoreCase) })
    $sourceEligible = @($eligibleRequestTypes | Where-Object { $_.ProjectKey -eq $key })
    if ($sourceEligible.Count -eq 0 -and $sourceRetirements.Count -gt 0) {
        Write-Warning "Source '$key' has zero eligible request types; $($sourceRetirements.Count) existing components will be marked stale. Jira permissions may affect the fetched request types. Review -DryRun before applying changes."
    }
}
Write-Section 'Planned component changes'
Write-Host 'RETIRE renames a component with the zzz suffix; it does not delete it.'
foreach ($action in $actions) {
    if ($action.Kind -eq 'Skip') {
        if ($showAllItems) { Write-Host "KEEP    $($action.Name) (unchanged)" }
        continue
    }
    $description = $action.Name
    if ($action.Kind -ne 'Create') { $description += " -> $($action.NewName)" }
    Write-Host ('{0,-8}{1}' -f $action.Kind.ToUpper(), $description)
    if ($action.Kind -eq 'Retire') { Write-Host '        Reason: No eligible request type with this name' }
}
$changeCount = $planned.Create + $planned.Restore + $planned.Retire
if ($changeCount -eq 0) { Write-Host '(no changes needed)' }
if (-not $DryRun -and $changeCount -gt 0) {
    Write-Section 'Component results'
    foreach ($action in $actions) {
        if ($action.Kind -eq 'Skip') { continue }
        try {
            if ($action.Kind -eq 'Create') {
                $null = Invoke-Jira -Method POST -Path '/rest/api/3/component' -Body @{
                    name = $action.Name
                    project = $Target
                    leadAccountId = $me.accountId
                    assigneeType = 'COMPONENT_LEAD'
                }
            }
            else {
                $null = Invoke-Jira -Method PUT -Path "/rest/api/3/component/$([Uri]::EscapeDataString([string] $action.Id))" -Body @{ name = $action.NewName }
            }
        }
        catch {
            Write-Section 'Synchronization failed'
            Write-Host "Failed action: $($action.Kind.ToUpper()) $($action.Name)"
            Write-Host "Completed: $($completed.Create) create, $($completed.Restore) restore, $($completed.Retire) retire"
            Write-Host 'Stopped. Completed changes are not rolled back.'
            throw
        }
        $completed[$action.Kind]++
        $label = switch ($action.Kind) { 'Create' { 'CREATED' } 'Restore' { 'RESTORED' } 'Retire' { 'RETIRED' } }
        $description = $action.Name
        if ($action.Kind -ne 'Create') { $description += " -> $($action.NewName)" }
        Write-Host ('{0,-9}{1}' -f $label, $description)
    }
}
$summaryTitle = if ($DryRun) { 'Dry-run summary' } else { 'Synchronization summary' }
Write-Section $summaryTitle
Write-Host "Request types: $($eligibleRequestTypes.Count) eligible records, $($excludedRequestTypes.Count) excluded records"
Write-Host "Desired components: $($desired.Count) unique names"
Write-Host "Planned: $($planned.Create) create, $($planned.Restore) restore, $($planned.Retire) retire"
if (-not $DryRun) {
    Write-Host "Completed: $($completed.Create) create, $($completed.Restore) restore, $($completed.Retire) retire"
}
Write-Host "Unchanged: $($planned.Skip)"
if ($DryRun) { Write-Host 'No changes made.' } else { Write-Host 'Synchronization completed successfully.' }
