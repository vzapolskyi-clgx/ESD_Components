$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0

$script:credential = New-Object System.Management.Automation.PSCredential(
    'test@example.com', (ConvertTo-SecureString 'test-token' -AsPlainText -Force))
$script:scriptPath = Join-Path $PSScriptRoot 'Sync-JiraComponents.ps1'

function Reset-Fixture {
    $global:JiraSyncTestFixture = @{
        components = @(
        [pscustomobject]@{ id = '1'; name = 'ABC:Bug' }
        [pscustomobject]@{ id = '2'; name = 'ABC:Old' }
        [pscustomobject]@{ id = '3'; name = 'ABC:Returnzzz' }
        [pscustomobject]@{ id = '4'; name = 'OTHER:Old' }
        [pscustomobject]@{ id = '5'; name = 'ABC:Alreadyzzz' }
        [pscustomobject]@{ id = '6'; name = 'ABC:Missing' }
        [pscustomobject]@{ id = '7'; name = 'DEF:Task' }
        )
        types = @{
            '1' = @('Bug', 'new Task', 'Return Epic', 'Unrelatedzzz')
            '2' = @('Task')
        }
        projectTypes = @{ ABC = 'service_desk'; DEF = 'software' }
        requestTypes = @{ ABC = @('Bug', 'New', 'Return', 'Missing') }
        requestTypeRecords = @{}
        hiddenRequestTypes = @()
        missingGroupIds = @()
        issueCounts = @{ '3' = 0; '5' = 2; '9' = 0 }
        issueCountReads = @{}
        changedIssueCounts = @{}
        requests = @()
        writes = @()
        failPath = ''
        accountId = 'jira-account-42'
        expectedAuth = ''
        email = 'cache@example.com'
        token = 'first-test-token'
        prompts = @()
    }
}

function Read-Host {
    param([string] $Prompt, [switch] $AsSecureString)
    $global:JiraSyncTestFixture.prompts += $Prompt
    if ($Prompt -eq 'Atlassian account email' -and -not $AsSecureString) {
        return $global:JiraSyncTestFixture.email
    }
    if ($Prompt -eq 'Atlassian API token (input is hidden)' -and $AsSecureString) {
        return (ConvertTo-SecureString $global:JiraSyncTestFixture.token -AsPlainText -Force)
    }
    throw "Unexpected prompt: $Prompt"
}

function Invoke-WebRequest {
    param($Uri, $Method, $Headers, $UseBasicParsing, $MaximumRedirection, $ErrorAction, $ContentType, $Body)
    if (($Uri -notlike 'https://example.atlassian.net/rest/api/3/*' -and
         $Uri -notlike 'https://example.atlassian.net/rest/servicedeskapi/*') -or
        $Headers.Authorization -notlike 'Basic *' -or $MaximumRedirection -ne 0) {
        throw 'Unexpected request configuration.'
    }
    if ($global:JiraSyncTestFixture.expectedAuth -and $Headers.Authorization -ne $global:JiraSyncTestFixture.expectedAuth) {
        throw 'Unexpected authorization header.'
    }
    $path = $Uri.Substring('https://example.atlassian.net'.Length)
    $global:JiraSyncTestFixture.requests += "$Method $path"
    if ($path -eq $global:JiraSyncTestFixture.failPath) {
        throw 'Simulated API failure.'
    }
    $result = $null
    if ($Method -eq 'GET') {
        if ($path -eq '/rest/api/3/myself') {
            $result = @{ accountId = $global:JiraSyncTestFixture.accountId }
        }
        elseif ($path -match '^/rest/api/3/project/(ABC|DEF)$') {
            $key = $Matches[1]
            $id = if ($key -eq 'ABC') { '1' } else { '2' }
            $result = @{ id = $id; key = $key; projectTypeKey = $global:JiraSyncTestFixture.projectTypes[$key] }
        }
        elseif ($path -match '^/rest/servicedeskapi/servicedesk/projectKey%3A(ABC|DEF)/requesttype\?start=(\d+)&limit=50$') {
            $key = $Matches[1]
            $start = [int] $Matches[2]
            $items = @($global:JiraSyncTestFixture.requestTypes[$key])
            if ($global:JiraSyncTestFixture.requestTypeRecords.ContainsKey($key)) {
                $items = @($global:JiraSyncTestFixture.requestTypeRecords[$key])
            }
            $projectId = if ($key -eq 'ABC') { '1' } else { '2' }
            $workNames = @($global:JiraSyncTestFixture.types[$projectId])
            $index = $start
            $values = @($items | Select-Object -Skip $start -First 2 | ForEach-Object {
                $index++
                if ($_ -is [hashtable]) {
                    return $_
                }
                $item = @{ id = [string] $index; name = $_; issueTypeId = '99999' }
                for ($i = 0; $i -lt $workNames.Count; $i++) {
                    if ($workNames[$i].StartsWith([string] $_, [StringComparison]::OrdinalIgnoreCase)) {
                        $item.issueTypeId = [string] ($i + 1)
                        break
                    }
                }
                $fullName = "${key}:$_"
                if ($global:JiraSyncTestFixture.missingGroupIds -notcontains $fullName) {
                    if ($global:JiraSyncTestFixture.hiddenRequestTypes -contains $fullName) {
                        $item.groupIds = @()
                    }
                    else {
                        $item.groupIds = @('12')
                    }
                }
                $item
            })
            $result = @{ start = $start; values = $values; isLastPage = ($start + $values.Count -ge $items.Count) }
        }
        elseif ($path -match '^/rest/api/3/issuetype/project\?projectId=([12])$') {
            $id = $Matches[1]
            $index = 0
            $result = @($global:JiraSyncTestFixture.types[$id] | ForEach-Object {
                $index++
                @{ id = [string] $index; name = $_ }
            })
            $json = ConvertTo-Json -InputObject $result -Depth 10 -Compress
            return [pscustomobject]@{ Content = $json }
        }
        elseif ($path -match '^/rest/api/3/component/(\d+)/relatedIssueCounts$') {
            $id = $Matches[1]
            if (-not $global:JiraSyncTestFixture.issueCounts.ContainsKey($id)) { throw "Unexpected component count request: $id" }
            if (-not $global:JiraSyncTestFixture.issueCountReads.ContainsKey($id)) {
                $global:JiraSyncTestFixture.issueCountReads[$id] = 0
            }
            $global:JiraSyncTestFixture.issueCountReads[$id]++
            $issueCount = $global:JiraSyncTestFixture.issueCounts[$id]
            if ($global:JiraSyncTestFixture.issueCountReads[$id] -gt 1 -and
                $global:JiraSyncTestFixture.changedIssueCounts.ContainsKey($id)) {
                $issueCount = $global:JiraSyncTestFixture.changedIssueCounts[$id]
            }
            $result = @{ issueCount = $issueCount }
        }
        elseif ($path -match '^/rest/api/3/project/ESDAPP/component\?startAt=(\d+)&maxResults=50$') {
            $start = [int] $Matches[1]
            $values = @($global:JiraSyncTestFixture.components | Select-Object -Skip $start -First 2)
            $result = @{ startAt = $start; values = $values; isLast = ($start + $values.Count -ge $global:JiraSyncTestFixture.components.Count) }
        }
        else {
            throw "Unexpected GET: $path"
        }
    }
    else {
        $global:JiraSyncTestFixture.writes += "$Method $path"
        if ($Method -eq 'DELETE' -and $path -match '^/rest/api/3/component/(\d+)$') {
            $id = $Matches[1]
            $global:JiraSyncTestFixture.components = @($global:JiraSyncTestFixture.components | Where-Object { $_.id -ne $id })
            return [pscustomobject]@{ Content = '' }
        }
        $data = [Text.Encoding]::UTF8.GetString($Body) | ConvertFrom-Json
        if ($Method -eq 'POST' -and $path -eq '/rest/api/3/component') {
            if ($data.project -ne 'ESDAPP') { throw 'Unexpected target project.' }
            if ($data.leadAccountId -ne $global:JiraSyncTestFixture.accountId -or $data.assigneeType -ne 'COMPONENT_LEAD') {
                throw 'Created components must use the authenticated account as lead and COMPONENT_LEAD as assignee type.'
            }
            $global:JiraSyncTestFixture.components += [pscustomobject]@{ id = [string] (100 + $global:JiraSyncTestFixture.components.Count); name = $data.name }
        }
        elseif ($Method -eq 'PUT' -and $path -match '^/rest/api/3/component/(\d+)$') {
            if (@($data.PSObject.Properties).Count -ne 1 -or -not $data.PSObject.Properties['name']) {
                throw 'Renaming must not change component lead or default assignee.'
            }
            $id = $Matches[1]
            $component = @($global:JiraSyncTestFixture.components | Where-Object { $_.id -eq $id })
            if ($component.Count -ne 1) { throw 'Unexpected component ID.' }
            $component[0].name = $data.name
        }
        else {
            throw "Unexpected write: $Method $path"
        }
        $result = @{ ok = $true }
    }
    return [pscustomobject]@{ Content = (ConvertTo-Json -InputObject $result -Depth 10 -Compress) }
}

function Run-Sync {
    param([switch] $DryRun, [switch] $UseSavedCredential, [switch] $ResetCredentials, [switch] $ShowDetails)
    $parameters = @{
        BaseUrl = 'https://example.atlassian.net'
        Sources = 'ABC,DEF'
        DryRun = $DryRun
        ResetCredentials = $ResetCredentials
        Verbose = $ShowDetails
    }
    if (-not $UseSavedCredential) {
        $parameters.Credential = $script:credential
    }
    & $script:scriptPath @parameters
}

function Run-Cleanup {
    param([switch] $DryRun)
    & $script:scriptPath -BaseUrl 'https://example.atlassian.net' -Target 'ESDAPP' -Credential $script:credential -DryRun:$DryRun
}

function Assert-True {
    param([bool] $Condition, [string] $Message)
    if (-not $Condition) { throw $Message }
}

Reset-Fixture
$output = @(Run-Sync -DryRun 6>&1 | ForEach-Object { "$_" })
foreach ($line in @('Mode: DRY RUN - no changes will be made', 'Sources: ABC, DEF | Target: ESDAPP', '=== Eligible request types: ===', '=== Excluded request types: ===', '=== Planned component changes: ===', '=== Dry-run summary: ===', 'DEF: (not a service project)')) {
    Assert-True ($output -contains $line) "Missing expected request type output: $line"
}
Assert-True ($output -notcontains '=== Work types: ===' -and $output -notcontains 'KEEP    ABC:Bug (unchanged)') 'Raw work types and unchanged components must be hidden by default.'
Assert-True ($output -contains 'ABC:Missing [4]' -and $output -contains "  Reason: Associated work type ID '99999' is absent from fetched project work types") 'Unmatched request types must show their ID and missing-association reason.'
Assert-True ($output -contains 'CREATE  ABC:New') 'A case-insensitive work type prefix must make a request type valid.'
Assert-True ($output -contains 'RESTORE ABC:Returnzzz -> ABC:Return') 'A longer matching work type must restore the request type component.'
$syncStart = [Array]::IndexOf([string[]] $output, '=== Planned component changes: ===')
Assert-True ($syncStart -ge 0 -and $syncStart -lt [Array]::IndexOf([string[]] $output, 'CREATE  ABC:New')) 'The plan section must precede component actions.'
foreach ($line in @('Request types: 3 eligible records, 1 excluded records', 'Desired components: 3 unique names', 'Planned: 1 create, 1 restore, 3 retire', 'Unchanged: 1', 'No changes made.')) {
    Assert-True ($output -contains $line) "Incorrect dry-run summary: $line"
}
$requestPaths = $global:JiraSyncTestFixture.requests
$lastRequestType = [Array]::FindLastIndex([string[]] $requestPaths, [Predicate[string]] { param($value) $value -like '*requesttype?*' })
$firstWorkType = [Array]::FindIndex([string[]] $requestPaths, [Predicate[string]] { param($value) $value -like '*issuetype/project?*' })
Assert-True ($lastRequestType -ge 0 -and $firstWorkType -gt $lastRequestType) 'All request types must be fetched before work types.'
Assert-True (@($requestPaths | Where-Object { $_ -like '*projectKey%3ADEF/requesttype*' }).Count -eq 0) 'Non-service projects must not request customer request types.'
Assert-True ($global:JiraSyncTestFixture.writes.Count -eq 0) 'Dry run made write requests.'
$verboseOutput = @(Run-Sync -DryRun -ShowDetails 4>&1 6>&1 | ForEach-Object { "$_" })
Assert-True ($verboseOutput -contains 'ABC:New [2] -> new Task [2] | Hidden: False' -and
    $verboseOutput -contains 'ABC:2 - new Task' -and
    $verboseOutput -contains 'KEEP    ABC:Bug (unchanged)') 'Verbose mode must display mappings, raw work types, and unchanged components.'
$output = @(Run-Sync 6>&1 | ForEach-Object { "$_" })
Assert-True ($output -contains 'CREATED  ABC:New' -and $output -contains 'RESTORED ABC:Returnzzz -> ABC:Return') 'Live output must report successful actions.'
Assert-True ($output -contains 'Completed: 1 create, 1 restore, 3 retire' -and $output -contains 'Synchronization completed successfully.') 'Live summary must count completed changes.'
$names = @($global:JiraSyncTestFixture.components | ForEach-Object { $_.name })
foreach ($name in @('ABC:Bug', 'ABC:New', 'ABC:Return', 'ABC:Oldzzz', 'ABC:Alreadyzzz', 'ABC:Missingzzz', 'DEF:Taskzzz', 'OTHER:Old')) {
    Assert-True ($names -contains $name) "Missing expected component: $name"
}
Assert-True ($names -notcontains 'ABC:new Task' -and $names -notcontains 'ABC:Return Epic') 'Work type names must not be used as component names.'
Assert-True ($global:JiraSyncTestFixture.writes.Count -eq 5) 'Expected one create, one restore, and three retirements.'
$global:JiraSyncTestFixture.writes = @()
$output = @(Run-Sync 6>&1 | ForEach-Object { "$_" })
Assert-True ($global:JiraSyncTestFixture.writes.Count -eq 0) 'A second synchronization was not idempotent.'
Assert-True ($output -contains '(no changes needed)' -and $output -contains 'Completed: 0 create, 0 restore, 0 retire') 'An idempotent run must report no changes.'

Reset-Fixture
$global:JiraSyncTestFixture.hiddenRequestTypes = @('ABC:Bug', 'ABC:New', 'ABC:Return', 'ABC:Missing')
$output = @(Run-Sync -DryRun -ShowDetails 6>&1 | ForEach-Object { "$_" })
$validStart = [Array]::IndexOf([string[]] $output, '=== Eligible request types: ===')
Assert-True ($output[$validStart + 1] -eq '(none)') 'Hidden types must not be listed as eligible.'
Assert-True ($output -contains 'ABC:New [2]' -and $output -contains '  Reason: Hidden from portal') 'Hidden matched records must be reported as excluded.'
$missingStart = [Array]::IndexOf([string[]] $output, 'ABC:Missing [4]')
Assert-True ($output[$missingStart + 1] -eq '  Reason: Hidden from portal' -and
    $output[$missingStart + 2] -like '*absent from fetched project work types') 'All exclusion reasons must be shown for a hidden unmatched type.'
Assert-True ($output -contains 'RETIRE  ABC:Bug -> ABC:Bugzzz') 'An existing component for a hidden type must be retired.'
Assert-True (-not ($output -contains 'CREATE  ABC:New') -and
    -not ($output -contains 'RESTORE ABC:Returnzzz -> ABC:Return')) 'Hidden types must not be created or restored.'
Run-Sync
$names = @($global:JiraSyncTestFixture.components | ForEach-Object { $_.name })
Assert-True ($names -contains 'ABC:Bugzzz' -and $names -contains 'ABC:Returnzzz' -and $names -notcontains 'ABC:New') 'Hidden types must be excluded from synchronization.'
$global:JiraSyncTestFixture.hiddenRequestTypes = @()
Run-Sync
$names = @($global:JiraSyncTestFixture.components | ForEach-Object { $_.name })
Assert-True ($names -contains 'ABC:Bug' -and $names -contains 'ABC:Return' -and $names -contains 'ABC:New') 'Previously hidden types must sync when visible again.'

Reset-Fixture
$global:JiraSyncTestFixture.hiddenRequestTypes = @('ABC:New')
$output = @(Run-Sync -DryRun 6>&1 | ForEach-Object { "$_" })
Assert-True ($output -contains 'ABC:New [2]' -and $output -contains '  Reason: Hidden from portal') 'Hidden types must be labeled without verbose mode.'
Assert-True ($output -notcontains 'CREATE  ABC:New' -and
    $output -contains 'RESTORE ABC:Returnzzz -> ABC:Return') 'Hidden types must not prevent visible types from syncing.'

Reset-Fixture
$global:JiraSyncTestFixture.missingGroupIds = @('ABC:Bug')
$failed = $false
try { Run-Sync } catch { $failed = $_.Exception.Message -like '*invalid portal group information*' }
Assert-True $failed 'Missing portal group information must fail.'
Assert-True ($global:JiraSyncTestFixture.writes.Count -eq 0) 'Missing portal group information must not cause writes.'

foreach ($reverse in @($false, $true)) {
    Reset-Fixture
    $global:JiraSyncTestFixture.types['1'] = @('ESD: Non-Submittable', 'Move Request Task')
    $records = @(
        @{ id = '7242'; name = 'Move Request'; issueTypeId = '1'; groupIds = @('12') }
        @{ id = '6084'; name = 'Move Request'; issueTypeId = '2'; groupIds = @() }
    )
    if ($reverse) { [Array]::Reverse($records) }
    $global:JiraSyncTestFixture.requestTypeRecords.ABC = $records
    $global:JiraSyncTestFixture.components += [pscustomobject]@{ id = '8'; name = 'ABC:Move Request' }
    $output = @(Run-Sync -DryRun 6>&1 | ForEach-Object { "$_" })
    Assert-True ($output -contains 'ABC:Move Request [7242]' -and $output -contains '  Reason: Associated work type is ESD: Non-Submittable') 'Non-submittable associations must be reported as excluded.'
    Assert-True ($output -contains 'ABC:Move Request [6084]' -and $output -contains '  Reason: Hidden from portal') 'The hidden duplicate must be evaluated independently.'
    Assert-True ($output -contains 'RETIRE  ABC:Move Request -> ABC:Move Requestzzz') 'Ineligible duplicates must retire the component regardless of ordering.'
    $output = @(Run-Sync 6>&1 | ForEach-Object { "$_" })
    $names = @($global:JiraSyncTestFixture.components | ForEach-Object { $_.name })
    Assert-True ($names -contains 'ABC:Move Requestzzz' -and $names -notcontains 'ABC:Move Request') 'Ineligible duplicate request types must not keep an active component.'

    $global:JiraSyncTestFixture.requestTypeRecords.ABC += @(
        @{ id = '8000'; name = 'Move Request'; issueTypeId = '2'; groupIds = @('12') }
        @{ id = '8001'; name = 'Move Request'; issueTypeId = '2'; groupIds = @('12') }
    )
    $global:JiraSyncTestFixture.writes = @()
    $output = @(Run-Sync 6>&1 | ForEach-Object { "$_" })
    $names = @($global:JiraSyncTestFixture.components | ForEach-Object { $_.name })
    Assert-True ($names -contains 'ABC:Move Request' -and $names -notcontains 'ABC:Move Requestzzz') 'One eligible duplicate must restore the component, even across pages.'
    Assert-True ($global:JiraSyncTestFixture.writes.Count -eq 1) 'Eligible duplicates must produce only one component action.'
    Assert-True ($output -contains 'Request types: 2 eligible records, 2 excluded records' -and $output -contains 'Desired components: 1 unique names') 'Summary must distinguish records from deduplicated component names.'
}

Reset-Fixture
$global:JiraSyncTestFixture.requestTypeRecords.ABC = @(
    @{ id = '10'; name = 'Bug'; issueTypeId = '2'; groupIds = @('12') }
)
$output = @(Run-Sync -DryRun 6>&1 | ForEach-Object { "$_" })
Assert-True ($output -contains 'RETIRE  ABC:Bug -> ABC:Bugzzz' -and
    $output -contains "  Reason: Associated work type 'new Task' does not start with the request-type name") 'An unrelated matching work type must not validate the actual association.'

Reset-Fixture
$global:JiraSyncTestFixture.types['1'] = @('ESD: Non-Submittable Task', 'ESD: Non-Submittable')
$global:JiraSyncTestFixture.requestTypeRecords.ABC = @(
    @{ id = '10'; name = 'ESD: Non-Submittable'; issueTypeId = '2'; groupIds = @('12') }
)
$output = @(Run-Sync -DryRun 6>&1 | ForEach-Object { "$_" })
Assert-True ($output -notcontains 'CREATE  ABC:ESD: Non-Submittable') 'Non-submittable must be excluded even if its name matches the request type.'

foreach ($missingProperty in @('id', 'issueTypeId')) {
    Reset-Fixture
    $record = @{ id = '10'; name = 'Bug'; issueTypeId = '1'; groupIds = @('12') }
    $record.Remove($missingProperty)
    $global:JiraSyncTestFixture.requestTypeRecords.ABC = @($record)
    $failed = $false
    try { Run-Sync } catch { $failed = $_.Exception.Message -like '*without an ID or associated work type ID*' }
    Assert-True $failed "Missing request type $missingProperty must fail explicitly."
    Assert-True ($global:JiraSyncTestFixture.writes.Count -eq 0) 'Missing request type IDs must fail before writes.'
}

Reset-Fixture
$global:JiraSyncTestFixture.components = @()
Run-Sync
Assert-True ($global:JiraSyncTestFixture.writes.Count -eq 3) 'An empty target must create the three valid request type components.'
$names = @($global:JiraSyncTestFixture.components | ForEach-Object { $_.name })
Assert-True ($names -notcontains 'ABC:Missing' -and $names -notcontains 'DEF:Task') 'Invalid request types and work types must not be created.'

Reset-Fixture
$global:JiraSyncTestFixture.components += [pscustomobject]@{ id = '8'; name = 'ABC:Oldzzz' }
$failed = $false
try { Run-Sync } catch { $failed = $_.Exception.Message -like '*already exists*' }
Assert-True $failed 'A stale-name conflict must fail.'
Assert-True ($global:JiraSyncTestFixture.writes.Count -eq 0) 'A stale-name conflict caused writes before failing.'

Reset-Fixture
$global:JiraSyncTestFixture.types['1'] = @()
$output = @(Run-Sync 3>&1 6>&1 | ForEach-Object { "$_" })
$invalidStart = [Array]::IndexOf([string[]] $output, '=== Excluded request types: ===')
Assert-True ($output[$invalidStart + 1] -eq 'ABC:Bug [1]') 'All request types must be invalid if the source has no work types.'
Assert-True (@($output | Where-Object { $_ -like "Source 'ABC' has zero eligible request types;*" }).Count -eq 1) 'An empty desired source with retirements must warn.'
$names = @($global:JiraSyncTestFixture.components | ForEach-Object { $_.name })
Assert-True ($names -contains 'ABC:Bugzzz' -and $names -contains 'ABC:Missingzzz') 'Components for a source with no work types must be retired.'

Reset-Fixture
$global:JiraSyncTestFixture.requestTypes.ABC = @('Bug Task')
$global:JiraSyncTestFixture.types['1'] = @('Bug')
$output = @(Run-Sync -DryRun 6>&1 | ForEach-Object { "$_" })
$invalidStart = [Array]::IndexOf([string[]] $output, '=== Excluded request types: ===')
Assert-True ($output[$invalidStart + 1] -eq 'ABC:Bug Task [1]') 'A shorter work type must not validate a longer request type.'
Assert-True ($output -contains 'RETIRE  ABC:Bug -> ABC:Bugzzz') 'A source with only invalid request types must retire its components.'

Reset-Fixture
$global:JiraSyncTestFixture.requestTypes.ABC = @('Bug')
$output = @(Run-Sync -DryRun 6>&1 | ForEach-Object { "$_" })
$invalidStart = [Array]::IndexOf([string[]] $output, '=== Excluded request types: ===')
Assert-True ($output[$invalidStart + 1] -eq '(none)') 'An entirely valid request type list must report no invalid entries.'

Reset-Fixture
$global:JiraSyncTestFixture.requestTypes.ABC = @('Endszzz')
$failed = $false
try { Run-Sync } catch { $failed = $_.Exception.Message -like '*reserved stale suffix*' }
Assert-True $failed 'A request type with the reserved suffix must fail.'
Assert-True ($global:JiraSyncTestFixture.writes.Count -eq 0) 'A reserved suffix caused writes.'

Reset-Fixture
$global:JiraSyncTestFixture.failPath = '/rest/api/3/issuetype/project?projectId=2'
$failed = $false
try { Run-Sync } catch { $failed = $_.Exception.Message -like '*Simulated API failure*' }
Assert-True $failed 'A source API failure must be surfaced.'
Assert-True ($global:JiraSyncTestFixture.writes.Count -eq 0) 'A source API failure caused writes.'

Reset-Fixture
$global:JiraSyncTestFixture.failPath = '/rest/api/3/component/3'
$failureOutput = @()
$failed = $false
try {
    Run-Sync 6>&1 | ForEach-Object { $failureOutput += "$_" }
}
catch { $failed = $_.Exception.Message -like '*Simulated API failure*' }
Assert-True $failed 'A component write failure must remain terminating.'
Assert-True ($failureOutput -contains 'CREATED  ABC:New' -and
    $failureOutput -contains 'Failed action: RESTORE ABC:Returnzzz' -and
    $failureOutput -contains 'Completed: 1 create, 0 restore, 0 retire') 'A failed run must identify the failed action and accurately report partial completion.'
Assert-True ($failureOutput -notcontains 'RESTORED ABC:Returnzzz -> ABC:Return' -and
    $failureOutput -notcontains '=== Synchronization summary: ===' -and
    $failureOutput -notcontains 'Synchronization completed successfully.') 'A failed action must not emit completion or success output.'
Assert-True ($global:JiraSyncTestFixture.writes.Count -eq 1) 'A write failure must stop further changes.'

Reset-Fixture
$global:JiraSyncTestFixture.projectTypes.DEF = 'service_desk'
$global:JiraSyncTestFixture.requestTypes.DEF = @('Report an issue')
$global:JiraSyncTestFixture.types['2'] = @('Report an issue Task')
$output = @(Run-Sync -DryRun 6>&1 | ForEach-Object { "$_" })
Assert-True ($output -contains 'DEF:Report an issue [1]') 'Each service project must list its request types.'
$requestPaths = $global:JiraSyncTestFixture.requests
$lastRequestType = [Array]::FindLastIndex([string[]] $requestPaths, [Predicate[string]] { param($value) $value -like '*requesttype?*' })
$firstWorkType = [Array]::FindIndex([string[]] $requestPaths, [Predicate[string]] { param($value) $value -like '*issuetype/project?*' })
Assert-True ($firstWorkType -gt $lastRequestType) 'Request types from every service project must precede all work type checks.'

Reset-Fixture
$global:JiraSyncTestFixture.projectTypes.DEF = 'service_desk'
$global:JiraSyncTestFixture.requestTypes.DEF = @('Bug')
$output = @(Run-Sync -DryRun 6>&1 | ForEach-Object { "$_" })
Assert-True ($output -contains 'DEF:Bug [1]' -and $output -notcontains 'CREATE  DEF:Bug') 'A work type from another source must not validate a request type.'

Reset-Fixture
$global:JiraSyncTestFixture.requestTypes.ABC = @()
$output = @(Run-Sync -DryRun 6>&1 | ForEach-Object { "$_" })
Assert-True ($output -contains 'ABC: (no accessible customer request types)') 'An empty request type list must be reported.'
Assert-True (@($global:JiraSyncTestFixture.requests | Where-Object { $_ -like '*issuetype/project?*' }).Count -gt 0) 'An empty request type list must not block work types.'
Assert-True ($output -contains 'RETIRE  ABC:Bug -> ABC:Bugzzz') 'A source with no request types must retire its components.'

Reset-Fixture
$global:JiraSyncTestFixture.requestTypes.ABC = @()
$global:JiraSyncTestFixture.components = @()
$output = @(Run-Sync -DryRun 3>&1 6>&1 | ForEach-Object { "$_" })
Assert-True (@($output | Where-Object { $_ -like '*zero eligible request types*' }).Count -eq 0 -and
    $output -contains 'Planned: 0 create, 0 restore, 0 retire') 'An empty source without retirements must not emit a retirement warning.'

Reset-Fixture
$global:JiraSyncTestFixture.failPath = '/rest/servicedeskapi/servicedesk/projectKey%3AABC/requesttype?start=2&limit=50'
$failed = $false
try { Run-Sync } catch { $failed = $_.Exception.Message -like '*Simulated API failure*' }
Assert-True $failed 'A request type API failure must be surfaced.'
Assert-True (@($global:JiraSyncTestFixture.requests | Where-Object { $_ -like '*issuetype/project?*' }).Count -eq 0) 'A request type API failure must precede work type checks.'
Assert-True ($global:JiraSyncTestFixture.writes.Count -eq 0) 'A request type API failure caused writes.'

Reset-Fixture
$global:JiraSyncTestFixture.components += [pscustomobject]@{ id = '8'; name = 'zzzPrefix' }
$global:JiraSyncTestFixture.components += [pscustomobject]@{ id = '9'; name = 'OTHER:RetiredZZZ' }
$output = @(Run-Cleanup -DryRun 6>&1 | ForEach-Object { "$_" })
Assert-True ($output -contains 'DELETE  ABC:Returnzzz') 'Dry-run cleanup must report unreferenced stale components.'
Assert-True ($output -contains 'KEEP    ABC:Alreadyzzz (2 related issues)') 'Referenced components must be reported and skipped.'
Assert-True ($output -contains 'DELETE  OTHER:RetiredZZZ') 'Cleanup must match the suffix case-insensitively across sources.'
Assert-True ($output -contains '=== Dry-run cleanup summary: ===' -and $output -contains 'Planned: 2 delete' -and $output -contains 'Retained: 1' -and $output -contains 'No changes made.') 'Cleanup dry-run summary must report planned and retained counts.'
Assert-True ($global:JiraSyncTestFixture.writes.Count -eq 0) 'Dry-run cleanup must not delete components.'
Assert-True (@($global:JiraSyncTestFixture.requests | Where-Object { $_ -like '*issuetype/project?*' -or $_ -like '*servicedeskapi*' }).Count -eq 0) 'Cleanup must not fetch source types.'
$output = @(Run-Cleanup 6>&1 | ForEach-Object { "$_" })
Assert-True ($output -contains 'DELETED ABC:Returnzzz' -and $output -contains 'Completed: 2 delete' -and $output -contains 'Cleanup completed successfully.') 'Cleanup must report confirmed deletions and completed counts.'
$names = @($global:JiraSyncTestFixture.components | ForEach-Object { $_.name })
Assert-True ($names -notcontains 'ABC:Returnzzz' -and $names -notcontains 'OTHER:RetiredZZZ') 'Unreferenced stale components must be deleted.'
Assert-True ($names -contains 'ABC:Alreadyzzz' -and $names -contains 'zzzPrefix' -and $names -contains 'ABC:Bug') 'Cleanup must preserve referenced, prefix-only, and active components.'
Assert-True ($global:JiraSyncTestFixture.writes.Count -eq 2) 'Cleanup must delete only unreferenced suffix-matched components.'
$global:JiraSyncTestFixture.writes = @()
Run-Cleanup
Assert-True ($global:JiraSyncTestFixture.writes.Count -eq 0) 'Repeated cleanup must not delete referenced components.'

Reset-Fixture
$global:JiraSyncTestFixture.changedIssueCounts['3'] = 1
$output = @(Run-Cleanup 6>&1 | ForEach-Object { "$_" })
Assert-True ($output -contains 'DELETE  ABC:Returnzzz' -and
    $output -contains 'KEEP    ABC:Returnzzz (1 related issues; changed since planning)' -and
    $output -contains 'Completed: 0 delete' -and $output -contains 'Retained: 2') 'Cleanup must recheck references and report a changed plan accurately.'
Assert-True ($global:JiraSyncTestFixture.writes.Count -eq 0) 'A newly referenced component must not be deleted.'

Reset-Fixture
$global:JiraSyncTestFixture.components += [pscustomobject]@{ id = '9'; name = 'OTHER:RetiredZZZ' }
$global:JiraSyncTestFixture.failPath = '/rest/api/3/component/9'
$failureOutput = @()
$failed = $false
try {
    Run-Cleanup 6>&1 | ForEach-Object { $failureOutput += "$_" }
}
catch { $failed = $_.Exception.Message -like '*Simulated API failure*' }
Assert-True $failed 'Cleanup write failures must remain terminating.'
Assert-True ($failureOutput -contains 'DELETED ABC:Returnzzz' -and
    $failureOutput -contains 'Failed action: DELETE OTHER:RetiredZZZ' -and
    $failureOutput -contains 'Completed: 1 delete | Retained: 1') 'Cleanup failures must report partial completion and the failed action.'
Assert-True ($failureOutput -notcontains 'DELETED OTHER:RetiredZZZ' -and
    $failureOutput -notcontains '=== Cleanup summary: ===' -and
    $failureOutput -notcontains 'Cleanup completed successfully.') 'Failed cleanup must not emit success output.'

Reset-Fixture
$global:JiraSyncTestFixture.changedIssueCounts['3'] = -1
$failureOutput = @()
$failed = $false
try {
    Run-Cleanup 6>&1 | ForEach-Object { $failureOutput += "$_" }
}
catch { $failed = $_.Exception.Message -like '*invalid issue count*' }
Assert-True $failed 'Invalid counts during cleanup rechecking must fail explicitly.'
Assert-True ($failureOutput -contains 'Failed action: CHECK RELATED ISSUES ABC:Returnzzz' -and
    $failureOutput -notcontains 'DELETED ABC:Returnzzz' -and $global:JiraSyncTestFixture.writes.Count -eq 0) 'A failed recheck must identify the check, not claim a deletion.'

Reset-Fixture
$global:JiraSyncTestFixture.issueCounts['5'] = -1
$failed = $false
try { Run-Cleanup } catch { $failed = $_.Exception.Message -like '*invalid issue count*' }
Assert-True $failed 'Invalid issue counts must stop cleanup.'
Assert-True ($global:JiraSyncTestFixture.writes.Count -eq 0) 'Invalid issue counts must not cause deletion.'

Reset-Fixture
$global:JiraSyncTestFixture.failPath = '/rest/api/3/component/3/relatedIssueCounts'
$failed = $false
try { Run-Cleanup } catch { $failed = $_.Exception.Message -like '*Simulated API failure*' }
Assert-True $failed 'Issue count API failures must be surfaced.'
Assert-True ($global:JiraSyncTestFixture.writes.Count -eq 0) 'An issue count failure must not delete that component.'

Reset-Fixture
$global:JiraSyncTestFixture.components = @([pscustomobject]@{ id = '1'; name = 'ABC:Bug' })
$output = @(Run-Cleanup 6>&1 | ForEach-Object { "$_" })
Assert-True ($output -contains '(none)' -and $global:JiraSyncTestFixture.writes.Count -eq 0) 'Cleanup with no stale components must do nothing.'

Reset-Fixture
$failed = $false
try { & $script:scriptPath -BaseUrl 'https://example.atlassian.net' -Credential $script:credential } catch { $failed = $_.Exception.Message -like '*explicitly specify Target*' }
Assert-True $failed 'Cleanup must require an explicit target.'
Assert-True ($global:JiraSyncTestFixture.requests.Count -eq 0) 'Missing sources and target must fail before API requests.'
$failed = $false
try { & $script:scriptPath -BaseUrl 'https://example.atlassian.net' -Target 'ESDAPP' -Sources '' -Credential $script:credential } catch { $failed = $_.Exception.Message -like '*Sources must be*' }
Assert-True $failed 'An explicitly empty Sources argument must not trigger cleanup.'
Assert-True ($global:JiraSyncTestFixture.requests.Count -eq 0) 'Empty sources must fail before API requests.'

Reset-Fixture
$global:JiraSyncTestFixture.accountId = ' '
$failed = $false
try { Run-Sync } catch { $failed = $_.Exception.Message -like '*did not return an authenticated account*' }
Assert-True $failed 'A missing authenticated account ID must fail.'
Assert-True ($global:JiraSyncTestFixture.writes.Count -eq 0) 'A missing authenticated account ID caused writes.'

$originalLocalAppData = $env:LOCALAPPDATA
$testRoot = Join-Path ([IO.Path]::GetTempPath()) ('JiraComponentTests-' + [guid]::NewGuid().ToString('N'))
$testDirectory = Join-Path $testRoot 'BulkFieldsOps'
$testCredential = Join-Path $testDirectory 'jira-credential.xml'
try {
    New-Item -ItemType Directory -Path $testRoot | Out-Null
    $env:LOCALAPPDATA = $testRoot
    Reset-Fixture
    $pair = '{0}:{1}' -f $global:JiraSyncTestFixture.email, $global:JiraSyncTestFixture.token
    $global:JiraSyncTestFixture.expectedAuth = 'Basic ' + [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($pair))
    Run-Sync -UseSavedCredential -DryRun
    Assert-True ($global:JiraSyncTestFixture.prompts.Count -eq 2) 'First run must prompt for email and token.'
    Assert-True (Test-Path -LiteralPath $testCredential) 'First run must save credentials.'
    Assert-True (-not ((Get-Content -LiteralPath $testCredential -Raw).Contains($global:JiraSyncTestFixture.token))) 'Saved credentials must not contain the plaintext token.'

    $global:JiraSyncTestFixture.prompts = @()
    Run-Sync -UseSavedCredential -DryRun
    Assert-True ($global:JiraSyncTestFixture.prompts.Count -eq 0) 'Saved credentials must be reused without prompting.'

    $global:JiraSyncTestFixture.token = 'replacement-test-token'
    $pair = '{0}:{1}' -f $global:JiraSyncTestFixture.email, $global:JiraSyncTestFixture.token
    $global:JiraSyncTestFixture.expectedAuth = 'Basic ' + [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($pair))
    Run-Sync -UseSavedCredential -ResetCredentials -DryRun
    Assert-True ($global:JiraSyncTestFixture.prompts.Count -eq 2) 'Reset must prompt for replacement credentials.'
    $global:JiraSyncTestFixture.prompts = @()
    Run-Sync -UseSavedCredential -DryRun
    Assert-True ($global:JiraSyncTestFixture.prompts.Count -eq 0) 'Replacement credentials must persist.'

    $pair = 'test@example.com:test-token'
    $global:JiraSyncTestFixture.expectedAuth = 'Basic ' + [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($pair))
    Run-Sync -DryRun
    Assert-True ($global:JiraSyncTestFixture.prompts.Count -eq 0) 'Explicit credentials must bypass the saved credential.'
    $failed = $false
    try { Run-Sync -ResetCredentials -DryRun } catch { $failed = $_.Exception.Message -like '*Do not combine*' }
    Assert-True $failed 'Reset with explicit credentials must fail.'
    Assert-True (Test-Path -LiteralPath $testCredential) 'Conflicting options must not remove the saved credential.'

    Set-Content -LiteralPath $testCredential -Value 'not valid clixml'
    $failed = $false
    try { Run-Sync -UseSavedCredential -DryRun } catch { $failed = $_.Exception.Message -like '*ResetCredentials*' }
    Assert-True $failed 'Invalid saved credentials must fail with reset guidance.'
}
finally {
    $env:LOCALAPPDATA = $originalLocalAppData
    if (Test-Path -LiteralPath $testCredential) { Remove-Item -LiteralPath $testCredential -Force }
    if (Test-Path -LiteralPath $testDirectory) { Remove-Item -LiteralPath $testDirectory -Force }
    if (Test-Path -LiteralPath $testRoot) { Remove-Item -LiteralPath $testRoot -Force }
}

Remove-Variable -Name JiraSyncTestFixture -Scope Global
Write-Host 'All synchronization tests passed.'
