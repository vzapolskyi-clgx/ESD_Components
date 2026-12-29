# Jira customer request types to components

`Sync-JiraComponents.ps1` synchronizes valid Jira Cloud customer request types
to components in a target project.

```powershell
.\Sync-JiraComponents.ps1 -BaseUrl 'https://example.atlassian.net' -Sources 'ABC,DEF' -DryRun
.\Sync-JiraComponents.ps1 -BaseUrl 'https://example.atlassian.net' -Sources 'ABC,DEF' -Target 'ESDAPP'
```

## Authentication

On the first run, the script prompts in the PowerShell terminal (no credential
pop-up) for your Atlassian account email and API token. Token input is hidden.
Use an API token, not your Atlassian account password.

The credential is saved to `%LOCALAPPDATA%\BulkFieldsOps\jira-credential.xml`
using Windows user encryption and reused on later runs. It can only be
decrypted by the same Windows account on the same computer. This file is shared
with Bulk Fields Ops. Basic authentication is built locally for the Jira REST
API request; the token is not passed as a command-line argument or saved in
the project.

To replace the shared saved credential, run with `-ResetCredentials`. This
removes the saved credential and prompts for its replacement:

```powershell
.\Sync-JiraComponents.ps1 -BaseUrl 'https://example.atlassian.net' -Sources 'ABC,DEF' -ResetCredentials
```

For unattended use, an existing `PSCredential` can instead be passed with
`-Credential`; it bypasses the saved credential and cannot be combined with
`-ResetCredentials`. Store and retrieve that credential securely. Saved
credential storage requires Windows; on other platforms use `-Credential`.

The account needs Browse Projects access to each source and target, and
Administer Projects access to the target to change components. PowerShell 5.1
or later is required.

The script reads the accessible customer request types for each source Jira
Service Management project as `<project key>:<request type>`. Non-service
projects are reported and skipped for this list. Access to each service desk
is required; Jira may omit restricted request types for users who are not
administrators. Eligible and excluded request types are displayed separately
with their IDs. Every exclusion reason is shown: hidden from portal,
non-submittable work type, naming mismatch (including the associated work-type
name), or an associated work-type ID absent from the fetched project work types.
Use `-Verbose` to display request-to-work-type mappings, the full work-type
list, and unchanged components.

The script also reads work types (issue types, including subtasks) using the
same project-key prefix. A request type is valid if a work type in the same
source, associated with that request type by `issueTypeId`, starts with its
full prefixed name, case-insensitively. For example,
`ABC:Help` matches `ABC:Help Epic` or `ABC:Help Task`. Request types without a
match are printed and excluded from synchronization.
Request types associated with `ESD: Non-Submittable` are always excluded.

Request types without portal groups are labeled **hidden from portal** and
excluded from synchronization, even when they have a matching work type. Jira
may also omit restricted request types the account cannot access.

Components are synchronized using visible, matched
`<project key>:<request type>` names.
Existing components are skipped, missing ones are created, and unmatched
components belonging to the supplied source keys have `zzz` appended.
Previously suffixed components are restored when their request type becomes
visible and matched again. A component for a newly hidden request type is
marked stale. Components belonging to other sources are untouched. Names are
compared case-insensitively.
Request types are evaluated individually by ID before eligible component names
are deduplicated. Same-named request types may have different portal visibility
or associated work types; a component is desired if at least one is eligible.
If none is eligible, an existing component is marked stale.

**A source with no valid request types has an empty desired set:** its unmatched
components are marked stale, including when it is a non-service project, has no
visible request types or work types, or all request types lack a match. Jira
permissions can affect which request types are visible, so review a `-DryRun`
before making changes.

For example, after a run with `-Sources 'ESDAPPNET,ESDAPP'`, a run with
`-Sources 'ESDAPP'` leaves `ESDAPPNET:` components unchanged; it does not
append `zzz` to them. Source keys are matched exactly before the colon.

New components use the authenticated Jira account as component lead and
**Component lead** as the default assignee. Existing and restored components
keep their current lead and default assignee. The component lead must be
assignable in the target project for Jira to assign issues to them.

The suffix `zzz` is reserved: customer request types ending in it are rejected
because they cannot be distinguished reliably from retired components. If both
an unmatched component and its suffixed name exist, the script stops before
making changes. API failures stop the script, but changes already made are not
rolled back; rerun after resolving the error.

## Output

Each run displays its mode, source keys and target, followed by short progress
messages while reading Jira data. The output then shows:

- **Eligible request types** and **Excluded request types**, evaluated per ID.
- **Planned component changes**: `CREATE`, `RESTORE`, and `RETIRE`.
  `RETIRE` means rename with the `zzz` suffix, not delete. Each retirement
  explains that no eligible request type has that component name.
- **Component results** on live runs: `CREATED`, `RESTORED`, and `RETIRED`
  appear only after successful API calls.
- A **Dry-run summary** or **Synchronization summary**, separating
  request-type record counts from unique desired component names and showing
  planned action counts, completed action counts (live only), and unchanged
  components.

Dry runs finish with `No changes made.` Unchanged components are counted but
listed only with `-Verbose`. Runs with no required changes say
`(no changes needed)`. A source with zero eligible request types triggers a
warning when its existing components will be retired; Jira permissions may
affect the fetched request types.

If an action fails, the script identifies the failed action and reports
completed changes before rethrowing the error. It stops without printing a
success summary. Completed changes are not rolled back.

## Delete stale components

Omit `-Sources` and explicitly provide `-Target` to delete components whose names
end in `zzz` (case-insensitive), regardless of their project-key prefix. This
mode does not check request or work types. Use `-DryRun` first:

```powershell
.\Sync-JiraComponents.ps1 -BaseUrl 'https://example.atlassian.net' -Target 'ESDAPP' -DryRun
```

Without `-DryRun`, matching components with no related issues are permanently
deleted. Components with related issues are reported and skipped. The issue
count is checked during planning and rechecked immediately before each live
deletion, but a component could be linked to an issue between the check and
deletion. If the recheck finds related issues, that component is retained.

Cleanup displays **Planned cleanup**, including `DELETE` and `KEEP` (with
related-issue counts), followed by confirmed `DELETED` results on live runs.
Its summary reports stale component, planned deletion, completed deletion
(live only), and retained component counts. Failures identify the action and
completed deletion count without a success summary.

Run the mock-API tests with `.\Test-Sync-JiraComponents.ps1`.
