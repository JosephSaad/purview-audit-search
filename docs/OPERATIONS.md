# Operations

## What runs, and when

| What | When | Where to look |
|---|---|---|
| The scheduled task **Purview Audit Search load** runs `Invoke-AuditSearchPipeline.ps1` | Every 6 hours | Admin > Health; the task's last result; the log folder |
| Step 1, Load: each enabled source, from where it ended, less up to 24 hours for records Purview delivered late, to the start of the current hour. A source far behind is brought up oldest first in loads of about 5 million records. No new load starts after 5 hours. | | |
| Step 2, Purge: deletes records older than the retention boundary, and for a source with a retention of its own, older than that. Runs even when the load failed. It deletes in batches, each kept as it is made; on a database split by day it empties the days past the boundary whole. Admin > Health shows how far it has got and how it ended: Completed, Stopped, Failed or Abandoned (its session was lost). One purge runs at a time: a second is refused. | | |
| Step 3: deletes access-log rows older than 365 days | | |
| At the end: sends alerts, where an address for them is set ("Alerts" below) | | |

The task exits 1 when any step failed. A failed run needs nothing from you unless it fails twice: the next run
resumes the unfinished load first. A run still going when the next is due is left to finish; the task is stopped
after 20 hours.

Records appear up to 6 hours after the event, plus Purview's own delay, which Microsoft gives as 60 to 90 minutes
for most services and up to 24 hours for some.

## The site

| Page | Who | What |
|---|---|---|
| Search | Searcher, Researcher, Admin | When, What happened (workloads, activity group, the activities to tick, record types), Who and where (up to 50 users, separated by commas), a keyword anywhere in the record (background export only), under the names Purview's own audit search uses, and, with one workload ticked, up to 10 refine rows over anything in the record, each under a plain label. Results read as sentences, with counts by activity group, activity, user and place beside them that narrow the search. Save a search under a name. Export to CSV, now or in the background. |
| My exports | Searcher, Researcher, Admin | The viewer's own background exports: waiting, running, ready to download (kept 24 hours), or why one did not finish. Download, cancel or delete. |
| Record | Searcher, Researcher, Admin | One record: what happened as a sentence, every value under its label, and the raw JSON |
| Admin > Activities and labels | Admin | What each activity is called, its kind and its sentence; the refine rows each kind offers; the label of each value and coded value. Lists operations held but not named. Leaves an activity out of the lists. Changes are kept when the installer runs again |
| Admin > Health | Admin | Each source's last load and position, rows per source, what was left out and why, the last runs and purges. While a load runs, "Load in progress": records written, searches used, time left. While a purge runs, its progress and **Stop after this batch**. The page does not update by itself: reload it |
| Admin > Sources (its title is "Sources and retention") | Admin | Turn a source on or off; the days each source is kept; exclusion rules; retention; how far back a first load starts; the reporting time zone |
| Admin > Load settings | Admin | What the load asks of Microsoft, how far it reads back, and the alerts: each setting with its help, default and range. A change is logged with the old and the new value; the load reads it at the next run, the alerts at the end of a run |
| Admin > Fields | Admin | Every value found in each source's JSON at any depth, by table: its path, its column, and when it was first seen |
| Admin > Access | Admin | Grant or revoke Searcher and Admin, for an account or an AD group; or Researcher to all users under a person |
| Admin > Log | Admin | Who searched for what (how many it found, which page they saw), opened which record, exported how many rows, and who was refused |

Every search, record opened and export is logged before the result is served. The log holds what was asked for
and how many records it found and showed, not the records themselves. When the log cannot be written the site answers 503 and shows nothing.

A CSV export holds at most 1,000,000 rows (25,000 with the raw JSON) and says so in its last line when it stops there.
A result of 100,000 records or more is offered as a background export only (My exports has the file when it is ready):
`BackgroundExportRows` in the site's `appsettings.Production.json`, 0 to offer the direct download for every size. A
direct export that turns out to reach it, or that outlasts the page's time limit, is put in the background by the site,
and My exports says why.
The limits are `MaxExportRows` (1 to 1,000,000) and `MaxExportRawRows` (1 to 25,000, and never more than
`MaxExportRows`) in the site's `appsettings.Production.json`; recycle the app pool after a change. A value out of range
is brought to the nearest allowed. The rows are written to a temporary file in the app pool's temp folder as they
arrive, the export is logged, and the file is sent and then deleted, so a large export needs free disk space there (a
million rows is a few hundred MB; 25,000 with the raw JSON up to about 250 MB), not memory. An export may run five
times `SearchTimeoutSeconds` (300 seconds by default): a big one is better run in the background (below), where the
limit is an hour.

**Background exports.** "Export in the background" (beside the export links, and offered when a search runs out of
time) runs the same search and the same CSV on the server, without the page's time limit: up to
`BackgroundExportTimeoutSeconds` (3,600). Its time range is fixed when it is asked for. The file is kept, compressed,
in the database (`app.ExportJob`) for `ExportKeepHours` (24) and downloaded from My exports by the person who asked,
and only them; asking, downloading and cancelling are each logged. A person may have 3 waiting or running at once.
Each web server runs one at a time; a job whose server stops is run again (up to 3 tries). Rows of `app.ExportJob`
are deleted after 30 days.

**Keyword Search** looks for text anywhere in the record. No index helps it: it unpacks every record the other filters
leave, 47,000 to 80,000 a second as measured on eight cores, so it runs only as a background export, for an hour at
most: some 170 to 290 million records. At 12 million records a day that is about two weeks, not the 31 days allowed.
It takes 3 to 150 characters and a time range of at most `KeywordSearchMaxDays` (31; 1 to 180, in the same file). Narrow
it with a workload, a user or a shorter range.

## Routine tasks

| Task | Do this |
|---|---|
| See where each source stands | Admin > Health, or `./Invoke-AuditSearchLoad.ps1 -SqlServer sql01 -Database PurviewAuditSearch -Status` |
| Run a load now | Start the scheduled task, or `./Start-AuditSearch.ps1` (the first time with the values, which it keeps in `production.settings.psd1`: `./Start-AuditSearch.ps1 -SqlServer sql01 -Database PurviewAuditSearch`), or `./Invoke-AuditSearchPipeline.ps1 -SqlServer sql01 -Database PurviewAuditSearch` |
| Stop a running load without losing work | `./Start-AuditSearch.ps1 -Stop` from another window. A download stops within seconds and the next run resumes it; a merge finishes first. Ctrl+C during a merge throws the merge away |
| Upgrade the job server's scripts | From the new release's folder, between runs: `./tools/Update-AuditSearchJobServer.ps1 -Source . -Destination <installed folder>`; `-WhatIf` first shows what would change. [DEPLOYMENT.md](DEPLOYMENT.md), "Updating", has the order of the three parts. A file `UPGRADE-NOT-FINISHED.txt` in the installed folder means an upgrade stopped part-way and no run can start: run the tool again |
| Check the load's sign-in | As the task's account: `./tools/Test-AuditSearchSignIn.ps1 -SqlServer sql01 -Database PurviewAuditSearch`. Each check prints OK, WARN or FAIL; it exits 1 when one failed. It creates no search and loads nothing |
| Be told when a run fails or falls behind | Admin > Load settings > Alerts. See "Alerts" below |
| Stop a running purge | Admin > Health > **Stop after this batch**, or `./tools/Stop-AuditSearchPurge.ps1 -SqlServer sql01 -Wait`. It ends after the batch in hand as Stopped; what it deleted stays deleted and the next purge carries on. "Take the request back" on the page, or `-Cancel`, withdraws it. While whole days are being emptied or counts finished the request is not read: those steps take moments. Do not close its window instead: that works, but the purge shows no end until the next one marks it Abandoned |
| Run a purge by hand | `EXEC audit.usp_PurgeAuditSearch;` counts and deletes nothing, `EXEC audit.usp_PurgeAuditSearch @WhatIf = 0;` deletes. With `sqlcmd`, add `-I`. It is refused while another purge runs |
| Put right the person of records loaded before 1.1.14 | With no load running: `EXEC audit.usp_RepairRecordUser;` counts them, `EXEC audit.usp_RepairRecordUser @WhatIf = 0;` changes them, an hour of records at a time with a line for each, so cancelling loses an hour at most and a rerun carries on. `@StopAfterMinutes = 90` ends it by itself, to fit it into a load's download; `@SourceKey = 'SharePoint'` does one source. It refuses to change anything while a load is unfinished, and stops if one starts; `@EvenWithUnfinishedLoad = 1` is for a load that was stopped and will not run meanwhile. About 13 million records an hour on a server at MAXDOP 8 |
| Stop the site waiting for a merge | The pipeline turns read-committed snapshot on at its start. Admin > Health says when it is off, and the statement that turns it on |
| Load one source | `./Invoke-AuditSearchLoad.ps1 -SqlServer sql01 -Database PurviewAuditSearch -Source PowerBI -TenantId … -ClientId … -CertificateThumbprint …` |
| Give someone access | Admin > Access. Grant an AD group where you can: leavers lose access when they leave the group. |
| Give a person and everyone under them access | Admin > Access > Add a grant, kind **All users under** (its one role is Researcher): give the leader's name or account, choose them if several match, check how many people it reaches, grant. For another domain put it in front (`CONTOSO\Avery Lee`). The leader and everyone who reports to them, directly or through others, may then search **every** record, not only their own organization's. Add as many as needed. An Admin or a Searcher can be a Researcher too. Reporting lines come from the Manager field in Active Directory, read as the site's own account, which needs nothing granted. A change there is followed within about 10 minutes. Whoever can edit that field can bring someone under someone granted |
| Remove someone's access | Admin > Access > Revoke. It takes effect at their next click. |
| Change retention | Admin > Sources. A shorter value asks first: the page says about how many records it would delete, and saves on the second button. It then hides the older records from search at once, and the next run deletes them. Lengthening it does not bring back what was deleted: the load carries on from where each source's data ends. A purge that is running keeps to the longer value from its next batch. `Install-AuditSearch.ps1 -RetentionDays` does the same, and needs `-DeleteOlderRecords` where a shorter value would delete records. More than 30 days needs "Override the limit" ticked and a reason, and both are logged. |
| Keep one source for fewer days than the rest | Admin > Sources > Days kept, on the source's row, or `./tools/Set-AuditSearchSource.ps1 -SqlServer sql01 -SourceKey SharePoint -RetentionDays 30 -DeleteOlderRecords`. The page asks first, as above; without `-DeleteOlderRecords` the tool refuses a value shorter than now, says about how many records would go, and changes nothing. Blank on the page, or 0 in the tool, goes back to the database's. It can never be longer: to keep one source longer, raise the database's retention and shorten the others. The next purge deletes what is past it. Until then a search of that source alone does not show those records; a search of several sources does |
| Choose how far back a first load starts | Admin > Sources > First load, or `Install-AuditSearch.ps1 -FirstLoadDays 7`. It is for sources never loaded; one already loaded is not changed. 0 starts at the retention boundary. More than 7 days needs the override and a reason. **A source switched on or added starts 7 days back at most, even where this is set higher** (next row) |
| Start a new source further back than 7 days | Before its first load: `./tools/Set-AuditSearchSource.ps1 -SqlServer sql01 -SourceKey Teams -StartDaysBack 30 -OverrideIntakeLimit -OverrideReason '<why>'`. It stands in place of the First load setting for that source, and reaches no further than records are kept. Admin > Log shows the override |
| Make a source that is far behind start closer to now | `./tools/Set-AuditSearchSource.ps1 -SqlServer sql01 -SourceKey SharePoint -StartDaysBack 25`, while no load runs. Its next load starts 25 days back; the days before that stay unloaded, what is already loaded stays, and a load of that source left part-way before that point is dropped at the next run. `-StartDaysBack 0` takes it away. Retention is not changed. |
| Let merges and searches use more cores where the server is kept at MAXDOP 1 | `Install-AuditSearch.ps1 -DatabaseMaxDop 8` (0: as the server). It sets this database's own MAXDOP and leaves the server's alone. The installer and each merge's log say how many cores a query may use. |
| Make the purge empty whole days at once, on a database installed before 1.2.0 | `./tools/Convert-AuditSearchToDaily.ps1 -SqlServer sql01`: "Storage of a large database" below. A database created by 1.2.0 or later is split already |
| Merge only when a load has finished downloading, as before | Admin > Load settings > "Merge while the download runs" (`MergeDuringDownload`) = off. By default a load's windows are merged in rounds while the rest download. |
| See what is retrieved | `./tools/Set-AuditSearchSource.ps1 -SqlServer sql01 -List`, or Admin > Sources. [SOURCES.md](SOURCES.md) describes each |
| Add a workload, or change what a source asks for | `tools\Set-AuditSearchSource.ps1`: examples in [SOURCES.md](SOURCES.md) |
| Allow a source more than 400 columns | Not from the site in this version: the setting `MaxShredColumns` in `audit.PipelineSetting`, 1,000 at most. Elements already listed as over the limit stay so |
| Name an operation the search shows in Purview's words | Admin > Activities and labels > Show "Held but not named": give it a kind, a name and a sentence |
| Rename an activity or a kind, or change its sentence | Admin > Activities and labels. A sentence names `{User}`, `{Item}`, `{Location}` or any value as `{field:path}` (the path as Admin > Fields lists it) |
| Offer a value to refine by for a kind | Admin > Activities and labels > Values to refine by. "Not in any record yet" means it finds nothing until a load carries it |
| Leave an activity out of the search's lists, or list it again | Admin > Activities and labels > "leave it out of the lists", "list it again". Its records are still loaded, found and named. Power Platform's `ApiEndpointCallEvent` is left out as shipped |
| Put a word on a coded value | Admin > Activities and labels > Labels: the value's path, the coded value (`2`) and the words (`Admin`) |
| Load Teams, Exchange, Entra ID or OneDrive | Admin > Sources > turn it on, one at a time. Read [SOURCES.md](SOURCES.md) first: Exchange and Entra ID are large, and some of the rules offered leave out evidence |
| Stop loading a source | Admin > Sources > turn it off. Its records stay until they age out. |
| Leave an account's records out | Admin > Sources > add an exclusion rule. It applies to records loaded from then on; records already stored stay until they age out, or until they are removed (next row). |
| Remove records the rules now leave out | A database owner, in SSMS, with no load running: `EXEC audit.usp_RemoveLeftOutRecords;` counts the held records that today's exclusion rules and the personal-site setting leave out, by source and reason, and deletes nothing. `EXEC audit.usp_RemoveLeftOutRecords @WhatIf = 0;` deletes them for good, with their field rows and daily counts, 50,000 at a time with a line for each batch, so cancelling loses one batch and a rerun carries on. `@SourceKey = 'SharePoint'` keeps it to one source, `@What = 'PersonalSites'` or `'Rules'` to one kind, `@StopAfterMinutes = 60` ends it by itself. It refuses while a load is unfinished. Take a backup first: nothing brings the records back but loading them again, while Purview still has them. Its time on hundreds of millions of records has not been measured |
| Leave out, or keep, personal (OneDrive) sites | Admin > Sources, the source's "Personal (OneDrive) sites" column, or `./tools/Set-AuditSearchSource.ps1 -SqlServer sql01 -SourceKey SharePoint -PersonalSites Exclude` (`Include` to keep). From the source's next load |
| Leave out a noisy activity | Admin > Sources > Exclusion rules: the rules shipped off (`PagePrefetched`, the `...Extended` activities, Power Platform's `ApiEndpointCallEvent`, Exchange's `MailItemsAccessed`, five of Teams) can be switched on. Check what each counts first: `tools/measure/Check-RecordsByDay.sql` and Admin > Activities and labels show the records held by activity |
| Let the load choose the size of a search | `./tools/Install-AuditSearchJobServer.ps1 -SqlServer sql01 -RecordsPerSearch 0` (the setting then reads `Auto`), or `tools/measure/Set-RecordsPerSearch.sql` with 0. A new installation starts that way; one that has a number stored keeps it. The load's log says the size it chose and why |
| Tidy the search index, or stop it being tidied | When 20 or more of its row groups are small, a load ends by joining them (`ALTER INDEX ... REORGANIZE`, online), by itself only while the index holds under 50 million records. Above that the load's log says how many are small: run `EXEC audit.usp_CompressSearchIndex @Tidy = 1;` at a quiet time, or set `TidySearchIndex` to 1 in `audit.PipelineSetting` to let every load do it. `TidySearchIndex` = 0 stops it |
| Change the load's schedule or limits | The limits: Admin > Load settings. The schedule, or the limits by command: run `tools\Install-AuditSearchJobServer.ps1` again with `-EveryHours`, `-LookbackHours`, `-BusyLookbackHours`, `-BusyRecordsPerDay`, `-MaxSubmissionsPer24h`, `-RecordsPerSearch` or `-MaxRunHours` |
| See how far the first load has reached | Admin > Health: each source's "Data ends" moves forward from where it started to now |
| Renew the certificate | Create the new one, upload its public key to the app registration, then run `tools\Install-AuditSearchJobServer.ps1 -SqlServer sql01 -CertificateThumbprint <new>`, then check it as the task's account with `tools\Test-AuditSearchSignIn.ps1` |
| Change the first administrators | `web\Install-AuditSearchSite.ps1 -BootstrapAdmins 'CONTOSO\name'` |

## Load settings

Each is on Admin > Load settings and is a row of `audit.PipelineSetting`; one never set has its default. These are the
ones that shape a load:

| Setting | Default | What it does |
|---|---|---|
| `MaxSubmissionsPer24h` | 100 | Audit searches in any 24 hours, 1 to 200. The tenant has about 200 for everyone |
| `RecordsPerSearch` | Auto | Records aimed at per search. Auto: the load chooses |
| `MaxRunHours` | 5 | No new load starts after this many hours. 0: no limit |
| `SearchShareByNeed` | 1 | Under Auto, the day's searches are shared among the sources half evenly and half by the records each brought a day over the last 14 days. 0: evenly |
| `ProbeFirstHours` | 24 | A load at least this long that reaches the present, for a source with under 14 days of loads or whose earlier weeks were busier, sends its newest two searches first and plans the rest from their counts. If they are still running after 60 minutes, the rest is sent. A resumed load does not do it. 0: never |
| `StaggerDownloads` | 1 | With more searches downloading than streams, the streams go first to the searches furthest along, so that they finish one after another and can be merged. 0: shared evenly |
| `MergeDuringDownload` | 1 | Merges in rounds while the rest downloads. 0: one merge at the end |
| `LookbackHours` | 24 | Hours read again at every load, for records Purview delivered late |
| `BusyLookbackHours`, `BusyRecordsPerDay` | 6, 1,000,000 | The same for a source that brings at least so many records a day |
| `AdaptiveLookback` | 0 | 1: a busy source reads back only as far as late records were found in the last 14 days, plus `AdaptiveLookbackMarginHours` (1) and never under `AdaptiveLookbackFloorHours` (2); the full span is still read once a day. When late records are found in the oldest hour read, the next load starts where the full span would have (`ReadBackFrom.<source>`, a row the load keeps itself). It needs 7 days of measurements. **A record later than any seen can be missed**: leave it off until the load's log has shown for a week or more what each read-back brings |

A few are not on the page: `CompressSearchIndex` and `TidySearchIndex` (above), `MaxShredColumns` and
`MaxShredTables` (below), `AccessLogRetentionDays` (365), and `SourcesFiledByOperation` ([SOURCES.md](SOURCES.md)).

**What the load's log says about them**

- `the 6 h read back added 1,714 record(s) the load before had not seen` is what reading back was worth. If it adds
  none for many days, it can be shorter.
- `AdaptiveLookback is off. On, this load would read back 4 h in place of 6 h` is what that setting would do.
- `N hour(s) of the day have a share of their own` is the kept share of Microsoft's count, by hour. A download is held
  against the share of its own hours where enough has been counted, and against the source's one share elsewhere.
- `Kept, as searches of these hours usually come to 60% of their count; the source as a whole comes to 80%` is a
  warning: the download is short by the source's share, though not by that of its hours. If the same hours show it at
  every load, compare one of them with Purview's own export.
- `Kept: it crosses quiet and busy hours` needs nothing from you.

## Alerts

At the end of a run the pipeline sends an alert when:

- a step of the run failed (each step counts on its own, so a purge that begins to fail while the load goes on failing
  is sent too);
- a source's data ends more than `AlertBehindHours` (48) back;
- a data or log file that cannot grow is `AlertFileFullPercent` (90) full;
- a file that can grow is on a disk with under `AlertDiskFreeGB` (10) free. This check needs `VIEW SERVER STATE`
  (`VIEW SERVER PERFORMANCE STATE` from SQL Server 2022) for the load's account; without it the log says it was skipped.

0 turns any of the last three off. Set at least one address in Admin > Load settings, or nothing is sent:

- **A webhook** (`AlertWebhookUrl`). It is sent JSON with one field, `text`, as Slack and a Teams incoming webhook take
  it. For a Teams workflow set `AlertWebhookFormat` to `card`. It has to start with `https://`, and a redirect counts as
  a failure. The address is a secret: the page shows only its host once it is set, and it is not written to the access
  log.
- **Mail** (`AlertSmtpServer`, `AlertSmtpFrom`, `AlertSmtpTo`), on port 25 with no encryption and no sign-in unless
  changed (`AlertSmtpPort`, `AlertSmtpTls`). For a server that wants a sign-in, an administrator of the job server names
  it: `./tools/Install-AuditSearchJobServer.ps1 -SqlServer sql01 -AlertMailSignInServer smtp.contoso.com` (`None` takes it
  away). The run then signs in as its own Windows account, to that server only and only with `AlertSmtpTls` on. The
  page shows this and cannot change it. No password is stored.

The same condition is not sent again for `AlertRepeatHours` (24) while it lasts; once it has cleared, the next time is
sent at once. An alert that cannot be sent is written to the run's log, tried again at the end of the next run, and
never fails the run. Alerts go out after the run has let go of its lock, and a server that does not answer is given up
after 30 seconds. An alert names the SQL Server, the database, the step, the source, the file or the disk, and gives the
start of the error. In the error, ids, thumbprints, accounts, addresses, paths and values SQL Server quotes from records
are masked; a name of another kind can still be in it. The run's log has the full text.

**No alert is sent when the database cannot be reached, or by a task that does not run**: look at Admin > Health now and
then.

## Storage of a large database

Each tool here reports first and changes nothing until told to. Those that change something hold the run lock, so no
load starts meanwhile, and refuse while a run is in progress.

**Split the records by day.** The purge of a database that is split empties whole days in moments, where it otherwise
deletes rows. A new database is split as it is installed. For one that is not, with the scheduled task disabled:

```powershell
./tools/Convert-AuditSearchToDaily.ps1 -SqlServer sql01            # each index and its size, the room needed, what stands in the way
./tools/Convert-AuditSearchToDaily.ps1 -SqlServer sql01 -Convert   # does it; it cannot be undone
```

It rebuilds every index of the record table and the field tables, one at a time. On Enterprise and Developer searches go on
meanwhile, but slower, and one over many records can time out until the search columnstore is rebuilt, last;
on other editions searches wait. It refuses while a load is unfinished, a purge runs or the room looks short
(`-IgnoreSpaceCheck` goes on past the last). If it is stopped, run it again: it carries on.
`Install-AuditSearch.ps1 -PartitionByDay` makes the same split without the report. A source's own, shorter retention
is purged in batches either way.

**Drop indexes nobody uses.** `./tools/Set-AuditSearchIndexes.ps1 -SqlServer sql01` lists the record table's indexes:
size, reads since SQL Server started, and whether each may be dropped. Read it after some weeks of normal use. On one
installation (237 million records) five took 92 GB; in 28 days the search columnstore was read 253,091 times, the index
on the person 111, on the site 34, on the IP address 18, on the activity and the item never.

| Index | Without it |
|---|---|
| `IX_AuditRecord_Operation` | Nothing is slower: no search needs it |
| `IX_AuditRecord_Location` | A search for one site alone takes seconds, not a fraction of one |
| `IX_AuditRecord_User`, `IX_AuditRecord_Item`, `IX_AuditRecord_ClientIp` | A search for that value reads the whole time range through the search columnstore. Needs `-Force` |

`-Drop <names>` drops them, and no upgrade or load builds them again; `-Create <names>` does, in about 3 minutes for each 25
million records.

**Keep a big field table as a columnstore.** `./tools/Convert-AuditSearchFieldTable.ps1 -SqlServer sql01` lists the
field tables by size; `-Table SharePoint` says what that one would take and the room needed; `-Convert` does it, a day
at a time; `-To Rowstore -Convert` goes back. It asks before it converts; `-Confirm:$false` answers for a script. It
refuses while a load is unfinished or a purge runs. Measured on test tables of made-up records, on eight cores:

| | Rows | Columnstore |
|---|---|---|
| Size of 291,102 rows | 462 MB | 120 MB |
| A load's field step, 200,000 records | 38 and 39 s | 27 and 26 s |
| A purge in batches (a table of 466,655 rows) | 23.8 s | 26.4 s |

The conversion took under a minute. It has not been measured on a table of hundreds of GB: convert one, then watch a load
and a purge. Rows from small loads wait uncompressed until about 100,000 have gathered. Days of fewer rows than that are
also copied uncompressed first, and that copy keeps its room in the file for some minutes after it is compressed: where
most days are that small, leave about twice the table's present size free, whatever the tool's estimate says. No purge
runs during a conversion, and Admin > Health says so.

If a conversion is stopped, the table is as it was, with a copy beside it (`shred.<table>__build`) that takes room in the
data file. Run the same command to carry on, even if loads and purges ran in between: it compares the days already copied
and copies again those that changed. Or drop the copy with `-Table SharePoint -Discard`. With no `-Table` the tool lists
such copies. At the end the two tables change places, which waits up to 60 seconds for a long search on that table, and
new searches on it wait too. If that is not enough it stops and the copy stays: run it again.

**Leave a list unsplit.** A list gets a table of its own, one row an item, and some fill a table nobody searches: Power
Platform's name-and-value list held 75.6 million rows on one installation and was read four times in 28 days. A database
owner can stop splitting it:

```sql
EXEC audit.usp_SetListSplit @TableName = N'PowerPlatform__PropertyCollection', @Split = 0;               -- no new rows
EXEC audit.usp_SetListSplit @TableName = N'PowerPlatform__PropertyCollection', @Split = 0, @Empty = 1;   -- and empties the table
```

The list stays whole in each record's raw JSON. Its fields stay in the refine list, but find only records loaded while
it was split. `@Split = 1` splits it again from the next load; `EXEC audit.usp_RebuildShred @SourceKey =
'PowerPlatform', @Reset = 1;` fills in the records already held, which takes hours at volume.

**Shrink a log file left large.** The installer says when the log is over 50 GB with under 5% in use, and prints the
commands to shrink it. Run them at a quiet time. Nothing shrinks it by itself.

## Measuring

`tools/measure` holds scripts that only read, but for `Set-RecordsPerSearch.sql`, which changes a setting, and
`Measure-ServiceBySite.ps1`, which uses one of the day's audit searches. Run the `.sql` files in SSMS
in the application's database; each says at its top what its results mean. The same files are attached to each
release with `.txt` added, for a server that takes no other kind of file.

| File | What it shows |
|---|---|
| `Check-LoadPace.sql` | Each load: records, hours, records an hour, searches, the share kept. The first thing to read when loads are slow |
| `Check-RunningLoad.sql` | The load running now: its searches by state, its merge step |
| `Check-MergeProgress.sql` | A merge that is running: the step it is at and the rows written so far |
| `Check-SearchLimit.sql` | The day's audit searches: how many are in use and when the next one frees up |
| `Check-RecordsByDay.sql` | Records held by day and source, and the busiest activities |
| `Check-LeftOut.sql` | What the loads left out, by reason |
| `Check-Storage.sql` | Size of every table and index, the files, the search index's row groups |
| `Check-IndexUse.sql` | How often each index of the record table is read and written |
| `Check-SiteUse.sql` | Who uses the site, and for what |
| `Check-ServerActivity.sql` | What the server is busy with. Results 1 to 7 need a right on the server; without it each says so, result 8 reads SQL Server Agent's history in msdb, and results 9 to 11 answer from the database alone |
| `Check-PurgeBlocked.sql` | What a purge that does not move is waiting for. The database role `db_owner` is enough for the oldest open change, which mostly names it; the whole line of sessions needs a right on the server |
| `Set-RecordsPerSearch.sql` | Changes the size of a search (the one file here that writes) |
| `Measure-JobServer.ps1` | The job server while a load runs: processor, memory, disk and network, sampled, and the load's own process |
| `Measure-LoadLog.ps1` | A load's log read into figures: time per search, per merge step, rounds merged |
| `Measure-ServiceBySite.ps1` | A tenant's records of the last 7 days (`-Days`) by service and by where they sit: a SharePoint site, a personal site, none. One audit search with no filter; it needs a sign-in to Microsoft Graph, not the database, and prints counts only |

Admin > Health shows the last loads' pace and the database's size without any of these.

## When something is wrong

**A run is refused because another holds the run lock.** A load, the pipeline or the installer is already
running; the message names the session, its program and its server. Wait for it. The lock belongs to the running
process's database session and is released when the process ends, however it ends: there is nothing to clear.

**A load failed.** Admin > Health shows the source and the message. Run the pipeline again: it resumes. Windows
already downloaded are not downloaded again.

**"Chosen as the deadlock victim" in the log.** SQL Server stopped the merge because it and another piece of
work each held what the other needed. The cause known before 1.2.0, a merge of large records on several cores, is
fixed; if it still comes, send the log to whoever maintains the app. Nothing of that merge was kept. The load runs the merge again by itself,
up to four times, on one core: it sets the database's MAXDOP to 1 for that merge and puts it back when the merge
ends (the log says both; searches run on one core meanwhile). A deadlock that names "communication buffer" is
between the threads of one query and comes back at the same place however often the merge is repeated; on one
core it cannot happen. The value to put back is kept in `audit.PipelineSetting` (`MaxDopToRestore`) while the
merge runs, so a run that is killed meanwhile has it put back by the next. If the load's account may not change
the setting, the log says so and the merge is repeated as it was; then set it by hand
(`ALTER DATABASE SCOPED CONFIGURATION SET MAXDOP = 1;`), run the pipeline, and set it back when the load is merged.

**A purge that does not move, or searches that hang while a purge or a merge stands still.** Admin > Health shows the
purge running and its "Last batch" time stays the same. Something holds what it needs: run
`tools/measure/Check-PurgeBlocked.sql`, and run it again a few seconds later. Three causes are known:

- *A transaction left open*, most often in a query window. Commit or roll back there.
- *Index maintenance* (`ALTER INDEX ... REORGANIZE`, often a nightly job of the database administrators) on a database
  last installed before 1.2.1. A statistics refresh waited in the background for the maintenance to let go, and every
  batch, merge and search queued behind the refresh. Stop the maintenance (it keeps what it has done), then run
  `Install-AuditSearch.ps1` of 1.2.1 or later. On SQL Server 2022 and later it has the refresh wait at low priority,
  where nothing queues behind it. Before that it turns the background refresh off
  (`AUTO_UPDATE_STATISTICS_ASYNC`), so now and then a search or a merge waits for a refresh itself.
- *A purge cancelled in a query window.* The window still holds the purge's lock, so the purge reads as running, and it
  will not go on. Close the window; the next purge carries on from there.

In the first two the purge goes on by itself; it need not be started again. "Stop after this batch" is read between
batches, so it does nothing until the purge moves.

**"Searching these hours again as two halves" in the log.** A search downloaded far fewer records than Purview
said it had found, so its hours are searched again as two smaller searches; the records already downloaded are
not lost or stored twice. Once is normal for a source whose counts are not known yet: Microsoft's count runs high
for some sources, and the load learns by what share from the two halves, keeps it in `audit.PipelineSetting`
(`ReportedCountRatio.<source>`), and says in the log "record count runs high for this source". If the line keeps
coming for the same source, its downloads vary by more than the load allows for (under 85% of the usual share):
send the lines with both numbers to whoever maintains the app. The share is also kept by hour of the day
(`ReportedCountRatioByHour.<source>`). To make a source learn both again, delete its `ReportedCountRatio` row.

**Late records seem to be missing.** If `AdaptiveLookback` is on, turn it off: every load then reads the full span
back. Deleting the source's `LateArrival.<source>` row makes it measure again for 7 days first.

**"Submission budget reached" in the log.** The load used its allowance of audit searches (100 in any 24 hours
unless changed). It waits until the oldest search is 24 hours old, then carries on; the log gives the time. The
scheduled task is stopped after 20 hours and the next run resumes. While a load waits, the purge step behind it
waits too: records past retention are hidden from search at once, and deleted when the run reaches its purge.
This is expected during a long first load of a large tenant. If it happens in normal running, the tenant
produces more than the allowance can fetch: see "Known limits" in the changelog.

**HTTP 429 from Microsoft Graph in the log.** The tenant's own limit was reached, by this load or by another tool
searching the audit log. The engine backs off and retries; nothing is lost.

**A source's row count is zero.** Check that the source is on, that its load finished, and that Purview itself
returns records for that filter in the portal.

**Someone sees "You do not have access".** They hold no grant. The refusal is in Admin > Log with their account.
Someone who should be in through their leader's organization: check that the Manager field in Active Directory
leads from them to that leader with no gap, for the account they sign in with (a second, administrative account
often has no manager). Where the log's line says Active Directory did not give everyone above them, the site could
not reach a domain controller: the reason is in the web server's Application event log.

**The site answers 503.** It could not write its access log, so it showed nothing. Check that SQL Server is up
and that the site's account is in `AuditSearchWebApp` (run `Install-AuditSearch.ps1 -WebAppAccount` again).

**A new value or list appeared in the records.** Nothing to do. The load that first meets it adds its column or
table and says so in its log ("2 new value(s) in this load, each now a column, and 1 new list(s), each now a
table: ..."). Admin > Fields shows it with the date. Records loaded before it have NULL in that column, which is
true: they did not carry it.

**Admin > Fields shows a red notice.** Some values or lists got no column or table; the reason is beside each.
"Over the limit": a table reached 400 columns or the source 50 tables, usually because a record type uses ids
as names. "Skipped": a name in the path holds a quote, a backslash or a control character, the path is longer
than 1,000 characters, or it is deeper than 16 levels. All stay in each record's raw JSON.

**Raising a limit, or shredding again.** Set `MaxShredColumns` or `MaxShredTables` in `audit.PipelineSetting`,
delete the rows listed as over the limit from `audit.ShredField` (or `audit.ShredTable`), then, while no load
runs, `EXEC audit.usp_RebuildShred @SourceKey = 'SharePoint', @Reset = 1;`. It reads every record of the source
again, 50,000 at a time. At volume this takes hours: it has not been measured.

**Reading the shredded tables from Power BI or SQL.** `shred.<SourceKey>` and each list table
(`shred.<SourceKey>__<list>`) join to `audit.AuditRecord` on `CreatedUtc` and `RecordId`; a list table adds
`RowPath`, the item's position (`0`, `1`, and `0.1` for a list in a list). `audit.ShredTable` and
`audit.ShredField` say which path each table and column holds. Every column is text. The site's own account
cannot read the tables: give a reporting account `SELECT` on the schema `shred`.

**A search times out.** A search may run 60 seconds (`SearchTimeoutSeconds` in the site's settings). A search by
workload, activity group, activity, user, item, site or IP address reads the search index once and answers in seconds on
hundreds of millions of records, whether it matches many records, few or none. Text anywhere in the address
("ObjectId") and the refine rows have no index to use and read every record the other filters leave: pair
them with a shorter time range, a user or a site. The page offers to run a search that timed out in the
background, where the limit is an hour (`BackgroundExportTimeoutSeconds`).

**A search finds nothing though the activity happened.** Look at "Held now" under the page's title: it gives the
first and last record held for each service. A load that is still catching up holds nothing recent, and the page
says so above the results when the time range reaches past what is held. A site is matched with or without its
last "/"; a person, an item and an IP address match exactly unless they end in `*`.

**A record was loaded that should not have been** (an account that should be excluded). Add the exclusion rule.
Records already stored age out with retention, or a database owner removes them ("Remove records the rules now leave
out", above).

## Backup

The database uses SIMPLE recovery. The records can be loaded again from Purview for as long as Purview keeps
them. What cannot be rebuilt is `app.RoleGrant` (who has access), `app.AccessLog` (who searched for what) and the
settings: take a full backup daily if the access log matters to you, and it usually does.
