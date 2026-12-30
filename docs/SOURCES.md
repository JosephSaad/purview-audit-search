# What is retrieved, and how to add to it

The load asks Microsoft Purview for five sets of audit records as installed, and offers four more, switched off. Each
set is a **source**: one row of `audit.Source`, one audit-search filter, and one shredded table (`shred.<SourceKey>`).

To see the sources as your database has them, with any changes made since install:

```powershell
./tools/Set-AuditSearchSource.ps1 -SqlServer sql01 -List
```

## The five sources switched on as shipped

A source takes **every operation its filter matches**, not a list of operations, except Copilot Studio, which
is a list. The operations named below are the common ones Microsoft documents, to show what each source holds.
After the first load, the search form's operation filter and **Admin > Fields** show what your tenant actually
produced.

### SharePoint

| | |
|---|---|
| Filter | service `SharePoint` |
| Kept | records whose own service is exactly `SharePoint`, on any site that is not a personal (OneDrive) site |
| Left out | OneDrive records: those of another service, and those on a personal site (a site address on the tenant's `-my.sharepoint` host) that carry the SharePoint service; records by `app@sharepoint` and `SHAREPOINT\system` (exclusion rules, editable in Admin > Sources) |
| Offered, off | rules for `PagePrefetched`, `FileAccessedExtended`, `FileModifiedExtended`, `PageViewedExtended` and `PreAuthTokenUsedExtended`: background activity that was about 12% of SharePoint on one installation. Switch one on in Admin > Sources |

| Kind of interaction | Operations such as |
|---|---|
| Files and folders | `FileAccessed`, `FileAccessedExtended`, `FilePreviewed`, `FileDownloaded`, `FileUploaded`, `FileModified`, `FileModifiedExtended`, `FileDeleted`, `FileRecycled`, `FileRestored`, `FileMoved`, `FileRenamed`, `FileCopied`, `FileCheckedIn`, `FileCheckedOut`, `FolderCreated`, `FolderDeleted`, `FolderModified` |
| Sharing and access | `SharingSet`, `SharingRevoked`, `SharingInvitationCreated`, `SharingInvitationAccepted`, `AnonymousLinkCreated`, `AnonymousLinkUsed`, `CompanyLinkCreated`, `SecureLinkCreated`, `AddedToSecureLink`, `AccessRequestCreated`, `AccessRequestApproved` |
| Lists | `ListCreated`, `ListUpdated`, `ListDeleted`, `ListViewed`, `ListItemCreated`, `ListItemUpdated`, `ListItemDeleted`, `ListItemViewed` |
| Pages and search | `PageViewed`, `PageViewedExtended`, `ClientViewSignaled`, `SearchQueryPerformed` |
| Sites, groups and permissions | `SiteCollectionCreated`, `SiteDeleted`, `SiteCollectionAdminAdded`, `SiteCollectionAdminRemoved`, `SitePermissionsModified`, `PermissionLevelAdded`, `GroupAdded`, `AddedToGroup`, `RemovedFromGroup` |
| Sync | `FileSyncDownloadedFull`, `FileSyncUploadedFull`, `ManagedSyncClientAllowed`, `UnmanagedSyncClientBlocked` |
| Labels and policy | `SensitivityLabelApplied`, `SensitivityLabelChanged`, `SensitivityLabelRemoved`, `ComplianceSettingChanged` |

### Power BI

| | |
|---|---|
| Filter | record types `PowerBIAudit`, `PowerBIDlp` |
| Kept | all |

Reports and dashboards viewed (`ViewReport`, `ViewDashboard`), exports and downloads (`ExportReport`,
`ExportArtifact`, `DownloadReport`), sharing (`ShareReport`, `ShareDashboard`, `ShareDataset`), publishing
(`PublishToWebReport`), content created, edited and deleted (`CreateReport`, `EditReport`, `DeleteReport`,
`CreateDataset`, `DeleteDataset`), refreshes (`RefreshDataset`), workspaces and apps (`CreateFolder`,
`UpdateFolderAccess`, `CreateApp`, `InstallApp`), gateways and admin settings (`UpdatedAdminFeatureSwitch`), and
DLP rule matches.

### Power Platform

| | |
|---|---|
| Filter | record types `PowerAppsApp`, `PowerAppsPlan`, `PowerAppsResource`, `MicrosoftFlow`, `PowerPagesSite`, `PowerPlatformAdminDlp`, `PowerPlatformAdminEnvironment`, `PowerPlatformAdministratorActivity` |
| Kept | all |

Power Apps: apps launched, created, edited, published, shared and deleted, and app permissions. Power Automate:
flows created, edited, deleted, and flow permissions and connections. Power Pages: site activity. Administration:
environments created, changed and deleted, DLP policies, and other admin-center actions.

### Dataverse

| | |
|---|---|
| Filter | record type `CRM` |
| Kept | all |

Dataverse and Dynamics 365 activity: records created, read, updated and deleted, where table auditing is on for
the environment, and sign-ins and admin operations. The volume depends entirely on which tables have auditing
on: it can be the largest source after SharePoint.

### Copilot Studio

| | |
|---|---|
| Filter | 14 operations (below) |
| Kept | all |

`BotCreate`, `BotDelete`, `BotDeleteCleanup`, `BotUpdateOperation-BotPublish`, `BotUpdateOperation-BotShare`,
`BotUpdateOperation-BotNameUpdate`, `BotUpdateOperation-BotAuthUpdate`, `BotUpdateOperation-BotIconUpdate`,
`BotAppInsightsUpdate`, `BotComponentCreate`, `BotComponentUpdate`, `BotComponentDelete`,
`BotComponentCollectionCreate`, `BotComponentCollectionDelete`.

These are authoring events: agents created, published, shared, changed and deleted. Conversations people have
with an agent are **not** here; those are `CopilotInteraction` records, which copilot-audit-backfill loads.

The same records can also arrive in a Power Platform load, and are then filed under Power Platform. To file them under
Copilot Studio in place of that, a database owner sets it once:

```sql
INSERT INTO audit.PipelineSetting (Name, Value) VALUES (N'SourcesFiledByOperation', N'CopilotStudio');
EXEC audit.usp_RefileRecordsByOperation;               -- counts the records already held that it would move
EXEC audit.usp_RefileRecordsByOperation @WhatIf = 0;   -- moves them, 20,000 at a time; refuses while a load is unfinished
```

From then on a new record filed under Copilot Studio is kept or left out by that source's exclusion rules, personal-site
choice and retention, not by those of the source it arrived with. A change to the setting during a merge holds from the
next merge.

`audit.usp_RefileRecordsByOperation` applies none of this to the records it moves. If Copilot Studio keeps fewer days than
the source they came from, the next purge deletes the older ones.

## The four sources offered, switched off

| Source | Key | Filter | Kept |
|---|---|---|---|
| OneDrive | `OneDrive` | service `OneDrive` | records whose own service is exactly that, personal sites included |
| Microsoft Teams | `Teams` | service `MicrosoftTeams` | the same, for its service |
| Exchange Online | `Exchange` | service `Exchange` | the same |
| Microsoft Entra ID | `Entra` | service `AzureActiveDirectory` | the same |

Switch one on in Admin > Sources, or:

```powershell
./tools/Set-AuditSearchSource.ps1 -SqlServer sql01 -SourceKey Teams -Enable
```

It starts 7 days back, or nearer where the first load is set shorter. Switch on one at a time and let its first load finish. An installation that had added one of
these by hand keeps its own: the installer adds none whose key is there, and none where a source asks for that service
alone. The names of their activities are unconfirmed until a load shows them.

**Rules offered with them, off** (Admin > Sources > Exclusion rules). Measured over 180 days in one small tenant; yours
will differ. **A record left out is not kept, so decide before you switch the source on.**

| Source | Activity | Share of the source's records | Before you leave it out |
|---|---|---|---|
| Exchange | `MailItemsAccessed` | 85% (120,528 of about 142,000) | It says which mail was read in a mailbox that was broken into |
| Teams | `TeamsSessionStarted` | 24.1% of 7,563 | Keep it if you report on client versions or on who uses Teams |
| Teams | `MessagesListed` | 23.8% | An app or an administrator listing messages: evidence in an investigation |
| Teams | `MessageReadReceiptReceived` | 16.6% | |
| Teams | `ReactedToMessage` | 6.6% | |
| Teams | `MessageRead` | 1.9% | A message read through the API: evidence in an investigation |

**OneDrive and SharePoint.** Records on a personal site that Microsoft labels `SharePoint` (2.4% of SharePoint records
in one tenant) are in neither source: SharePoint leaves them out by address, and OneDrive takes only the service
`OneDrive`. `tools/measure/Measure-ServiceBySite.ps1` counts them on your tenant.

## What is not retrieved

Microsoft 365 Copilot interactions, Defender, Purview's own DLP and eDiscovery activity, Viva, Forms, Stream, Planner
and every other workload not named above. Any of them can be added as a source.

## Personal (OneDrive) sites

Some activity on a personal site comes back from a search for service `SharePoint`, labelled `SharePoint` in
every field: 2.4% of the SharePoint records in a 7-day sample of one tenant. Only the site's address tells it
apart. A source with **Personal (OneDrive) sites: Left out** (Admin > Sources; `ExcludePersonalSites` in
`audit.Source`) drops every record whose site, or with no site its item, is on a host that holds
`-my.sharepoint` (as `contoso-my.sharepoint.com`), and counts them on Health as "Site: OneDrive personal site". The SharePoint source has it on.

```powershell
./tools/Set-AuditSearchSource.ps1 -SqlServer sql01 -SourceKey SharePoint -PersonalSites Include   # keep them
./tools/Set-AuditSearchSource.ps1 -SqlServer sql01 -SourceKey SharePoint -PersonalSites Exclude   # leave them out
```

Either applies from the source's next load. Records already held stay until they age out, or until a database
owner removes them ([OPERATIONS.md](OPERATIONS.md), "Remove records the rules now leave out").

## Check before you trust the lists

No source has been run against a live tenant. The record-type names and the Copilot Studio operations are taken
from Microsoft's documentation; the operation names above are examples from the same place. After the first load:

- **Admin > Health** shows each source's record count. A source at zero with activity you know happened has a
  filter Purview does not match.
- A load that fails with an "invalid filter" message names a record type the audit search does not accept.
- Compare one hour of one source with the same search in the Purview portal.

## Adding to it

Everything is done with one command, `tools/Set-AuditSearchSource.ps1`. It refuses a source the load could not
search, keeps every value you do not give, and can be run again.

### Add a workload

```powershell
./tools/Set-AuditSearchSource.ps1 -SqlServer sql01 -SourceKey Forms -DisplayName 'Microsoft Forms' -Services MicrosoftForms -RequiredService MicrosoftForms
```

`-RequiredService` keeps only records whose own service is exactly that. The service is the workload name Purview writes in the record (`Workload` in the raw JSON): `Exchange`,
`MicrosoftTeams`, `OneDrive`, `AzureActiveDirectory`, `MicrosoftForms`, `Yammer`, `SecurityComplianceCenter`
and so on. Open any record of that workload in the Purview portal to read its exact spelling.

### Add by record type

Use this when a workload's service name is shared or unclear. Record types are Microsoft's `auditLogRecordType`
names:

```powershell
./tools/Set-AuditSearchSource.ps1 -SqlServer sql01 -SourceKey Forms -DisplayName 'Microsoft Forms' -RecordTypes MicrosoftForms
```

### Add record types or operations to a source you have

Give the whole list, old and new: the value replaces what the source has.

```powershell
./tools/Set-AuditSearchSource.ps1 -SqlServer sql01 -SourceKey CopilotStudio -Operations 'BotCreate,BotDelete,BotDeleteCleanup,BotUpdateOperation-BotPublish,BotUpdateOperation-BotShare,BotUpdateOperation-BotNameUpdate,BotUpdateOperation-BotAuthUpdate,BotUpdateOperation-BotIconUpdate,BotAppInsightsUpdate,BotComponentCreate,BotComponentUpdate,BotComponentDelete,BotComponentCollectionCreate,BotComponentCollectionDelete,BotSessionStart'
```

### Search each record type on its own (a busy SharePoint)

A big load of a source that lists two or more record types searches each type on its own, with windows sized for
that type's volume: in a busy tenant SharePoint list operations can be ten times file operations, and one window
sized for all of them is mostly the busy type. A small load (an hourly run) stays one search, so a run spends one
search a source, not one a type. `Invoke-AuditSearchLoad.ps1 -WindowPerRecordType Off` keeps one search always.

SharePoint as shipped filters by service only, so it is one search for all its types: Purview has no filter for
"every type but these", and a type left off a list would not be searched. To split it, list its types. A big load
prints the list its records of the last 90 days hold, ready to paste, for example:

```powershell
./tools/Set-AuditSearchSource.ps1 -SqlServer sql01 -SourceKey SharePoint -RecordTypes 'SharePointListOperation,SharePointFileOperation,SharePoint,SharePointSharingOperation,SharePointFieldOperation,ComplianceDLPSharePoint,SharePointSearch,SharePointContentSecurityPolicy,SharePointCommentOperation'
```

A type not on the list is no longer loaded, so take the list from your own data and check Admin > Fields and the
Health page after the next loads. A type Microsoft adds later has to be added to the list.

### Narrow a source

Operations on a source that has a service keep only those operations of that service:

```powershell
./tools/Set-AuditSearchSource.ps1 -SqlServer sql01 -SourceKey SharePoint -Operations 'FileDownloaded,FileUploaded,FileDeleted,SharingSet,AnonymousLinkCreated'
```

To leave out accounts or operations without narrowing the search, add an exclusion rule in Admin > Sources
instead. To bring back SharePoint's system accounts, remove their two rules there.

### Keep one source for fewer days

```powershell
./tools/Set-AuditSearchSource.ps1 -SqlServer sql01 -SourceKey SharePoint -RetentionDays 14 -DeleteOlderRecords
```

The database's `RetentionDays` is the outer limit: a source can be kept for fewer days, never more. For 30 days of
SharePoint and 90 of the rest, set the database to 90 and SharePoint to 30. The tool takes 1 to 30, and more with
`-OverrideIntakeLimit -OverrideReason '<why>'`; 0 takes the source's own value away. Admin > Sources > Days kept does the
same. The next purge deletes what is past it, so a value shorter than now has to be confirmed: `-DeleteOlderRecords`
here, a second button on the page. Without it the tool says about how many records would go and changes nothing.

### Turn a source off or on

```powershell
./tools/Set-AuditSearchSource.ps1 -SqlServer sql01 -SourceKey Dataverse -Disable
```

Admin > Sources does the same.

## What happens when you add or change a source

- **A source added or switched on, and never loaded, starts 7 days back**, at the next scheduled run, oldest first,
  taking turns with the other sources (nearer, where the first load or the retention is set shorter). With the tool,
  `-StartDaysBack 1` to `7` chooses the day. More, up to the days records are kept, needs `-OverrideIntakeLimit
  -OverrideReason '<why>'`, which is written to the access log (Admin > Log). It draws on the same allowance of audit searches (100 in any 24 hours by default). Add one source at
  a time and let its first load finish: Admin > Health shows "Data ends" reach the present.
- **Its fields appear by themselves.** The source gets a table `shred.<SourceKey>`, and every value in its
  records' JSON, at any depth, becomes a column as it is first met; each list becomes a table of its own. Admin > Fields lists them; the search form's field filter
  searches them. Nothing has to be declared.
- **The search form's fixed columns may be empty for it.** Item and Location are read from a fixed list of
  element names (`audit.fnShredAuditRecord`), written for SharePoint and Power Platform. A new workload's records
  are still searchable by time, user, operation, IP, record id, object text and any field by name.
- **A changed filter applies from the source's next load.** It does not go back for records the old filter left
  out, and does not delete records already stored: those age out with retention.
- **A source with record types takes one service at most**, and a source must have at least one filter. The tool
  refuses anything else and says why.
- **Size.** Exchange and Entra ID produce many records in most tenants. Read the sizing table in
  [DEPLOYMENT.md](DEPLOYMENT.md) before switching on either.
