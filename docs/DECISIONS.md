# Decisions

What was decided, by whom, and what it changes. A decision is changed here first, then in the code.

## Asked and answered (2026-12-16)

| # | Question | Answer | What it changes |
|---|---|---|---|
| 1 | How much of Power Platform? | **All of it**: Power BI, Power Apps, Power Automate, Copilot Studio, Power Pages, Dataverse and administration. | Four Power sources in `audit.Source`, each switchable. |
| 2 | Which SharePoint records are "relevant"? | **All but system noise**: every SharePoint record, OneDrive left out, less the system accounts. | The SharePoint source keeps only service = `SharePoint`; `audit.ExclusionRule` starts with `app@sharepoint` and `SHAREPOINT\system` and is edited in Admin > Sources. |
| 3 | Where does it run? | **As the Copilot app does**: Windows Server, IIS with Windows single sign-on, SQL Server, a gMSA, a scheduled task. | The installers and the site's sign-in. |
| 4 | Who may search? | **Two roles, searches logged**: Searcher (search, open a record, export) and Admin (the same, and settings, access and health). Granted to named accounts or AD groups. The first administrators are in the site's configuration file. Every search and export is logged. | `app.RoleGrant`, `app.AccessLog`, the Admin pages. |

## Changed later the same day (2026-12-16)

| # | Instruction | What it changes |
|---|---|---|
| 5 | **Get all data for the last 6 months; there may be hundreds of millions of records.** This replaces the 30 days first asked for. | `RetentionDays` defaults to 180, which is also the longest Purview keeps these records, so the store holds everything Purview has. The first load is cut into loads of about 5 million records, oldest first, one a source in turn. Sizing and the first load's duration are in DEPLOYMENT.md. *(Changed in 1.2.0: a new database keeps 30 days and starts 7 days back; 180 needs an override.)* |

| 6 | **Shred the JSON, and add columns by themselves when a record carries an element the shredded tables do not have.** | One shredded table a source (`shred.<SourceKey>`), one column a value, listed in `audit.ShredField`. A load's new values become columns before it is merged. |
| 7 | **Shred the nested objects too, not just top-level.** | Objects are followed to their plain values, each a column named by its path. Lists are tables, one row per item, keyed by record and position; a list in a list is a table again. Listed in `audit.ShredTable`. Replaces "top-level elements only" in number 6. |

| 8 | **Provide sophisticated search and filtering based on each interaction type, in human language rather than Purview's JSON terms.** | A catalog of activities (`app.Interaction`) in kinds, each with a plain name and a sentence; refine rows offered per kind under plain labels (`app.InteractionFilter`, `app.FieldLabel`), with ten operators; coded values in words (`app.ValueLabel`); counts beside the results; saved searches; Admin > Activities and labels to change any of it. |

Assumed in building number 8, not asked:

- **No script in any page.** The site's content security policy allows none, as before. Choosing a kind shows
  its activities after the next search; refine rows grow by two each search.
- **Kinds are the catalog's**, not Microsoft's record types: "Sharing and access" holds SharePoint's sharing,
  link and access-request operations; Power BI has its own "Sharing and access".
- **Counts come from the latest 20,000 matches.** Exact counts over hundreds of millions of rows would cost more
  than the page.
- **A saved search belongs to the person who saved it**, by SID. There is no sharing of saved searches.
- **The catalog ships with the application and an admin's change wins.** A re-run of the installer adds what is
  missing and updates only rows nobody changed. A refine row an admin removes is hidden, not deleted, so it
  does not come back.

Assumed in building numbers 6 and 7, not asked:

- **A list is a table, not numbered columns.** `ExtendedProperties_0_Name, ExtendedProperties_1_Name ...` would
  add columns for as many items as the longest list ever met, and a search would have to name every one. A
  table keeps one column a value, and a search matches when any item has it.
- **An object has no column of its own**, only its values do: the raw record keeps the object whole. A path seen
  as a plain value in some records and an object in others gets both.
- **16 levels at most.** Deeper objects and lists stay in the raw record and are listed as skipped.
- **One record table a source**, not one wide table: SharePoint and Power BI records share few elements.
- **Every column is text** (`NVARCHAR(MAX)`). An element's type can differ between records, and a column's type
  cannot be changed cheaply once hundreds of millions of rows have it.
- **400 columns a table** (`MaxShredColumns`, never more than 1,000, which is near SQL Server's own limit) and
  **50 tables a source** (`MaxShredTables`, never more than 500). What is past that stays in the raw record and
  is listed as over the limit in Admin > Fields.
- **Tables and columns are never dropped or renamed.**
- **No shredded column is indexed.** A search by field reads every record the other filters leave.

## Assumed, not asked

Each of these was chosen to keep the build moving. Say so if one is wrong; each is one place in the code.

| Assumption | Where it lives |
|---|---|
| The names: application "Purview Audit Search", database `PurviewAuditSearch`, schemas `audit` and `app`, database role `AuditSearchWebApp`, scheduled task "Purview Audit Search load". | Installer defaults. The database name is a parameter; the rest are fixed. |
| "Razor aspx" means ASP.NET Core Razor Pages (`.cshtml`), as the Copilot dashboard is built. Web Forms (`.aspx`) is a different, older framework and was not used. | `web/AuditSearch` |
| The 180 days are counted from the time of the event (`CreationTime`), in UTC, not from when the record was loaded. A record loaded on day 179 of its life is deleted a day later. | `audit.RetentionCutoffUtc()` |
| Retention can be set from 1 to 180 days. 180 is how long Purview keeps a record under Audit (Standard). Tenants with Audit (Premium) keep some records a year; this app does not load past 180 days. Over 30 days needs an override since 1.2.0. | `RetentionDays`, Admin > Sources |
| Times are shown in UTC until a reporting time zone is set. Storage is always UTC. | `ReportingTimeZone`, Admin > Sources |
| The load runs every 6 hours and re-reads the last 24 hours each time, because Purview can deliver a record hours after the event. Records are therefore up to about 6 hours behind, plus Purview's own delay. | `-EveryHours`, `LookbackHours` |
| A load's windows are merged while the rest still download: a window that has landed is looked through for new fields, and rounds of such windows (100,000 records, or a minute's wait) are merged, each in its own transaction. The merge at the end has only the last windows left. The cost: a load no longer arrives all at once. Its records become searchable round by round, and a load that fails part-way leaves the rounds already merged, which its next run finds already held. `MergeDuringDownload` = 0 goes back to one merge. |
| The load engine reads each record's searchable fields and counts its JSON elements as it downloads, in place of SQL Server decompressing and parsing every record again at the merge. A record it is not sure to read exactly as SQL Server would (a key written twice, a value that is not text, text no printable ASCII character is in, a `PropertyCollection`) is left to SQL Server, as before. |
| Lists are read from each record once. A source's list tables (SharePoint has 27) each used to decompress and parse every record of the load to find the few that hold the list. |
| Statements that decompress and parse every record ask for a parallel plan (`ENABLE_PARALLEL_PLAN_PREFERENCE`): the optimizer costs them as cheap and runs them on one core otherwise. The database's MAXDOP still rules, so a server kept at MAXDOP 1 needs `-DatabaseMaxDop` to gain from it. |
| A new database is split by day (since 1.2.0; `-NoPartitionByDay` leaves it unsplit). An existing one is split only when its owner says so: it rebuilds every index, and it changes what a record is. An index of a partitioned table must hold the partitioning column to be emptied by partition, so the unique index on RecordId becomes (RecordId, CreatedUtc), and the merge takes a record as already held when the same RecordId at the same time is there. Purview does not move a record's time; a RecordId delivered again under another time would be stored twice. The purge falls back to deleting rows when it cannot have a table to itself within a minute. |
| A load does not search hours that will have expired by the time it is merged: its start moves forward by the time the source's last load took, 12 hours at most. |
| A busy source, one whose last load averaged 1 million records a day or more, re-reads 6 hours instead of 24. At 4 million records a day and a run every 6 hours, 24 hours read 20 million records a day to keep 4 million; 6 hours read 8 million. The price: a record Purview delivers more than 6 hours late is missed for a busy source. Set `BusyLookbackHours` to 24 to read the full day again, or `BusyRecordsPerDay` to 0 to turn it off. | `BusyLookbackHours`, `BusyRecordsPerDay` |
| The load uses at most 100 audit-search submissions in any 24 hours. Microsoft allows about 200 for the whole tenant, and the Copilot app draws on the same allowance. This is what sets how long the first load takes; DEPLOYMENT.md says when to raise it. | `MaxSubmissionsPer24h` |
| An audit search is sized to hold 1 million records. The day's searches are what a big first load waits for, so a search carries as much as Microsoft's documented limit of a million a search allows; at half of that, the same records took twice the searches. The price: a search that turns out larger than planned is over the limit more often, and is then searched again as two halves, which costs three searches for its hours. Set `RecordsPerSearch` lower (500,000 is what it was) where the log shows many searches "split". | `RecordsPerSearch` |
| A download is judged by what the source's record counts usually come to. Microsoft's count for a search is approximate, and for some sources runs high by a steady share (SharePoint on one tenant: downloads came to about 70% of it, search after search). A download under 85% of the source's usual share is searched again as two halves; the share is learned from the searches kept, starts from one search downloaded alone, and is never believed under 40%. The price: a source that truly lost the same share of every download would be taken as one whose count runs high. Since 1.2.0 the share is kept for each hour of the day too, because quiet hours come nearer to their count than busy ones. | `ReportedCountRatio.<source>`, `ReportedCountRatioByHour.<source>` |
| A search first looks for its matches through the columnstore index, and reads the record table backward only when it has found them to be many. Reading backward from the newest record is instant when matches are everywhere and reads the whole table when they are few or none, and nothing says beforehand which it is: a search for one site that matched nothing took 23 s on 30 million records and timed out on more. The look costs a busy search a few tenths of a second. | `@Probe`, `@SortMax` of `app.usp_SearchAuditRecords` |
| The search form's From and To can be typed into under any time range. Dates changed there are the ones searched, and the search shows "Custom" (decided in 1.1.16; before, a style sheet kept them out of reach unless "Custom" was chosen). | `SearchCriteria.Normalized` |
| The search form opens on "Custom" with the last 24 hours filled in. Dates and times are two boxes each: the browser's date box, and a list of times in steps of 5 minutes on the 24-hour clock. The browser's own date-and-time box shows AM and PM as the computer is set, which a page cannot change. A quick range reaches outward to the nearest step, up to 5 minutes more at each end. A link that holds a time between two steps keeps it. | `SearchCriteria.MinuteStep` |
| One box takes a site, a workspace or an environment. A Dataverse environment's address is told by its host (`*.crm*.dynamics.com` and the government and China clouds') and searched as one more refine row on `InstanceUrl`, by its start; anything else is searched as the place. Only Dataverse records hold it, so that service is chosen when none is. | `SearchCriteria.Normalized`, `AllFilters` |
| The access log is kept 365 days, and never less than 30. | `AccessLogRetentionDays` |
| A separate app registration from the Copilot app's, with only `AuditLogsQuery.Read.All`. No script creates it; DEPLOYMENT.md has the steps. | docs |
| Admin includes everything a Searcher does. An administrator's searches are logged like anyone's. | `AccessRules` |
| Nobody can "view as" another person, in any environment. | Not built |
| The site cannot read the records table. It can only run the search procedures, so every read goes through the retention rule. | `AuditSearchWebApp` grants |
| No Power BI model, no API, and no mail to the people who search. The request was for a search page. Since 1.2.0 the load can mail an alert to whoever runs it. | Not built |

## Hypotheses about Microsoft's data

Except where it says so, none of these has been checked against a live tenant. Each is checked in the
first-install steps in DEPLOYMENT.md, and each can be corrected in `audit.Source` without a code change, except
the last.

1. OneDrive records carry a service of `OneDrive`, not `SharePoint`, in the audit search's result. **Checked in
   1.1.17 on one tenant, and only partly true.** In an unfiltered 7-day sample (13,869 records), 3,818 records
   carried `OneDrive`, nearly all on personal sites; but 76 of the 3,190 records labelled `SharePoint` (2.4%)
   were on a personal site too, with service, workload and record type all `SharePoint`. A search for service
   `SharePoint` returns those and none labelled `OneDrive`, so the merge's service test alone left OneDrive
   activity in. The source now also leaves out records whose site is on the tenant's `-my.sharepoint` host
   (`ExcludePersonalSites` in `audit.Source`, on for SharePoint).
2. The record-type names the audit search accepts for Power Platform: `PowerAppsApp`, `PowerAppsPlan`,
   `PowerAppsResource`, `MicrosoftFlow`, `PowerPagesSite`, `PowerPlatformAdminDlp`,
   `PowerPlatformAdminEnvironment`, `PowerPlatformAdministratorActivity`, `PowerBIAudit`, `PowerBIDlp`, `CRM`.
3. Record-type searches are sent to the beta endpoint, as copilot-audit-backfill does; service searches to v1.0.
4. Copilot Studio records are found by a fixed list of 14 operation names (`BotCreate`, `BotDelete`, `BotUpdateOperation-BotPublish` and the rest, in `audit.Source`). An operation Microsoft adds later is not loaded until it is added to the list.
5. The JSON field names the search columns are read from (`ObjectId`, `SourceFileName`, `SiteUrl`, `ClientIP`,
   and the Power Platform equivalents) in `audit.fnShredAuditRecord`. A field read from the wrong name leaves a
   search column empty; the raw record is still stored whole and still found by record id, user, operation and date.

## Decided in 1.1.14 (2026-12-21)

1. **Person is the `UserId` inside the record.** The audit search's own user value is a directory id for most services and SharePoint's membership key for SharePoint; the record's `UserId` is what Purview shows and what people search by. The search's value is the fallback.
2. **A stop is asked through the database** (`StopRequested` in `audit.PipelineSetting`), not by a signal to the process: it works from another window or server, and the load honors it only where nothing is lost. A request left by a run that had ended is cleared at the next start.
3. **The site never queues behind a load.** Read-committed snapshot is turned on by the installer and, since it can be left off, by the pipeline at its start; where it is off, a page waits 5 seconds for records and then says why.
4. **A heavy search is offered to the background, not sent there.** Opening a page starts no work: the person presses the button.
5. **The site index is keyed on the first 400 characters of the site** (`LocationKey`, a computed column): an index key holds 1,700 bytes and a Location may be 1,000 characters.
6. **`production.settings.psd1` holds no secret** and is not in source control; it is read as data (`Import-PowerShellDataFile`), never run.

## Decided in 1.1.17 (2026-12-28), from a measured load

| # | Decision | Why |
|---|---|---|
| 1 | **The load chooses the size of a search, where `RecordsPerSearch` is `Auto`, 0 or not set.** It aims for up to 12 searches a load (what runs at once), spends at most half of the day's searches that this load's share of the day allows, and stays between 100,000 and 1,000,000 records a search. | Measured: loads sent as one search ran at 0.8 to 1.0 million records an hour, loads of 7 to 11 searches at 1.65 to 1.84 million, with 28 of 180 daily searches in use. An installation that has a number stored keeps it: the choice is only made where nobody made one. |
| 2 | **A search's length comes from the busiest of the source's loads in the 14 days before the load's range**, not the last load, and the busiest counts for at most three times the second busiest. | A weekend load sized Monday's searches ten times too long. Sizing too short costs a few searches; too long costs a search over Microsoft's record limit, thrown away and searched again. |
| 3 | **The stored share of Microsoft's count carries the weight of 2,000,000 records** when a load starts. | Two quiet-hour searches at 97% and 83% moved the expected share from 63% to 87%, and a normal search was then judged short and searched again as halves. |
| 4 | **A personal (OneDrive) site is told by its host**, `-my.sharepoint` before the first `/` of the record's site (or of its item when it has no site), not by service, record type or operation. | Nothing else in the record tells them apart (hypothesis 1 above). A team site whose file name holds those words is kept. |
| 5 | **Rules for noisy activities are shipped off.** | What is noise is the customer's call: `PagePrefetched` and the `...Extended` activities were about 12% of SharePoint on one installation, `ApiEndpointCallEvent` 87% of Power Platform. Purview's search cannot leave them out, so a rule saves merge time and storage, not download time. |
| 6 | **Removing records already held is a procedure a database owner runs** (`audit.usp_RemoveLeftOutRecords`), report first, never the site or the load. | It deletes records for good. It refuses while a load is unfinished. |
| 7 | **The search index is tidied with a plain `REORGANIZE` after a load**, only when 20 or more small row groups are there and at least 10 more than the last tidy left, and by the load itself only while the index holds under 50 million records (above that by hand, or with `TidySearchIndex` = 1: its time there was not measured). | Tried: 12 loads of 50,000 rows left 12 small row groups; a plain reorganize joined them into 2, online. The count it left is kept so a tidy that cannot improve things is not run after every load. |
| 8 | **The installer sets the growth step only on a database it creates**, and says what to run on an existing one. | Changing a running database's files is the owner's call. |
| 9 | **Not built, by decision:** letting the merge keep up with the download during a backfill, reading back fewer hours, making little-used indexes optional, a columnstore for the big field table, and not splitting Power Platform's name-and-value list. | Each needs measurements that do not exist yet; the list on the 1.1.16 release says which. *(Taken up in 1.2.0, below.)* |

## Decided in 1.2.0 (2026-12-29)

| # | Decision | Why |
|---|---|---|
| 1 | **Intake rules: 30 days kept and a first load of 7 days, unless overridden.** They are what a new database gets, and what the installer, Admin > Sources and the source tool hold a change to. An override is logged, with the reason. A value already stored is not judged. | Holding more, or reaching further back, is a choice someone makes and gives a reason for. An upgrade must not change what an installation chose. |
| 2 | **A source's own retention can only be shorter than the database's.** | One outer boundary keeps the load, the search and the emptying of whole days simple. |
| 3 | **OneDrive, Teams, Exchange and Entra ID ship switched off, and so do the rules for their noisy activities.** | They can be larger than everything else held, and some of the noisy activities are what an investigation reads. |
| 4 | **The merge's working tables are made before its transaction.** | Made inside it and filled on several cores with large values, the threads of one query waited for each other: the deadlock on "communication buffer". The retry on one core stays, in case there is another cause. |
| 5 | **A purge is stopped by a request it reads between batches**, and whether one runs is asked of an application lock (`AuditSearch.Purge`), not of a table. | Nothing is undone, and a session that dies cannot leave the lock set. |
| 6 | **The day's searches are shared half by need**, half evenly. | A busy source needs more of them; a quiet one must never be left with none. |
| 7 | **`AdaptiveLookback` is off, and only says what it would do.** | Reading back less can miss a record that comes later than any before it. |
| 8 | **Dropping indexes, columnstore field tables and lists left unsplit are choices, each with a report first.** | They were measured on one installation or on a small table. What is unused there may be used elsewhere. |
| 9 | **A keyword is searched in the background only**, over 31 days at most. | It unpacks every record in its range. In the page it would run out of time. |
| 10 | **Alerts store no password.** Mail goes without a sign-in, or as the job's own account to one server that the job server's administrator names; the site cannot name it. | Nothing here stores a password: the load signs in with a certificate, the site with Windows. If the site could name the server, whoever administers it could have the job's account sign in to a server of their own. |
| 11 | **A shorter retention is confirmed, with the number of records it deletes**, in the site, the installer and the source tool. | The deletion is for good. |

## Decided in 1.2.1 (2026-12-31)

| # | Decision | Why |
|---|---|---|
| 1 | **Statistics are refreshed in the background only where the refresh can wait at low priority** (SQL Server 2022 and later). Before that the query that needs a refresh does it. | A purge stood still for hours beside index maintenance on one installation. Reproduced here: a background refresh waited for the maintenance, and every purge batch and search behind the refresh. A wait now and then is better than a stop. The installer sets it on every run, also where someone had set it otherwise: it cannot tell its own earlier setting from theirs. |

### Looked into, not built: the Management Activity API

Read from Microsoft's documentation only. Nothing was tried against a tenant.

**The idea.** Take each day's new records from the Office 365 Management Activity API, which hands over everything new
without a search, and keep the audit search for first loads and gaps. The daily load would then no longer use the
day's allowance of searches.

**What stands against it**

- **No filter.** Content comes in five types (`Audit.SharePoint`, `Audit.Exchange`, `Audit.AzureActiveDirectory`,
  `Audit.General`, `DLP.All`). Power BI, Power Platform, Dataverse and Copilot Studio are in `Audit.General`, which has to
  be downloaded whole.
- **Seven days at most**, and nothing from before the subscription was started. First loads and longer gaps stay with
  the audit search.
- **No order, no "complete up to here", and duplicates are to be expected.**
- **A second permission** (`ActivityFeed.Read`, with admin consent) and a second token.
- **Whether its record id is the audit search's record id is not documented.** Microsoft says the two return the same
  data, but nowhere that the ids are equal. This application tells records apart by that id, so if they differ, every
  record would be stored twice.

**Before it is built**, a prototype on one tenant has to show, for one day and one source: that the ids are equal, that
neither side lacks records the other has, how late records arrive, and how much of `Audit.General` is wanted.

Sources: [API reference](https://learn.microsoft.com/office/office-365-management-api/office-365-management-activity-api-reference),
[schema](https://learn.microsoft.com/office/office-365-management-api/office-365-management-activity-api-schema),
[troubleshooting](https://learn.microsoft.com/office/office-365-management-api/troubleshooting-the-office-365-management-activity-api),
[Graph `auditLogRecord`](https://learn.microsoft.com/graph/api/resources/security-auditlogrecord?view=graph-rest-1.0).

## Asked and answered in 1.1.16 (2026-12-23)

| # | Asked for | What it changes |
|---|---|---|
| 1 | **An export of up to 1,000,000 records, and 25,000 with the raw JSON.** | `MaxExportRows` ships at 1,000,000 (it was 50,000; 1,000,000 was already its ceiling). The raw JSON export has a setting of its own, `MaxExportRawRows`: 25,000, which is also its ceiling, and never more than `MaxExportRows`. A value out of range is brought into range. |
| 2 | **Time range becomes "Custom" when From and To are set.** | From and To can be typed into under any time range; dates changed there are searched, and the search shows "Custom". With no script the list cannot change while the person types: it shows "Custom" once the search has run. |
| 3 | **Kind of activity lists only the kinds of the service chosen.** | The page sends every service's kinds; the style sheet shows only the chosen service's, as it is chosen. A kind of another service sent all the same is dropped, as before. |
| 4 | **"Refine by anything in the record" can be folded away**, like "By Purview's own terms". | It is folded until a refine row is used. |
| 5 | **Access for everyone who reports to a leader, directly or through others.** | A third kind of grant, **All users under**, beside Person and Group (`Org` in `app.RoleGrant`), with one role of its own, **Researcher**: the person named and everyone who reports to them may do what a Searcher does. It never gives Admin. Person and Group keep the roles Searcher and Admin, and someone who holds one of those can be a Researcher too. |

Assumed in building number 5, not asked:

- **The reporting line is Active Directory's Manager field.** The site signs people in by their Windows SID, and the directory gives the SID of each manager, so nothing has to be matched by name or mail address. Microsoft Entra ID would have needed a second permission with admin consent (`User.Read.All`) and a secret or certificate on the web servers. If managers are kept only in Entra ID or an HR system, this does not see them.
- **The line is walked upwards from the person at sign-in**, a few reads each, and remembered 10 minutes. The alternative, a stored list of everyone under each leader, would be out of date between runs.
- **The leader is included**, and disabled accounts are not counted.
- **When the directory does not answer, a grant to an organization lets nobody new in.** People with a grant of their own are not affected.
- **A person let in this way sees every record**, as every Searcher does. Limiting a person to their own organization's records was not asked for and is not built.
