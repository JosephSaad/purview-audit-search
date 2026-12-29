# Operations

## What runs, and when

| What | When | Where to look |
|---|---|---|
| The scheduled task **Purview Audit Search load** runs `Invoke-AuditSearchPipeline.ps1` | Every 6 hours | Admin > Health; the task's last result; the log folder |
| Step 1, Load: each enabled source, from where it ended, less up to 24 hours for records Purview delivered late, to the start of the current hour. A source far behind is brought up oldest first in loads of about 5 million records. No new load starts after 5 hours. | | |
| Step 2, Purge: deletes records older than the retention boundary. Runs even when the load failed. It deletes in batches, each kept as it is made: a purge that is stopped (its window closed or the task ended; Ctrl+C may wait for the purge to end) loses only the batch in hand, and the next run carries on. | | |
| Step 3: deletes access-log rows older than 365 days | | |

The task exits 1 when any step failed. A failed run needs nothing from you unless it fails twice: the next run
resumes the unfinished load first. A run still going when the next is due is left to finish; the task is stopped
after 20 hours.

Records appear up to 6 hours after the event, plus Purview's own delay, which Microsoft gives as 60 to 90 minutes
for most services and up to 24 hours for some.

## The site

| Page | Who | What |
|---|---|---|
| Search | Searcher, Researcher, Admin | When, What happened (workload, activity group, the activities to tick), Who and where, under the names Purview's own audit search uses, and up to 10 refine rows over anything in the record, each under a plain label. Results read as sentences, with counts by activity group, activity, user and place beside them that narrow the search. Save a search under a name. Export to CSV, now or in the background. |
| My exports | Searcher, Researcher, Admin | The viewer's own background exports: waiting, running, ready to download (kept 24 hours), or why one did not finish. Download, cancel or delete. |
| Record | Searcher, Researcher, Admin | One record: what happened as a sentence, every value under its label, and the raw JSON |
| Admin > Activities and labels | Admin | What each activity is called, its kind and its sentence; the refine rows each kind offers; the label of each value and coded value. Lists operations held but not named. Changes are kept when the installer runs again |
| Admin > Health | Admin | Each source's last load and position, rows per source, what was left out and why, the last runs and purges; while a load runs, how far its searches and download have reached |
| Admin > Sources | Admin | Turn a source on or off; exclusion rules; retention; how far back a first load starts; the reporting time zone |
| Admin > Fields | Admin | Every value found in each source's JSON at any depth, by table: its path, its column, and when it was first seen |
| Admin > Access | Admin | Grant or revoke Searcher and Admin, for an account or an AD group; or Researcher to all users under a person |
| Admin > Log | Admin | Who searched for what (how many it found, which page they saw), opened which record, exported how many rows, and who was refused |

Every search, record opened and export is logged before the result is served. The log holds what was asked for
and how many records it found and showed, not the records themselves. When the log cannot be written the site answers 503 and shows nothing.

A CSV export holds at most 1,000,000 rows (25,000 with the raw JSON) and says so in its last line when it stops there.
A result of 100,000 records or more is offered as a background export only (My exports has the file when it is ready):
`BackgroundExportRows` in the same file, 0 to offer the direct download for every size.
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

## Routine tasks

| Task | Do this |
|---|---|
| See where each source stands | Admin > Health, or `./Invoke-AuditSearchLoad.ps1 -SqlServer sql01 -Database PurviewAuditSearch -Status` |
| Run a load now | Start the scheduled task, or `./Start-AuditSearch.ps1` (the first time with the values, which it keeps in `production.settings.psd1`: `./Start-AuditSearch.ps1 -SqlServer sql01 -Database PurviewAuditSearch`), or `./Invoke-AuditSearchPipeline.ps1 -SqlServer sql01 -Database PurviewAuditSearch` |
| Stop a running load without losing work | `./Start-AuditSearch.ps1 -Stop` from another window. A download stops within seconds and the next run resumes it; a merge finishes first. Ctrl+C during a merge throws the merge away |
| Put right the person of records loaded before 1.1.14 | With no load running: `EXEC audit.usp_RepairRecordUser;` counts them, `EXEC audit.usp_RepairRecordUser @WhatIf = 0;` changes them, an hour of records at a time with a line for each, so cancelling loses an hour at most and a rerun carries on. `@StopAfterMinutes = 90` ends it by itself, to fit it into a load's download; `@SourceKey = 'SharePoint'` does one source. Never while a load merges. About 13 million records an hour on a server at MAXDOP 8 |
| Stop the site waiting for a merge | The pipeline turns read-committed snapshot on at its start. Admin > Health says when it is off, and the statement that turns it on |
| Load one source | `./Invoke-AuditSearchLoad.ps1 -SqlServer sql01 -Database PurviewAuditSearch -Source PowerBI -TenantId … -ClientId … -CertificateThumbprint …` |
| Give someone access | Admin > Access. Grant an AD group where you can: leavers lose access when they leave the group. |
| Give a person and everyone under them access | Admin > Access > Add a grant, kind **All users under** (its one role is Researcher): give the leader's name or account, choose them if several match, check how many people it reaches, grant. For another domain put it in front (`CONTOSO\Avery Lee`). The leader and everyone who reports to them, directly or through others, may then search **every** record, not only their own organization's. Add as many as needed. An Admin or a Searcher can be a Researcher too. Reporting lines come from the Manager field in Active Directory, read as the site's own account, which needs nothing granted. A change there is followed within about 10 minutes. Whoever can edit that field can bring someone under someone granted |
| Remove someone's access | Admin > Access > Revoke. It takes effect at their next click. |
| Change retention | Admin > Sources. Shortening it hides the older records from search at once; the next run deletes them. Lengthening it does not bring back what was deleted: the load carries on from where each source's data ends. |
| Start a first load less far back | Admin > Sources > First load, or `Install-AuditSearch.ps1 -FirstLoadDays 30`. A source never loaded (including one added later) then starts 30 days back, and its records build up to the retention as the days pass. A source already loaded is not changed. 0 starts at the retention boundary. |
| Make a source that is far behind start closer to now | `./tools/Set-AuditSearchSource.ps1 -SqlServer sql01 -SourceKey SharePoint -StartDaysBack 25`, while no load runs. Its next load starts 25 days back; the days before that stay unloaded, what is already loaded stays, and a load of that source left part-way before that point is dropped at the next run. `-StartDaysBack 0` takes it away. Retention is not changed. |
| Let merges and searches use more cores where the server is kept at MAXDOP 1 | `Install-AuditSearch.ps1 -DatabaseMaxDop 8` (0: as the server). It sets this database's own MAXDOP and leaves the server's alone. The installer and each merge's log say how many cores a query may use. |
| Make the purge empty whole days at once, on a database that takes in millions of records a day | `Install-AuditSearch.ps1 -PartitionByDay`, once, with the load stopped. It splits the record table and the field tables by the day of the record; every index is rebuilt (online on Enterprise and Developer, though searches with a "contains" or a field filter fail until the search columnstore is back). It cannot be undone. Run it again if it is stopped: it carries on. |
| Merge only when a load has finished downloading, as before | The setting `MergeDuringDownload` = 0 in `audit.PipelineSetting`. By default a load's windows are merged in rounds while the rest download. |
| See what is retrieved | `./tools/Set-AuditSearchSource.ps1 -SqlServer sql01 -List`, or Admin > Sources. [SOURCES.md](SOURCES.md) describes each |
| Add a workload, or change what a source asks for | `tools\Set-AuditSearchSource.ps1`: examples in [SOURCES.md](SOURCES.md) |
| Allow a source more than 400 columns | Not from the site in this version: the setting `MaxShredColumns` in `audit.PipelineSetting`, 1,000 at most. Elements already listed as over the limit stay so |
| Name an operation the search shows in Purview's words | Admin > Activities and labels > Show "Held but not named": give it a kind, a name and a sentence |
| Rename an activity or a kind, or change its sentence | Admin > Activities and labels. A sentence names `{User}`, `{Item}`, `{Location}` or any value as `{field:path}` (the path as Admin > Fields lists it) |
| Offer a value to refine by for a kind | Admin > Activities and labels > Values to refine by. "Not in any record yet" means it finds nothing until a load carries it |
| Put a word on a coded value | Admin > Activities and labels > Labels: the value's path, the coded value (`2`) and the words (`Admin`) |
| Stop loading a source | Admin > Sources > turn it off. Its records stay until they age out. |
| Leave an account's records out | Admin > Sources > add an exclusion rule. It applies to records loaded from then on; records already stored stay until they age out, or until they are removed (next row). |
| Remove records the rules now leave out | A database owner, in SSMS, with no load running: `EXEC audit.usp_RemoveLeftOutRecords;` counts the held records that today's exclusion rules and the personal-site setting leave out, by source and reason, and deletes nothing. `EXEC audit.usp_RemoveLeftOutRecords @WhatIf = 0;` deletes them for good, with their field rows and daily counts, 50,000 at a time with a line for each batch, so cancelling loses one batch and a rerun carries on. `@SourceKey = 'SharePoint'` keeps it to one source, `@What = 'PersonalSites'` or `'Rules'` to one kind, `@StopAfterMinutes = 60` ends it by itself. It refuses while a load is unfinished. Take a backup first: nothing brings the records back but loading them again, while Purview still has them. Its time on hundreds of millions of records has not been measured |
| Leave out, or keep, personal (OneDrive) sites | Admin > Sources, the source's "Personal (OneDrive) sites" column, or `./tools/Set-AuditSearchSource.ps1 -SqlServer sql01 -SourceKey SharePoint -PersonalSites Exclude` (`Include` to keep). From the source's next load |
| Leave out a noisy activity | Admin > Sources > Exclusion rules: the rules shipped off (`PagePrefetched`, the `...Extended` activities, Power Platform's `ApiEndpointCallEvent`) can be switched on. Check what each counts first: `tools/measure/Check-RecordsByDay.sql` and Admin > Activities and labels show the records held by activity |
| Let the load choose the size of a search | `./tools/Install-AuditSearchJobServer.ps1 -SqlServer sql01 -RecordsPerSearch 0` (the setting then reads `Auto`), or `tools/measure/Set-RecordsPerSearch.sql` with 0. A new installation starts that way; one that has a number stored keeps it. The load's log says the size it chose and why |
| Tidy the search index, or stop it being tidied | When 20 or more of its row groups are small, a load ends by joining them (`ALTER INDEX ... REORGANIZE`, online), by itself only while the index holds under 50 million records. Above that the load's log says how many are small: run `EXEC audit.usp_CompressSearchIndex @Tidy = 1;` at a quiet time, or set `TidySearchIndex` to 1 in `audit.PipelineSetting` to let every load do it. `TidySearchIndex` = 0 stops it |
| Change the load's schedule or limits | Run `tools\Install-AuditSearchJobServer.ps1` again with `-EveryHours`, `-LookbackHours`, `-BusyLookbackHours`, `-BusyRecordsPerDay`, `-MaxSubmissionsPer24h`, `-RecordsPerSearch` or `-MaxRunHours` |
| See how far the first load has reached | Admin > Health: each source's "Data ends" moves forward from 180 days ago (or `FirstLoadDays` ago) to now |
| Renew the certificate | Create the new one, upload its public key to the app registration, then run `tools\Install-AuditSearchJobServer.ps1 -SqlServer sql01 -CertificateThumbprint <new>` |
| Change the first administrators | `web\Install-AuditSearchSite.ps1 -BootstrapAdmins 'CONTOSO\name'` |

## Measuring

`tools/measure` holds scripts that only read (but for `Set-RecordsPerSearch.sql`). Run the `.sql` files in SSMS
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
| `Set-RecordsPerSearch.sql` | Changes the size of a search (the one file here that writes) |
| `Measure-JobServer.ps1` | The job server while a load runs: processor, memory, disk and network, sampled, and the load's own process |
| `Measure-LoadLog.ps1` | A load's log read into figures: time per search, per merge step, rounds merged |

Admin > Health shows the last loads' pace and the database's size without any of these.

## When something is wrong

**A run is refused because another holds the run lock.** A load, the pipeline or the installer is already
running; the message names the session, its program and its server. Wait for it. The lock belongs to the running
process's database session and is released when the process ends, however it ends: there is nothing to clear.

**A load failed.** Admin > Health shows the source and the message. Run the pipeline again: it resumes. Windows
already downloaded are not downloaded again.

**"Chosen as the deadlock victim" in the log.** SQL Server stopped the merge because it and another piece of
work each held what the other needed. Nothing of that merge was kept. The load runs the merge again by itself,
up to four times, on one core: it sets the database's MAXDOP to 1 for that merge and puts it back when the merge
ends (the log says both; searches run on one core meanwhile). A deadlock that names "communication buffer" is
between the threads of one query and comes back at the same place however often the merge is repeated; on one
core it cannot happen. The value to put back is kept in `audit.PipelineSetting` (`MaxDopToRestore`) while the
merge runs, so a run that is killed meanwhile has it put back by the next. If the load's account may not change
the setting, the log says so and the merge is repeated as it was; then set it by hand
(`ALTER DATABASE SCOPED CONFIGURATION SET MAXDOP = 1;`), run the pipeline, and set it back when the load is merged.

**"Searching these hours again as two halves" in the log.** A search downloaded far fewer records than Purview
said it had found, so its hours are searched again as two smaller searches; the records already downloaded are
not lost or stored twice. Once is normal for a source whose counts are not known yet: Microsoft's count runs high
for some sources, and the load learns by what share from the two halves, keeps it in `audit.PipelineSetting`
(`ReportedCountRatio.<source>`), and says in the log "record count runs high for this source". If the line keeps
coming for the same source, its downloads vary by more than the load allows for (under 85% of the usual share):
send the lines with both numbers to whoever maintains the app. To make a source learn its share again, delete its
`ReportedCountRatio` row.

**"Submission budget reached" in the log.** The load used its allowance of audit searches (100 in any 24 hours
unless changed). It waits until the oldest search is 24 hours old, then carries on; the log gives the time. The
scheduled task is stopped after 20 hours and the next run resumes. While a load waits, the purge step behind it
waits too: records past retention are hidden from search at once, and deleted when the run reaches its purge.
This is expected during the first 180-day load of a large tenant. If it happens in normal running, the tenant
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
Records already stored age out with retention; this version has no command to delete records by rule.

## Backup

The database uses SIMPLE recovery. The records can be loaded again from Purview for as long as Purview keeps
them. What cannot be rebuilt is `app.RoleGrant` (who has access), `app.AccessLog` (who searched for what) and the
settings: take a full backup daily if the access log matters to you, and it usually does.
