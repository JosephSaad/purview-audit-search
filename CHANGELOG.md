# Changelog

## 1.2.1 - 2026-12-31

Index maintenance on the database no longer stops a purge, a merge and every search.

**Install over 1.2.0:** the database installer only, `./Install-AuditSearch.ps1 -SqlServer <server>`, between runs, with no index maintenance running on the database. On SQL Server 2017 and 2019, replace every other copy of `Install-AuditSearch.ps1` too, as on the job server: the one of 1.2.0 sets the old way again. The site and the load's scripts are those of 1.2.0 but for the version of the site's file, so nothing has to be copied to the web servers. Over an older release, install as 1.2.0 says below, with this release's files.

### Fixed

- **A purge stood still for hours, and searches with it, while `ALTER INDEX ... REORGANIZE` ran on the database.** The installer had statistics refreshed in the background. Such a refresh waits for index maintenance to let go of the statistics it is about to replace, and SQL Server makes everything that needs those statistics wait behind it: each batch of a purge, a merge, a search. The installer now has the refresh wait at low priority (`ASYNC_STATS_UPDATE_WAIT_AT_LOW_PRIORITY`), where nothing queues behind it. That needs SQL Server 2022 or later. On 2017 and 2019 it turns the background refresh off, which avoids the same stop: now and then a search or a merge waits for a refresh itself. It says which it did, and only when it changed something.

### Added

- **`tools/measure/Check-PurgeBlocked.sql`** says what a purge that does not move is waiting for: index maintenance, a transaction left open, or a purge that was cancelled and whose window still holds its lock; and whether index maintenance can hold this database up at all. The database role `db_owner` is enough for the oldest open change; the whole line of sessions needs a right on the server. It replaces the copy attached to 1.2.0, which listed every run that had ever ended without a word as running, did not know index maintenance, and could say "No open change found" while SQL Server's own background work was the oldest one.
- **`Check-ServerActivity.sql` and `Check-Storage.sql`** show whether the background refresh waits at low priority.

### Known limits

- **Shown on made-up records, on SQL Server 2025 Developer edition.** With 1.2.0's setting, a purge of 400,000 records froze after one batch for as long as the reorganize ran, and a search timed out; with either of the new settings both went on. The setting for 2017 and 2019 was tried on that same server, not on those versions. On the installation where a purge stopped, index maintenance was seen running; that the statistics refresh was the link between the two was worked out here, not seen there.
- **On SQL Server 2017 and 2019 a search or a merge can wait for a statistics refresh.** How long on a table of hundreds of millions of records was not measured.
- **A transaction somebody leaves open still holds a purge up**, for as long as it is open. Nothing here ends another session.
- **A refresh that waits at low priority gives up after some minutes** and is tried again later, so statistics can be older while long maintenance runs.
- **With `db_owner` alone the check file can miss index maintenance**, which has no change open while it works through pages that are compact already. It says so; run it a few times, or have a database administrator run it.
- **The installer sets this on every run.** On 2017 and 2019, an administrator who wants the background refresh back sets it again after each install.
- The limits of 1.2.0, below, stand.

## 1.2.0 - 2026-12-30

A merge of large records no longer stops itself; a purge shows its progress and can be stopped; load and alert settings have a page; the search takes several workloads and users, record types and a keyword; Teams, Exchange, Entra ID and OneDrive are built in, switched off; and a new database keeps 30 days and starts 7 days back.

**Install over any 1.1 release:** between runs, with the scheduled task disabled until all three parts are done (a run of the old scripts puts the old merge back into the database). (1) **The database installer, first**: `./Install-AuditSearch.ps1 -SqlServer <server>`. It has to run: the site's new pages read new columns and need new rights. From 1.1.17 or later it adds columns and procedures and rebuilds nothing. (2) **The site**, rebuilt and installed over itself on each web server. (3) **The job server's scripts**, now with one command run from the new release's folder: `./tools/Update-AuditSearchJobServer.ps1 -Source . -Destination <installed folder>` (add `-WhatIf` first to see what it would replace). Then enable the task; if the third part failed, leave it disabled until that part has succeeded. Over 1.1.2 to 1.1.15 the upgrade guide has the steps.

**What changes by itself:**

- The day's searches are shared among the sources by the records each brings, not evenly. `SearchShareByNeed` = 0 goes back.
- Download streams go first to the searches furthest along. `StaggerDownloads` = 0 goes back.
- A long load up to the present may send its newest two searches first. `ProbeFirstHours` = 0 turns it off.
- A download is judged against Microsoft's count by the hour of the day. No setting turns this off.
- A source switched on or added, and never loaded, starts 7 days back, or `FirstLoadDays` back where that is 1 to 7. `Set-AuditSearchSource.ps1 -StartDaysBack <days> -OverrideIntakeLimit` starts it further back, as far as records are kept, whatever `FirstLoadDays` says.
- Power Platform's `ApiEndpointCallEvent` leaves the activity lists; its records are still loaded and found. Admin > Activities and labels > "list it again" brings it back.

The first three are in Admin > Load settings. **What does not change:** an existing database keeps its retention, its first-load setting and its partitioning (it is not split by day), no index is dropped, and the new sources and rules arrive switched off.

### Added

#### Search

- **Several workloads and several users in one search.** Tick any number of workloads; give up to 50 whole user names separated by commas. A name ending in `*` is still searched alone. "Only this user" on a result finds exactly that name, whatever it holds. Exports, saved searches and the access log carry them, and older links and saved searches work as before.
- **Record types**, listed for the workloads ticked with the records held of each.
- **Keyword Search: text anywhere in the record, as a background export only.** No index helps it, so the page does not run it. It needs at least 3 characters and a time range of at most 31 days (`KeywordSearchMaxDays` in the site's settings).

#### Purge and retention

- **A purge says how far it has got**, on Admin > Health and in `audit.PurgeRun`: the step, the records deleted, the field table in hand, the tables done of the total and the field rows deleted. Before, the count stopped at the records and the hours in the field tables showed nothing.
- **A purge can be stopped cleanly**: "Stop after this batch" on Admin > Health, or `tools/Stop-AuditSearchPurge.ps1`. What it deleted stays deleted, the run goes on to its next step, and the next purge carries on.
- **Retention per source** (Admin > Sources, or `Set-AuditSearchSource.ps1 -RetentionDays`): fewer days than the database's, never more. The load, the merge and the purge all follow it.
- **`tools/Convert-AuditSearchToDaily.ps1`** says what splitting an existing database by day would take, and does it only with `-Convert`.

#### Sources

- **OneDrive, Teams, Exchange and Entra ID are built-in sources, switched off**, with names for their common activities. An installation that already has a source of that key, or one that asks for that service alone, keeps its own.
- **Six more exclusion rules, shipped off**: Exchange's `MailItemsAccessed` (85% of Exchange records over 180 days in one small tenant) and Teams' `TeamsSessionStarted`, `MessagesListed`, `MessageReadReceiptReceived`, `ReactedToMessage` and `MessageRead`. Some of them are what an investigation reads: docs/SOURCES.md says which.
- **Copilot Studio records that arrive with Power Platform can be filed under Copilot Studio** (`SourcesFiledByOperation`, off unless set). New ones are then kept or left out by Copilot Studio's rules, personal-site choice and retention, not Power Platform's. `audit.usp_RefileRecordsByOperation` counts, and moves when told to, those already held, without applying those rules.

#### Load and alerts

- **Admin > Load settings**: searches a day, records per search, run hours, hours read back and the alerts, each with its help, default and range, checked before it is saved and logged with its old and new value.
- **Alerts at the end of a run**, to a webhook (https only) or by mail, when a step failed, a source is more than 48 hours behind, a file that cannot grow is 90% full or a disk has under 10 GB free. Off until an address is set. Ids, accounts, addresses and paths in an error are masked before it is sent, a server that does not answer is given up after 30 seconds, and no password is stored. The job's account signs in to a mail server only where the job server's administrator has named it (`Install-AuditSearchJobServer.ps1 -AlertMailSignInServer`), and only over TLS.
- **"Load in progress" on Admin > Health**: records written of those found, searches used, and the time left where the figures support one.
- **Every load measures how late records arrive.** With `AdaptiveLookback` = 1, a busy source then reads back only that far, and the full span once a day and whenever late records turn up in the oldest hour it read. Off unless set; while off, the log says what it would have done.
- **`tools/Test-AuditSearchSignIn.ps1`** checks the load's certificate sign-in and permission without creating a search.
- **`tools/Update-AuditSearchJobServer.ps1`** upgrades the job server's scripts. It backs up every file it replaces, puts the old ones back when anything fails, and never leaves a folder that can start a run on two releases. It refuses during a run, when the settings file and the scheduled task name different databases, and to go back to an older release (`-AllowOlder`).

#### Storage

- **Little-used indexes of the record table can be dropped and put back** (`tools/Set-AuditSearchIndexes.ps1`, which first lists each with its size and use). Five of them took 92 GB on one installation of 237 million records. A search for a person, an item or an IP address whose index was dropped uses the search columnstore, and reads the whole time range.
- **A big field table can be kept as a columnstore** (`tools/Convert-AuditSearchFieldTable.ps1`), and turned back. On a test table of 291,102 rows: 120 MB in place of 462, and the field step of a load of 200,000 records in 27 seconds in place of 39. A conversion that was stopped carries on when run again, though loads and purges ran in between; `-Discard` drops its copy instead.
- **A list can be left unsplit** (`audit.usp_SetListSplit`), for one that fills a table nobody searches, as Power Platform's name-and-value list can.
- **The installer says when the log file is far larger than its use**, with the commands to shrink it. It shrinks nothing.
- **`tools/measure/Measure-ServiceBySite.ps1`** counts a tenant's records by service and by where they sit, from one search with no filter.

### Changed

- **A new database keeps 30 days, starts each source 7 days back and is split by day** (`-NoPartitionByDay` leaves it unsplit).
- **Going past 30 days of retention or a first load of 7 days needs an override**, in the installer (`-OverrideIntakeLimit`, `-OverrideReason`), in Admin > Sources (a tick and a reason) and, for a source's own values, in the source tool. The override is written to the access log. A value already stored is not judged.
- **A shorter retention is confirmed first.** Admin > Sources says about how many records it would delete, and older than when, and saves only on a second button. The installer and the source tool refuse one that would delete records, with the count, unless `-DeleteOlderRecords` is given. Before, one click or one command was enough.
- **Merges are faster.** The last step, which makes a load's fields searchable, unpacked each record several times and now does it once. On one test PC, two merges each of 200,000 made-up records: 98 and 143 seconds on eight cores, where 1.1.19 took 166 both times, and 196 and 194 on one core where it took 397 and 249. Both releases stored the same.
- **An export too large or too slow for the page goes to the background by itself**, and My exports says why.
- **A form left open searches up to now.** When Start and End are still the ones the site filled in, the last 24 hours are taken again and the page says so. Dates a person set are never moved.
- **A Dataverse environment is shown by its address** in results, "Narrow to" and the record page. The CSV keeps the internal name.
- **Workloads lists a source only when it is on or holds records**, and an activity can be left out of the lists on Admin > Activities and labels. A hidden one still shows in a search that has already chosen it.
- **"Records are kept N days" names the sources kept shorter.**
- **One purge at a time**: a second is refused and deletes nothing.
- **`audit.usp_RepairRecordUser` refuses to change records while a load is unfinished** (`@EvenWithUnfinishedLoad = 1` overrides), and `@WhatIf = NULL` now counts, there and in the purge. Before, NULL deleted or changed.

### Fixed

- **A merge of large records stopped itself**, "deadlocked on lock | communication buffer resources", at the same place at every try, and went through only on one core: on Power Platform's records, and on the first load of a new source. The merge made its working tables inside its transaction and filled them on several cores; they are now made before it. The retry on one core stays as a fallback, and its test now runs a retry in place of looking for its words.
- **A purge that ended without a word showed no end forever.** Each now ends as Completed, Stopped or Failed; one whose session was lost is marked Abandoned by the next purge.
- **Setting the retention back did not stop a purge that was running.** The purge now reads the retention before every batch and keeps to the longer one.
- **An interrupted purge left things wrong behind it**: daily counts too high until the next purge, and field rows without their record, which could make a later merge fail when the retention had been made longer and the same records arrived again. Counts now change with each batch, the next purge clears such rows, and a merge that meets them first replaces them and says so.
- **A resumed load could learn the wrong share of Microsoft's count.** It counted searches Microsoft had marked failed, and after a failure counted the others twice, so the share could sink until a short download passed without being searched again.
- **In a database split by day, a merge or a purge could hold up every search.** The first of each UTC day adds a day's partition, and waited for as long as a search in progress ran, with every later search waiting behind it. It now waits three seconds and leaves the day to the next merge or purge; days are made a week ahead.
- **While a database was being split by day, every search failed** until the search columnstore was built again, last. Searches now go on without it, more slowly.
- **The search page waited up to ten seconds on a large database that holds one source**: SQL Server read the whole table to say what each empty source holds. It now goes by the index, and a failure is not asked again for a minute.
- **A load with every source switched off ended with an error.** It now says there is nothing to load.
- **Saving a name on Admin > Activities and labels failed** for a site running under its own database role, which lacked a right.

### Known limits

**Not tried**

- **Nothing in this release has run against a live tenant**, nor on a database of a real installation's size: not the load's new sharing, hour shares, stream order or read-back, nor the four new sources. Their volume, their fields and the search form's Item and Location for them are unchecked. Exchange and Entra ID are large in most tenants.
- **The deadlock fix was shown on made-up records only**, on several cores. CI's SQL Server Express gives a query one core, so CI cannot show the deadlock itself.
- **A columnstore field table was measured at 462 MB**, not at hundreds of GB. Convert one and watch a load and a purge before the next. Rows from small loads wait uncompressed until about 100,000 have gathered. Where most days hold fewer than that, a conversion needs more room for a while than the tool estimates: docs/OPERATIONS.md.
- **Splitting an existing database by day was run on 39,000 records.** The room the tool asks for is an estimate.
- **Alerts were not sent to a real mail server or webhook**, the sign-in check was not run against Microsoft, and `Measure-ServiceBySite.ps1` was not run on a tenant.
- **The activity names for Teams, Exchange and Entra ID are unconfirmed.**
- **Developer edition is the only one tried by hand.** Standard, Enterprise and Azure SQL were not. Firefox and Safari were not either.
- **Slow exports for a short `name*` were not reproduced** on 2 million test records, so nothing was changed for them.

**How it works**

- **`AdaptiveLookback` can miss a record.** One that arrives later than any seen in the last 14 days can be missed until the day's full read-back, and for good if by then it lies outside it.
- **A source's records past its own, shorter retention still show in a search of several sources** until the next purge. A search of that source alone hides them at once. They are deleted in batches, also where the database is split by day.
- **Admin > Sources takes a source's own retention up to the database's with no override**; the source tool asks for one over 30 days.
- **An empty database a DBA made beforehand is split by day but counts as existing for the limits**: give `-RetentionDays 30 -FirstLoadDays 7`, or it keeps 180 days and starts at the boundary.
- **A request to stop a purge is not read while whole days are emptied or counts are finished.** A purge cancelled in a query window keeps its lock until the window is closed.
- **No alert is sent when the database cannot be reached**, nor by a task that does not run.
- **The site's own database role could still write the row that names the mail sign-in server.** The page refuses to; the database does not.
- **An upgrade of the job server's scripts that fails goes back to the old scripts**, whole and able to run. Once the database is upgraded, a run of them puts the old merge back, so the task stays disabled until the upgrade has succeeded.
- **A keyword search is slow by nature**: 47,000 to 80,000 records a second as measured on eight cores, for an hour at most. At 12 million records a day that is about two weeks of records; narrow a longer one. One over the newest day can run on one core.
- **Whole days are not emptied while a long search runs.** In a database split by day, the purge waits a minute for each table, then deletes the rows in batches, which takes longer.
- **While `Convert-AuditSearchToDaily.ps1` runs, searches are slower**, and one over many records can time out.
- **Refine rows need one workload ticked.**
- **A user name that holds a comma cannot be typed in Users**: use the "only this user" link.
- **Personal-site records that Microsoft labels SharePoint are in neither source**: SharePoint leaves them out by address, and OneDrive takes only its own service.
- **A search is merged only when all of it has landed.** Where a load has as many streams as searches, they still land together and the merge at the end is as long as before.
- **The disk alert needs VIEW SERVER STATE** (VIEW SERVER PERFORMANCE STATE from SQL Server 2022); without it the log says the check was skipped.
- **The Office 365 Management Activity API was looked into on paper only and is not built**: docs/DECISIONS.md.

## 1.1.19 - 2026-12-29

The search form uses the names of Purview's own audit search, its dates and times are simpler to set, an environment can be found by its address, and the top bar stays in view.

**Install over 1.1.17 or 1.1.18:** rebuild the site and install it over itself on each web server (minutes). The database and the job server's scripts are unchanged since 1.1.18. **Over 1.1.16 or older, the database first:** run the database installer of this release, then the site, then the job server's scripts, as the 1.1.17 and 1.1.18 notes below say; the new site's Health and Sources pages fail on a database from before 1.1.17.

### Added

- **"Site, workspace, or environment" takes a Dataverse environment's address too.** Give `https://contoso.crm.dynamics.com`, or any of its pages' addresses copied from the browser. It finds Dataverse records, the only ones that name the address, and chooses that service when none is chosen; with another service the page says so. Sites, workspaces and environment names are searched as before. Before, the box wanted the environment's internal name, and the address could be reached only as a refine row. Exports, saved searches, the background export and the access log carry it.

### Changed

- **The search form uses the names of Purview's own audit search**, so that people who know one know the other: Date and time range Start and End, Activities - friendly names, Activities - operation names, Users, ObjectId (File, folder, or site) and Workloads; Search name and Clear all. The filters stay where they were. The results, the filters in force, the record's page and the access log say the same words. Links and saved searches made before still work, and the export's column headings are unchanged.
- **Activities - operation names takes several names separated by commas**, as Purview does, and finds any of them; names ticked and names typed are added together. Before, the box took one name, and only what was both ticked and typed was found. A name ending in * is still searched, alone.
- **Start and End (From and To before) are a date and a time each.** The time is a list on the 24-hour clock in steps of 5 minutes, whatever the computer's own setting, with no AM or PM and nothing to click away from. Saved searches and links with a time between two steps keep it.
- **The form opens on "Custom"**, with the last 24 hours filled in, and "Custom" is first in the list. The quick ranges and the common questions work as before.
- **A quick range reaches up to 5 minutes further at each end**, to a time the list holds.
- **The top bar stays in view** while a page scrolls. On a phone-sized screen, where it would take much of the page, it scrolls away as before.

### Known limits

- **Purview's Keyword Search, Record Types and Admin Units are not on the form**: the search this site runs has no such filters. A record's type is on its own page and in the export.
- **Where a box has Purview's name it can still work differently.** Users takes one user, or the start of a name with *; two are refused with the reason. Workloads takes one, and lists the services collected here. Activities - friendly names lists groups: the activities of a group are listed to tick once it has been searched. Times are in the site's reporting time zone, named under the page's title, where Purview's are UTC.
- **How the date itself is written** (month or day first) is still the browser's choice.
- **The dates are fixed when the form opens.** A form left open for an hour still ends at the time it was opened: "Clear all" fills in new dates, and a quick range always ends now.
- **An environment address reads every Dataverse record of the time range**, as a refine row does. Measured on 500,000 Dataverse records on an eight-core computer: about 0.7 seconds for all of them and 0.14 for one day, against 0.05 by the environment's internal name, which has an index. It grows with the records read, so on tens of millions keep the time range short or run it in the background.
- **An environment's address must be whole** (`contoso.crm.dynamics.com`, not `contoso*`): it is told from other places by its ending. A part of it can be searched as a refine row.
- **Results still show the environment's internal name**, not its address; the address is on the record's own page.
- **Checked in a Chromium browser** (as Edge and Chrome are). Firefox and Safari were not tried.

## 1.1.18 - 2026-12-28

One fix: a purge that is stopped keeps what it deleted.

**Install over 1.1.17:** copy `Invoke-AuditSearchPipeline.ps1` to the job server, between runs. Nothing in the database changes and the site changes only its version number, so neither installer has to run. Do not replace the file while a run is in its purge step: stopping that run is the fault this release fixes.

### Fixed

- **The pipeline ran the whole purge as one transaction.** `audit.usp_PurgeAuditSearch` deletes in batches, each its own transaction, so that a purge that is stopped keeps what it did. The pipeline called it through `INSERT ... EXEC` to read the number deleted, and SQL Server runs a procedure called that way inside the statement's transaction: every batch waited for the end. A purge stopped part-way (its window closed, the task's 20-hour limit, a restart) was undone whole, the undo took about as long as the purge had run and held the tables it had touched, the next run began again from the first record, and the log file held every deleted row until the end. The pipeline now calls the procedure on its own and reads the number from `audit.PurgeRun`. Every release up to 1.1.17 has the fault; the procedure run by hand never had it.

### Known limits

- **Not tried on a purge of millions of records.** The test deletes one record and checks that the delete and the look for more are two transactions as the pipeline calls the purge, and one when called the old way. A stopped purge of a large database was not timed before or after.
- **A purge stopped part-way leaves the field rows of the records it deleted** until the next purge, and the day counts of the days it was deleting, so Health's record counts read high until then. Searches do not show them. This is as the procedure was written, and was hidden while the pipeline undid a stopped purge.
- **Ctrl+C may not stop a purge.** The pipeline waits on the database for the whole purge, and PowerShell acts on Ctrl+C when that wait ends. Closing the window or ending the scheduled task does stop it. This was not tried.
- **A purge that is stopped still undoes the batch in hand** (up to 20,000 records), and on a database split by day, the day being emptied.
- **Admin > Health shows a stopped purge with no end time**, and its count is what it had deleted when it stopped.
- The known limits of 1.1.17 stand.

## 1.1.17 - 2026-12-28

Changes from a measured first load (274 million records downloaded, 237 million of them held): the load chooses the size of a search and sizes it from the busiest recent load; OneDrive personal sites are left out of SharePoint by their address; held records that the rules now leave out can be removed; the search index is tidied after loads; Health shows load pace and database size; the measuring files are in the repository.

**Install over 1.1.16:** database first, then the site, then the job server's scripts. Run the database installer again (seconds; it changes no file of an existing database and prints what to run if a file's growth step is too small). Rebuild the site and install it over itself on each web server: the Health and Sources pages read a new column, so a new site on an old database fails on those two pages. On the job server copy `Invoke-AuditSearchLoad.ps1`, `Invoke-AuditSearchPipeline.ps1`, `AuditSearchEngine.cs` and the `tools` folder over the old ones. **Two things change by themselves at the next load:** the SharePoint source stops storing records of personal (OneDrive) sites, and a search's length is taken from the busiest load of the last 14 days. **One thing does not:** an installation that has `RecordsPerSearch` stored (every one installed before now) keeps that size; `./tools/Install-AuditSearchJobServer.ps1 -SqlServer <server> -RecordsPerSearch 0` hands the choice to the load. Nothing already held is removed by the upgrade. Over 1.1.2 to 1.1.15 the upgrade guide has the steps.

### Added

- **The load chooses the size of a search** where `RecordsPerSearch` is `Auto`, 0 or not set (a new installation starts at `Auto`). For each load it takes the records it expects (the hours to load at the source's busiest recent rate), aims for up to 12 searches, spends at most half of what this load's share of the day's searches allows (the day's searches for the hours the load adds, shared among the sources that are on) and half of what is left of them, and keeps a search between 100,000 and 1,000,000 records. The log says the size and why. Measured before: loads sent as one search ran at 0.8 to 1.0 million records an hour, loads of 7 to 11 searches at 1.65 to 1.84 million.
- **Personal (OneDrive) sites are left out of a source by their address** (`ExcludePersonalSites` in `audit.Source`; on for SharePoint; Admin > Sources and `Set-AuditSearchSource.ps1 -PersonalSites Exclude|Include`). A record is on a personal site when the host of its site, or with no site of its item, holds `-my.sharepoint` (`contoso-my.sharepoint.com`, or a government cloud's `-my.sharepoint-mil.us`). They are counted on Health as "Site: OneDrive personal site". A search for service SharePoint returns personal-site records labelled SharePoint in every field (2.4% of SharePoint records in a 7-day sample of one tenant), so the service test alone kept them.
- **`audit.usp_RemoveLeftOutRecords`: removes the held records that today's rules leave out**, personal sites and exclusion rules alike. Run with nothing, it counts them by source and reason and deletes nothing; with `@WhatIf = 0` it deletes them with their field rows and daily counts, 50,000 at a time, a line for each batch, so it can be cancelled and run again. `@SourceKey`, `@What` (`All`, `Rules`, `PersonalSites`) and `@StopAfterMinutes` narrow it; the time limit counts the deleting, not the finding, and always lets one batch through. It refuses while a load is unfinished, and stops cleanly when one starts. A value given as NULL is the safe one: NULL for `@WhatIf` deletes nothing.
- **Six exclusion rules for noisy activities, shipped off:** SharePoint's `PagePrefetched`, `FileAccessedExtended`, `FileModifiedExtended`, `PageViewedExtended` and `PreAuthTokenUsedExtended`, and Power Platform's `ApiEndpointCallEvent`. Switch one on in Admin > Sources. They are added once; one deleted stays deleted.
- **The search index is tidied after a load.** When 20 or more of its compressed row groups hold under 100,000 rows, and at least 10 more than the last tidy left, the load ends with `ALTER INDEX CS_AuditRecord_Search ... REORGANIZE` (online). **The load does this by itself only while the index holds under 50 million records**: above that it says how many groups are small and leaves the tidy to `EXEC audit.usp_CompressSearchIndex @Tidy = 1;` at a quiet time, or to `TidySearchIndex` = 1 in `audit.PipelineSetting` (0: never). Where `CompressSearchIndex` is 0 the index is left alone as before.
- **Admin > Health shows load pace and database size:** the last 12 loads with records, hours of data, records an hour (of data, and of the time from the load's start to its merge) and searches, a load of over 1,000,000 records sent as one search marked; and each database file's size, use and growth step, a step too small for the file marked.
- **A database the installer creates grows 1 GB at a time (data) and 512 MB (log)**, and refreshes statistics in the background (`AUTO_UPDATE_STATISTICS_ASYNC`), which the installer also turns on for an existing database. On an existing database it changes no file: it prints the statement to run where a file of 10 GB or more grows by percent or by under 256 MB.
- **The measuring files are in the repository**, `tools/measure`, described in docs/OPERATIONS.md ("Measuring"). The release still carries them with `.txt` added.
- **`Install-AuditSearchJobServer.ps1 -RecordsPerSearch 0`** stores `Auto`.

### Changed

- **A search's length comes from the busiest of the source's merged loads of the 14 days before the load's range**, not the last load; the busiest counts for at most three times the second busiest, so one freak load does not size two weeks. After a weekend the last load's rate made Monday's searches about ten times too long.
- **A result of 100,000 records or more is exported in the background** (`BackgroundExportRows` in the site's settings; 0 keeps the direct download for every size). The results page offers the background export, with and without the raw JSON, in place of the direct links, and counts as far as that number: it says "More than 100,000 records" where it said "More than 10,000". The direct download's address still answers for someone who has it.
- **`Check-ServerActivity.sql` answers without a right on the server.** Each of its server-wide results says in one line when the account may not read it, and three new results (the database's settings, what the load says it is doing, the database's files) need only the database.
- **Sizing in docs/DEPLOYMENT.md uses the measured 4.6 KB a record** (it said about 2 KB): about 1.4 TB for 300 million records.

### Fixed

- **A load's first searches overruled the stored share of Microsoft's count.** Microsoft's count runs high for SharePoint; the load stores the share its downloads come to (about 63%). Two quiet-hour searches at 97% and 83% moved the expected share to 87% within one load, and a normal search was then judged short and searched again as two halves: two extra searches, about 586,000 records downloaded twice. The stored share now carries the weight of 2,000,000 records, shared among a load's record types when it searches each on its own. A load that is stopped no longer stores its share (resumed, it would count its searches twice).
- **docs said OneDrive is left out by its service label alone.** README, SOURCES and DECISIONS now say what is checked and how.

### Known limits

- **The automatic search size has not run against a live tenant.** Its arithmetic and the pipeline's choice are tested; the mock service stands in for Purview. It applies only where `RecordsPerSearch` is `Auto`, 0 or not set, and every installation made before 1.1.17 has a number stored.
- **One share of Microsoft's count is kept for a whole source.** Whether quiet hours run near 100% and busy hours near 63% was not measured; if so, a quiet-hour search can still be judged against the wrong share, only less easily.
- **Tidying the search index was tried on 600,000 rows** (12 small row groups became 2). Its time on hundreds of millions of records, where hundreds of row groups are small, was not measured, which is why the load leaves an index of 50 million records or more to be tidied by hand. Under that it runs at the end of a load, inside the load's run.
- **Sizing from the busiest load costs searches in quiet hours.** With a fixed `RecordsPerSearch`, a source ten times quieter at night is searched at night in the short windows its day needs: up to about twice the searches a day for that source. Watch "Searches" on Health after the upgrade; raise `RecordsPerSearch` or `MaxSubmissionsPer24h` if the day's searches run out.
- **The stored share of Microsoft's count still drifts with the time of day.** Several quiet loads in a row raise it (about 0.63 to 0.82 over eight night loads of 200,000 records, by arithmetic), and the first busy searches after that can again be judged short and searched as halves until about a million records have corrected it. Not measured on a tenant.
- **Under `Auto`, whether a load searches each record type on its own is still decided against 1,000,000 records**, not the size the load chooses. `-RecordsPerSearch` takes 0 for `Auto`, not the word.
- **`audit.usp_RemoveLeftOutRecords` was tested on a handful of records.** Finding personal-site records reads every held record of the source, and its time on hundreds of millions was not measured: run the count first, in a quiet hour. Each run finds them again before it deletes, and the list it keeps while it works can take several GB of tempdb. A batch of 50,000 can lock the record table for as long as it takes, so a search waits for it unless the database has read-committed snapshot on (the installer turns it on where it can). It deletes for good.
- **A personal site is told by `-my.sharepoint` in the host**, compared as the database compares text: on a case-sensitive database a host written in capitals is kept. A record with neither a site nor an item address is kept. Records already held that have no Location filled are judged by their item's address.
- **The noise rules' names come from one installation's counts.** Whether those activities are noise for you is yours to decide; they are off.
- **The installer turns background statistics on at every run** where it finds them off; an administrator who wants them off turns them off again after an upgrade.
- **Health does not show free space on the disk**, only free space inside the files: the site's account may not read the server.
- **A million-row export was not timed.** On a database of 94,000 records an export of 82,338 rows took 2.6 seconds; at hundreds of millions of records the search behind it decides the time. Large results now go to the background, which has an hour.
- **"All users under" has still not been run against a real domain** (the build machine is not in one), as in 1.1.16.
- **`Check-ServerActivity.sql` without server rights was tried as a database user without a login**, not with a real limited login on SQL Server 2022.
- **Not built, from the same list of nineteen:** merging during a backfill's download (2), reading back fewer hours (4), optional record-table indexes (5), a columnstore for the big field table (6), and Power Platform's name-and-value list (7). Each waits for measurements.

## 1.1.16 - 2026-12-23

A leader and everyone under them can be granted access in one grant; exports reach a million rows, and 25,000 with the raw JSON; the search form takes typed dates under any time range, lists only the chosen service's kinds of activity, and folds "Refine by anything in the record" away.

**Install over 1.1.15:** run the database installer again (seconds: the grants table's rules change, its grants are kept), then rebuild the site and install it over itself on each web server (minutes). On the job server one script changes, `Start-AuditSearch.ps1`: copy it over the old one. A settings file that names `MaxExportRows` keeps its value: to get the new limit, set it to 1000000 in `appsettings.Production.json` (or remove the line) and recycle the app pool. Over 1.1.2 to 1.1.14 the upgrade guide has the steps.

### Added

- **A third kind of grant, "All users under", and its role, Researcher** (Admin > Access > Add a grant), beside Person and Group: the person you name can search, and so can everyone who reports to them, directly or through others. Give a name or an account, see how many people report to them, directly and in all, and make all of them Researchers at once. A Researcher may do what a Searcher does; Searcher and Admin are unchanged, and someone who holds one of them can be a Researcher too. Several can be granted. Reporting lines come from the Manager field in Active Directory, read over signed and encrypted LDAP as the site's own account: no list of people to keep, no Microsoft 365 permission, nothing to consent to. Someone who joins or leaves the organization is followed within about 10 minutes; a grant revoked stops at the next click. This kind cannot give Admin. The directory is asked only about people no other grant lets in, and not at all until an organization is granted.

### Changed

- **An export holds up to 1,000,000 rows** (`MaxExportRows`, 50,000 before; a million was already its ceiling) **and 25,000 with the raw JSON** (10,000 before). The raw JSON limit is a setting of its own, `MaxExportRawRows`, 1 to 25,000 and never more than `MaxExportRows`; a value out of range is brought into range, not refused. A file cut at its limit still says so in its last line. The rows still go to a temporary file as they arrive, not to memory: a million rows is a few hundred MB on the web server's disk, 25,000 with the raw JSON up to about 250 MB.
- **From and To can be typed into whatever the time range says.** Changing either one searches those dates, and the form then shows "Custom". Before, a style sheet kept them out of reach unless "Custom" was chosen first.
- **Kind of activity lists only the chosen service's kinds**, as soon as the service is chosen. The page sends every service's kinds and the style sheet shows the chosen one's; the site still sends no script. Before, the list followed the service only after the next search. "Every service" lists them all.
- **"Refine by anything in the record" folds away**, as "By Purview's own terms" does: folded until a refine row is in use.

### Fixed

- **Saving a search, or opening a saved one, answered 404 where the site is an application under another IIS site** (an address such as `https://host/auditsearch/`): both went to the root of the host. So did `/admin`. A test now opens every page under such an address and checks that each link, form and redirect stays there.
- **`Start-AuditSearch.ps1 -Stop` and `-Status` ended with "The variable '$LASTEXITCODE' cannot be retrieved because it has not been set"** in a new window. The stop had been asked for and the status shown all the same; the red line only made it look as if they had failed. After another command had failed in the same window, they could also end with that command's exit code.

### Known limits

- **Reading Active Directory was not run against a real domain.** The walk up the reporting line, the count and the pages were tested on a sample organization; the LDAP calls themselves need a domain-joined server. Try one leader on one web server first, and compare the count with what you expect.
- **Everyone granted this way sees every record**, not only their own organization's.
- **Reporting lines kept only in Microsoft Entra ID or an HR system are not seen**, nor is a second account whose Manager field is empty. The count before granting covers the leader's own domain; people in other domains of the forest get in but are not counted.
- **Without a script, the Time range list does not change while dates are typed.** It shows "Custom" when the search has run. Dates typed and then a quick range chosen: the typed dates win.
- **Hiding the other services' kinds is the browser's doing.** Checked in a Chromium browser (as Edge and Chrome are) by the styles it applied; the open list itself was not seen on screen, and Firefox and Safari were not tried. A browser that does not hide them shows every kind, as before. A kind of another service chosen all the same is dropped and the search runs over the whole service, as before. Past 30 services, every kind stays listed.
- **A kind chosen before the service is changed** stays shown in the box until the search runs, and is then dropped.
- **Exports of a million rows were not timed.** With the page's limit of 300 seconds a big export may time out on the page; "Export in the background" has an hour. The sample data used by the tests holds 300 records.

## 1.1.15 - 2026-12-21

The person repair can be stopped within an hour's work and fitted into a download, and the installer's estimate for the site index is the measured one.

**Install over 1.1.14:** run the database installer again (seconds: the site index is already built). The site and the job server's scripts are unchanged apart from the version number. Over 1.1.2 to 1.1.13 the upgrade guide has the steps.

### Fixed

- **The person repair works an hour of records at a time**, not a day. `audit.usp_RepairRecordUser` changed a whole day in one transaction: on a busy SharePoint day that was nearly nine million records and half an hour with no line of progress, and cancelling it took as long to undo. Each hour is now its own transaction with its own line and a running total, so cancelling loses an hour at most and the next run carries on. `@StopAfterMinutes` ends the run by itself, to fit it into a load's download. The count (`@WhatIf = 1`) still goes a day at a time. Measured on that server: about 13 million records an hour at MAXDOP 8.
- **The installer's estimate for the site index was too short.** It said about a minute for each 25 million records; on a server holding 50 million records the build took six and a half minutes with the database at MAXDOP 8, so the installer and the 1.1.14 install note now say about 3 minutes for each 25 million.

### Known limits

- **The hourly repair was run only on test records.** The pace quoted comes from the daily version on a server holding 45 million SharePoint records; an hour at a time should not be slower, but it was not timed.
- **The repair does not look for a running load.** Run during a download it is safe, since a download does not write the record table; overlapping a merge, the two wait on each other or one fails with a deadlock. `@StopAfterMinutes` is the way to keep it inside a download.
- **`@StopAfterMinutes` is checked between hours**, so the run ends up to one hour's work after the limit: a minute or two on a busy source.

## 1.1.14 - 2026-12-21

The person shown is the account the record names, the site does not stall while a load merges, the load can be stopped without losing work, and one script starts it from a settings file.

Seen on a server loading SharePoint, Power BI and Power Platform: the Person list showed `i:0h.f|membership|...@live.com` and bare directory ids, because the load kept the audit search's own user value and read the `UserId` inside the record only when that was empty; Admin > Health answered "Something went wrong" during a merge's fourth step; Ctrl+C during a merge threw hours of merge away; and a `RecordsPerSearch` typed as 6,000,000 failed every load.

**Install over 1.1.2 to 1.1.13:** the upgrade guide has the steps. Stop the load, run the database installer (it builds the site index once: about 3 minutes for each 25 million records), rebuild and copy the site. To put right the person of the records already held, run `EXEC audit.usp_RepairRecordUser @WhatIf = 0;` with no load running.

### Fixed

- **Person is the `UserId` inside the record**, as Purview shows it: an email address for nearly every record. The search's own value (a directory id, or SharePoint's `i:0h.f|membership|...@live.com` key) is used only when the record has none. On a database of real records the held value was an address in 257 of 94,466 records, and the record's own `UserId` in 93,427. Records already held are put right by `audit.usp_RepairRecordUser`: with nothing passed it counts what would change; with `@WhatIf = 0` it changes them a day at a time from each source's field table, and can be stopped and run again.
- **The site answers while a load merges.** The pipeline turns read-committed snapshot on at its start when it is off (the installer leaves it off when it is run during a load, and every page that reads records then waits behind the merge). Where it is still off: a search or a record waits 5 seconds and says a load is writing, in place of 60 seconds or an error page; Admin > Health shows the rest of the page and names the part the database did not answer for, and says the setting is off and the statement that turns it on. Every page was requested while a writer held the record table: none stalls or fails.
- **A setting out of range no longer fails the load.** `RecordsPerSearch`, `MaxSubmissionsPer24h`, `LookbackHours` and `MaxRunHours` in `audit.PipelineSetting` are brought to the nearest value the load takes, with a warning in the log saying what was set and what is used. The most for `RecordsPerSearch` stays 5,000,000.
- **Long names in the lists beside the results wrap**, and their counts stay on the same line.

### Added

- **`Start-AuditSearch.ps1`: one command starts the pipeline.** The first time, give it the connection and sign-in values; it writes them to `production.settings.psd1` beside itself (no secret is in it: a certificate is named by its thumbprint). After that `./Start-AuditSearch.ps1` reads the file. `-SaveOnly` writes the file and starts nothing; a value given later replaces that one value; `-Status` shows where each source stands; `-Stop` asks the running load to stop.
- **A safe stop.** `./Start-AuditSearch.ps1 -Stop` (or `Invoke-AuditSearchLoad.ps1 -RequestStop`) from another window: a download stops within seconds and is resumed by the next run; a merge finishes first, then the run stops. The console says, when a merge starts, that Ctrl+C would throw it away.
- **The search index is compressed after each load** (`audit.usp_CompressSearchIndex`), so searches do not slow down as loads add records. Searches go on meanwhile. `CompressSearchIndex` = 0 in `audit.PipelineSetting` turns it off.
- **A site has its own index** (`IX_AuditRecord_Location`), so a search for one site reads that site's records only. Its key is the first 400 characters of the site, which an index key can hold whatever the length of the address.
- **A search that reads every record of a big range says so first.** "Address contains" or a refine row, with no person, site, item or IP address, over more records than `AuditSearch:BackgroundSearchRecords` (150,000,000; 0 for never): the page offers "Run it in the background" and "Run it here anyway" in place of running into its time limit.

### Known limits

- **Not tested on a live tenant.** The stop, the resumed load, the merge and the compression were run with the real loader against the mock of the audit API (a download stopped part-way, resumed, 822,858 records merged, none twice); the person fix on test records and on a database of real records, read only.
- **The site index was not timed at scale.** The 112.8-million copy used for 1.1.13 was gone; there a site search took 1 to 4 s through the search index. What the new index adds to each merge, and its size, were not measured: expect the build to take minutes on a large table and each merge a little longer.
- **The repair of records already held was run on test records only.** It updates every record whose person differs, a day at a time; on tens of millions of records expect it to take hours and to grow the log. Until it is run, older records keep the directory id or key, and a search by email finds only records loaded since.
- **A record with no `UserId` inside** (14 of 84,844 SharePoint records on the database looked at) keeps the search's value, and system accounts keep the name Microsoft gives them (`app@sharepoint`).
- **Turning read-committed snapshot on disconnects the site's sessions for a moment**, once, at the pipeline's start. The account the pipeline runs as needs the right to alter the database; without it the log says so and gives the statement.
- **With snapshot still off, a search during a merge is refused after about 10 seconds**, not answered. A background export waits as before.
- **A stop during a download** downloads again the searches that were part-way. **Ctrl+C during a merge still throws the merge away**: use `-Stop`.
- **The heavy-search notice counts by whole days** from the daily counts, and does not start the background run by itself: a page that is only opened starts no work.
- **`production.settings.psd1` is read as data, not run**, and is left out of source control. Whoever can edit it chooses the database the load writes to.

## 1.1.13 - 2026-12-21

A search that matches few records or none answers in seconds on a hundred million records; the search page says which dates each service holds; and a resumed load counts what it had already downloaded.

Seen on a server holding SharePoint records by the hundred million: a search for one kind of activity on one site ran 60 seconds and timed out. The site had been typed without its last "/", so nothing matched, and a search that matches nothing read the whole record table to find that out. On the same page the From and To boxes looked like part of "Last 30 days", and nothing said that the service's records ended three weeks back. In the load's console a resumed load showed "1,019,212 of ~2,979,921 records found so far written" with nothing left to download: the first figure counted this run, the second every search of the load at Microsoft's count.

**Install over 1.1.2 to 1.1.12:** the upgrade guide has the steps. Stop the load, run the database installer (the search procedure changed), rebuild and copy the site. Nothing has to be set.

### Fixed

- **A search finds its matches before it reads records.** It looks through the search index (`CS_AuditRecord_Search`) once; up to 500,000 matches answer the page, the count and the counts beside the results by themselves. Only a search with more matches than that reads the record table backward, as every search did before: that is instant when matches are everywhere and reads the whole table when they are few. Timed on 112.8 million SharePoint records over 94 days (a test copy; 8 cores, 31 GB, MAXDOP 8), a 120-day range: one kind of activity on one site with no match 3.5 s, a site with 188 to 56,000 matches 4.1 s, a busy site 1.3 s, everything in a service 1.0 s, one person 0.2 s, one IP address 0.1 s, page 200 of a busy site 1.2 s. On 30 million records the same no-match search took 0.2 s, and 22 to 24 s with the statements of 1.1.12.
- **A site matches with or without its last "/".** Records hold a site as `https://.../sites/Name/`; typed without the "/" it matched nothing.
- **"Address contains" is four times cheaper a record** (upper case compared byte by byte, the same matches) and runs on every core the database allows: 6.8 s on 30 million records where it took 60 s, 27 s on 112.8 million.
- **The search page says what is held.** Under the title, "Held now" gives each service's first and last record; above the results a line says so when the time range reaches past what is held ("only ... of this time range is held. Nothing after ... is loaded yet."). An error, with the offer to run the search in the background, is shown above the form, not under it.
- **From and To belong to "Custom".** The option reads "Custom: the From and To dates"; under any other choice the two boxes are greyed, cannot be clicked into, and show what the choice covers. Dates typed over a quick range all the same are the ones searched.
- **The load's progress line counts the whole load.** "written" includes what the load had downloaded before this run, and "found" counts a finished search at what it brought and a waiting one at the source's usual share of Microsoft's count. The Health page's figures follow the same rule. The time left still goes by this run's own pace.

### Known limits

- **Not timed on a live tenant, nor above 112.8 million records.** The copy was synthetic SharePoint records, one service, on one PC with nothing else running; its indexes were rebuilt just before, so its search index was fully compressed. A server whose index has many rows not yet compressed by SQL Server's background task reads those more slowly.
- **"Address contains" and the refine rows still read every record the other filters leave**: 27 s for 112.8 million with no match. Pair them with a person, a site or a shorter range, or run them in the background.
- **A search of everything costs more than before**: about 1 s where it took 0.4 s, for the look that every search now starts with.
- **Each search may use every core the database's MAXDOP allows** for a few seconds. Many people searching at once were not timed.
- **The greyed From and To are a style sheet's doing** (the site sends no script, by design): the keyboard still reaches them, and what is typed there is used. A browser without `:has()` (before 2023) shows them as before.
- **"Held now" is read once a minute**, from the first and last record of each service: a gap in the middle of a service's records is not shown.
- **The Service list showing another service than the one searched**, seen once on a screenshot, was not reproduced; the form no longer lets the browser fill fields back in (`autocomplete="off"`).
- **The progress line was tested with the mock of the audit API**, not on a live tenant.

## 1.1.12 - 2026-12-20

A search is no longer searched again as two halves because Microsoft's record count for the source runs high.

Seen on a server loading SharePoint: every search downloaded 68% to 82% of the records Purview said it had found. The load takes a download under 85% of the count as cut short and searches its hours again as two halves; the halves came back at the same share, so nothing had been missing. Each search cost three of the day's searches and two downloads, on a tenant where the day's searches are what the load waits for.

**Install over 1.1.2 to 1.1.11:** the upgrade guide has the steps. Stop the load, run the database installer, copy the site. Nothing has to be set.

### Fixed

- **A download is held against what the source's counts usually come to, not against the count itself.** The load works out the share of Microsoft's counts that a source's downloads come to, from the searches it has loaded, and searches hours again only when a download is under 85% of that share. Where the count runs 30% high, a download of 70% of it is whole, and one of 55% is still searched again. A share under 40% is not believed.
- **What a load finds is kept for the next one** in `audit.PipelineSetting`, a row a source (`ReportedCountRatio.SharePoint`), and the load's log says when a source's counts run high and what its downloads are held against.
- **A source whose counts are not known yet downloads one search before it sends the rest.** If that one comes back short it is searched again as two halves, once, and what the halves bring settles the share before anything more is sent. Before, a dozen searches went out at once and each was searched twice.

### Known limits

- **A source that really loses a steady share of every download looks the same as one whose count runs high**, and is loaded the same way. The halves are the check: they search the same hours again, and where they bring back more than the first search did, the share stays near 100% and short downloads go on being searched again. Nothing in the logs seen says records are lost; the load cannot prove they are not.
- **Tested with the mock of the audit API** made to report counts 43% high, not on a live tenant.
- **The first load after the upgrade learns the share** from one search searched twice, a source; a load left unfinished learns it from the searches it has already loaded, at once.
- **To make a source learn again**, delete its row: `DELETE FROM audit.PipelineSetting WHERE Name = N'ReportedCountRatio.SharePoint';`
- **A first load of a new source starts a little slower**: it waits for one download before it sends the other searches.

## 1.1.11 - 2026-12-20

An audit search is sized to hold a million records, twice what it held: the same load takes about half the searches.

Microsoft allows a tenant about 200 audit searches in any 24 hours, and on a tenant of millions of records a day that allowance, not the server, is what a first load waits for. A search was sized for 500,000 records, so a million records took two searches where Microsoft's limit of a million a search allows one.

**Install over 1.1.2 to 1.1.10:** the upgrade guide has the steps. Stop the load, run the database installer, copy the site. Nothing has to be set: the new size is the default.

### Changed

- **A search is sized for 1,000,000 records** (500,000 before). A source of 4 million records a day is loaded in about 4 searches a day in place of 8. The first search of a load, the windows after it and the choice to search each record type on its own all follow the same figure.
- **`RecordsPerSearch`** in `audit.PipelineSetting` sets it (10,000 to 5,000,000; 1,000,000 when the row is not there), read at the start of each run. `tools\Install-AuditSearchJobServer.ps1 -RecordsPerSearch` writes it. A load run by hand takes `-TargetRecordsPerWindow`, whose default is the same.

### Fixed

- **A search that found a million records and downloaded them is kept.** When Microsoft's answer did not say whether a search was over its record limit, a download of 980,000 records or more was thrown away and its hours searched again as two halves: three searches and two downloads for records already in hand. Now the download is held against the count the search itself reported, and is searched again only when it came back short of it (under 85%), or when the search reported no count at all.

### Known limits

- **Not measured on a live tenant.** The sizing was tested with the mock of the audit API and by the loader's own rules; how often a real search planned for a million comes back over Microsoft's limit is not known. A search over the limit is searched again as two halves, which costs three searches for its hours, so a source whose volume swings a lot from hour to hour can gain less than half, and in the worst case nothing. The log says "split" each time: where it does so often, set `RecordsPerSearch` to 500000, which is what it was.
- **Fewer, larger downloads.** Each search downloads on one stream. With half as many searches, fewer run side by side at the start and the end of a load, and a search that has to be run again costs a larger download.
- **A search that Microsoft cuts off without saying so and whose count is wrong by less than 15% is taken as whole.** The count is Microsoft's own and approximate; the warning "records reported, ... downloaded" in the log still names any gap.
- **A load left unfinished by an earlier version** keeps the searches it already planned at their old size; only the ones planned from now on are larger.

## 1.1.10 - 2026-12-20

A merge stopped by a deadlock is run again by the load on one core, in place of failing the run.

Seen on a server loading 12 million records a day with MAXDOP 8: the merge of one load ended with "Transaction was deadlocked on lock | communication buffer resources with another process and has been chosen as the deadlock victim", and the run failed. Run again, the same merge failed the same way at the same place, 96 seconds into step 2. Nothing was lost (the merge is one transaction), but that load could not be merged and every source waited behind it. A deadlock that names "communication buffer" is between the threads of one query: it does not happen when the query runs on one core.

**Install over 1.1.2 to 1.1.9:** the upgrade guide has the steps. Stop the load, run the database installer, copy the site.

### Fixed

- **A merge that is the victim of a deadlock is run again, on one core.** The load sets the database's MAXDOP to 1 for that merge and puts it back when the merge ends, whether it finished or not; the log says both. Up to four tries in all. Any other error fails the run at once, as before. The value to put back is kept in `audit.PipelineSetting` (`MaxDopToRestore`) meanwhile, and every run starts by putting back what a killed run left.
- **The merge asks to win a deadlock** (`SET DEADLOCK_PRIORITY HIGH` in `audit.usp_MergeAuditSearchLoad`): SQL Server stops the other side first, a search or a page of the site, which is run again in seconds where a merge of millions of records is not.
- **A deadlock during the download no longer turns off the work done during it.** A field scan or a round of windows stopped by a deadlock is done again, up to three times in a load; before, the first one left all the rest to the merge at the end.

### Known limits

- **Why that merge deadlocks with itself is not known.** It could not be made to happen here, so the statement at fault is not fixed: the merge of such a load is run a second time, on one core, and that merge is slower. On that server the merge went through once the database was set to MAXDOP 1 by hand, which is what the load now does by itself. The load doing it was tested with a deadlock made on purpose (two sessions taking two rows in opposite order), which raises the same error, 1205.
- **While such a merge runs, searches run on one core too**: the setting is the database's.
- **An account that may not change the database's MAXDOP** has the merge repeated as it was, with a warning. docs/OPERATIONS.md has the two lines to run by hand.
- **A search that loses a deadlock to the merge fails** with the site's usual reference; run it again.
- **The retry is not in the purge or the installer.** A deadlock there fails the step as before; the next run does it again.

## 1.1.9 - 2026-12-19

Fixes a fault in 1.1.8 that stopped every run that found a load left unfinished. And the record table can be split by day, so the purge empties whole days at once in place of deleting their rows. A choice, for a database that takes in millions of records a day; nothing changes for a database that does not ask for it.

Measured here (8 cores, SQL Server 2025): a purge of 512,000 records and their 855,000 field rows, two days past retention, took 407 s by deleting rows and takes 1 s in a database split by day; both leave the same records, field rows and daily counts. Splitting a database of 94,000 records and 35 field tables took 80 s.

**Install over 1.1.2 to 1.1.8:** the upgrade guide has the steps. Stop the load, run the database installer, copy the site. To split by day, add `-PartitionByDay` to the database installer's line, once.

### Added

- **`Install-AuditSearch.ps1 -PartitionByDay`.** Splits `audit.AuditRecord` and every field table by the day of the record (UTC), one partition a day (`audit.usp_PartitionByDay`). Every index is rebuilt once, online where the edition can. A run that is stopped carries on when run again. Field tables made later are created split.
- **The purge empties whole days.** In a database split by day, the days wholly past retention are emptied at once (`TRUNCATE TABLE ... WITH (PARTITIONS)`), the record table and then each field table, and their partitions folded away. Only the hours of the boundary's own day are deleted row by row, as before. If the purge cannot have a table to itself within a minute, it says so and deletes the rows in batches.
- **The merge makes the day partitions its load needs** before it starts, and the purge the one at the retention boundary (`audit.usp_EnsureDayPartition`).

### Fixed

- **A run with a load left unfinished failed in 1.1.8** with "The property 'SkipToUtc' cannot be found on this object", before doing any work: the check for a load to drop after `-StartDaysBack` read a list of sources that did not hold the column. Every run that found an unfinished load was stopped by it; one that found none was not. On a server on 1.1.8, installing 1.1.9's `Invoke-AuditSearchLoad.ps1` is the fix.

### Changed

- **In a database split by day, a record is its RecordId at its time.** The unique index on RecordId becomes (RecordId, CreatedUtc), and the merge's check for records already held looks for the same RecordId at the same time. docs/DECISIONS.md says why.

### Known limits

- **The split cannot be undone** by the product: there is no switch back.
- **While the split runs, the search columnstore is gone**, so searches with a "contains" or a filter on a field fail until it is rebuilt at the end; the rest go on where the edition rebuilds online, and wait where it does not.
- **A RecordId delivered again under another time would be stored twice** in a database split by day. Not seen in Purview's data.
- **A day gets its partition before its records.** Every merge and purge makes the days up to a week ahead. SQL Server will not split a partition that holds rows under a columnstore, so a day that missed its turn (a database not loaded or purged for over a week, then records of an older day) stays in a wider partition: its records are stored and searched as any other, the log says so, and the purge deletes that partition's rows in place of emptying it.
- **An index added by hand to the record table or a field table** and not split by day makes the purge fall back to deleting rows.
- **Adding records is no faster.** The split speeds the purge only.
- **Not tested:** the split on a table of millions of records (its time grows with the table: every index is rebuilt once), on an edition that cannot rebuild online, and beside searches in use. The purge's fall-back to deleting rows when it cannot have a table to itself was not run under a real lock.

## 1.1.8 - 2026-12-19

A merge about 11 times faster on several cores, most of its work moved into the download, and two ways to catch up sooner: a source can skip ahead, and a database can use more cores than its server allows.

Measured here on 500,000 SharePoint records (8 cores, SQL Server 2025): the merge took 2,963 s in 1.1.7 and takes 274 s. Looking for new fields went from 314 s to under 1 s, reading the fields from 67 s to 6 s, and making the fields searchable from about 2,500 s to 188 s. With the database at MAXDOP 1 the same merge takes 752 s, about 4 times faster than 1.1.7 on 8 cores.

**Install over 1.1.2 to 1.1.7:** the upgrade guide has the steps. Stop the load, run the database installer (it adds two tables, columns to four more and the new procedures; nothing is rebuilt), copy the files to the job server, rebuild and reinstall the site for its version number, then start the load. On a server kept at MAXDOP 1, add `-DatabaseMaxDop` to the installer.

### Added

- **A source can skip ahead.** `tools/Set-AuditSearchSource.ps1 -SourceKey SharePoint -StartDaysBack 25` makes that source's next load start 25 days back, for a source so far behind that its oldest days are not worth the searches. The days before that stay unloaded; what is loaded stays; retention is not changed. A load of that source left part-way before that point is dropped at the next run. `-StartDaysBack 0` takes the skip away. `FirstLoadDays` only ever applied to a source never loaded.
- **`Install-AuditSearch.ps1 -DatabaseMaxDop`.** Sets the database's own MAXDOP, so merges and searches use several cores on a server kept at MAXDOP 1, and no other database changes. The installer and every merge's log now say how many cores a query in the database may use, and warn when it is one.
- **The merge's line counts what it has written.** While records are added and while their fields are made searchable, the line every 15 seconds ends with, for example, "412,000 of 1,029,024 record(s) written so far". It needs VIEW DATABASE STATE; without it the line is as before.

### Changed

- **Lists are read once.** A source's list tables (SharePoint has 27) each decompressed and parsed every record of the load to find the few that hold the list. One pass now keeps the parts of each record that some list starts from, and each table reads only those. On 20,000 records the 28 tables took 184 s and take 15 s, with the same rows.
- **The biggest statements use the cores the database allows.** SQL Server ran the statements that decompress and parse every record on one core with seven idle. They now ask for a parallel plan; the main field table went from 16 s to 4 s for 20,000 records on 8 cores. MAXDOP still rules: at MAXDOP 1 nothing changes.
- **The engine reads each record's fields as it downloads.** The searchable fields (item, location, result and the rest) and the count of each JSON element are worked out in the load engine, in place of SQL Server decompressing and parsing every record twice more at the merge. A record the engine is not sure to read exactly as SQL Server does is left to SQL Server, as before.
- **Windows are looked through, and merged, while the rest download.** A window that has landed is checked for new fields at once. Windows checked are merged in rounds (100,000 records, or after a minute), each round in its own transaction, so the merge at the end has only the last windows left. The setting `MergeDuringDownload` = 0 goes back to one merge at the end.
- **A load does not search hours that will have expired when it is merged.** Its start moves forward by the time the source's last load took (12 hours at most), and the log says so.
- **The loader installs the field procedures too**, so a job server updated without the database installer still gets them.
- **Tests:** the engine tests check the engine's fields, its element counts, the skip-ahead range, the cores line, when a round is due and the merge's counts; the SQL integration test checks rounds (only landed and checked windows, the final attempt only, a boundary record once, a round rolled back, the totals added up, the load closed), a key written twice, and the engine's fields against SQL Server's on ten sample records.

### Known limits

- **A load no longer arrives all at once.** With rounds, its records become searchable while it still downloads, and a load that fails part-way leaves the rounds already merged; its next run finds them already held. Health's figures for a load in progress count the rounds so far.
- **Rounds help only where windows land at different times.** Windows of one size that download side by side land together near the end, and are then merged by the merge at the end, as before. In a test load of 700,000 records a day here, one round merged 13 of 23 windows during the download and the merge at the end took 48 s in place of 114 s.
- **The gain from several cores needs `-DatabaseMaxDop` on a server kept at MAXDOP 1.** The one-core figure above was measured while other tests ran on the same computer. 1.1.7 was not measured on one core.
- **Adding the records themselves is not faster** (80 s for 500,000 here): the record table has eight indexes, and SQL Server maintains them on one core.
- **Splitting the record table by day, for a purge that drops whole days, is not in this release.**
- **`-StartDaysBack` was run against a test database only.** Its range is covered by the engine tests; dropping a load left part-way before the skip point was not run.
- **The engine's fields were compared with SQL Server's on 94,466 real records of four sources here (86,587 read by the engine, none differing) and on two test loads of 1.4 million.** A record of a shape not seen there that the engine reads differently would store a different item, location or result for that record.
- **The loads were tested against a stand-in for Microsoft Graph, not against a tenant.**
- **The 1.1.5 known limits still stand.**

## 1.1.7 - 2026-12-19

Health no longer counts records that retention has already removed, and a merge says what it is doing while it runs.

**Install over 1.1.2 to 1.1.6:** the upgrade guide has the steps. Run the database installer: it adds three columns to `audit.Load` and the new procedures. The next purge mends the counts already wrong.

### Fixed

- **Records held counted records already gone.** The daily counts behind Admin > Health's "Records held" were cleared a whole day at a time, so the day the retention boundary falls in kept the counts of the hours just deleted. A first load that ends near the boundary showed, for example, 1,491,287 records held, and "never" as the oldest and newest, as none was left to search. The purge now counts that day again from the records it still holds, and Health counts no day before the boundary, and nothing for a source with no record left.

### Changed

- **The merge says what it is doing.** Its first step, which reads every downloaded record for new fields and takes minutes on millions of them, printed nothing, so the merge's line said "at: starting" throughout. The merge now has 5 numbered steps, each announced as it starts, and says when it waits for another merge to finish. Its line comes every 15 seconds, not 30, with the step, what it does, and how long it has been on it: `Merge running for 3m10s | step 1 of 5 (looking for new fields in 1,599,850 downloaded record(s)) for 2m40s`. Admin > Health shows the same step while a merge runs. A step still gives its counts only when it ends: SQL Server reports no progress inside one statement.
- **Tests:** the SQL integration test checks that the purge recounts the boundary day and that Health's count leaves out days past retention; the engine tests check the merge's line.

### Known limits

- **The merge step on Health has not been seen during a real merge.** The loader writing it and the page's query reading it were checked on a test database; the page itself was checked only without a merge running.
- **The 1.1.5 known limits still stand.**

## 1.1.6 - 2026-12-19

The job server installer no longer says the scheduled task is registered when it is not.

**Install over 1.1.5:** copy the files, then run `tools/Install-AuditSearchJobServer.ps1` again if its last run printed "Access is denied". **Over 1.1.2 to 1.1.4:** the upgrade guide has the steps.

### Fixed

- **A refused task registration was reported as done.** When `Register-ScheduledTask` was refused ("Access is denied"), the installer printed the refusal and then "Task 'Purview Audit Search load' runs every 6 hour(s)", so the load looked scheduled and never ran. It now stops with the reason: if a task of that name already exists under another account (a task left from an older install, say), it names that account and says to delete the task first. It then reads the task back and stops unless it runs this script as the account given, so an older task of the same name can no longer pass for the new one. Setting the account's right to the certificate's key stops the same way when refused.
- **Tests:** the site installer tests check that the registration stops the installer when refused, and that the task is read back.

### Known limits

- **The 1.1.5 known limits still stand.**

## 1.1.5 - 2026-12-19

A busy source re-reads 6 hours for late records at each run, not 24.

**Install over 1.1.4:** copy the files; nothing else (no database or site change, the site's version number aside). **Over 1.1.2 or 1.1.3:** as for 1.1.4: stop the load, run `Install-AuditSearch.ps1`, rebuild and reinstall the site. The upgrade guide has the steps.

### Changed

- **A busy source reads back 6 hours, not 24.** Every load re-reads the hours before where its data ends, for records Purview delivers late (`LookbackHours`, 24). A source whose last load averaged 1 million records a day or more now re-reads `BusyLookbackHours` (6) instead, when that is shorter, and the load's log says so. At 4 million records a day and a run every 6 hours, 24 hours re-read made each run read 30 hours: 20 million records a day to keep 4 million. 6 hours reads 8 million. Set with `tools/Install-AuditSearchJobServer.ps1 -BusyLookbackHours` and `-BusyRecordsPerDay` (0 turns it off), stored in `audit.PipelineSetting`. A source never loaded, or quieter, keeps `LookbackHours`.
- **Tests:** seven lookback tests (busy, just under, never loaded, a shorter lookback kept, turned off, set).

### Known limits

- **A record Purview delivers more than 6 hours late is missed for a busy source.** Microsoft says most records arrive within a few hours but some take up to a day. Where every late record matters more than the load's time, set `BusyLookbackHours` to 24.
- **The 1.1.4 known limits still stand.**

## 1.1.4 - 2026-12-19

Faster first loads, a log that says what the load is doing every 15 seconds, searches and Health that no longer wait for a load, and exports that run in the background. Then the fixes from an adversarial review of the change.

**Install over 1.1.2 or 1.1.3:** stop the scheduled load, run `Install-AuditSearch.ps1` again (it builds the search columnstore once, about a minute for each 5 million records, and turns on read-committed snapshot), build the site and run `web/Install-AuditSearchSite.ps1` again in an elevated Windows PowerShell 5.1, then start the load again. The upgrade guide has the steps.

### Added

- **Each record type can have its own windows.** A big load of a source that lists two or more record types (Power Platform, Power BI, or SharePoint once its types are listed) searches each type on its own, with windows sized for its own volume, so a type with ten times the records of another no longer sets the size for both. A small load (an hourly run) stays one search a window. A load that would need more than half the day's searches this way stays one search a window. `Invoke-AuditSearchLoad.ps1 -WindowPerRecordType Off` turns it off. SharePoint filters by service, so it is split only once its record types are listed: a big load prints the list its records hold and the command that sets it (SOURCES.md, "Search each record type on its own").
- **Background exports and a My exports page.** "Export in the background", beside the export links and offered when a search runs out of time, runs the same search and the same CSV on the server without the page's time limit (`BackgroundExportTimeoutSeconds`, 3,600). The file is kept compressed in the database for `ExportKeepHours` (24) and downloaded by the person who asked, and only them. Asking, downloading and cancelling are logged. Up to 3 waiting or running a person; each web server runs one at a time; a job whose server stops is run again (3 tries). The site installer now keeps the app pool running (no idle timeout, AlwaysRunning, and preload when IIS's Application Initialization is installed), so queued exports run with nobody browsing.
- **A progress line every 15 seconds** (was 60): how much of the range is loaded, how many searches Purview is still running and for how long, the hours not searched yet, the records the finished searches found and how long their download will take, the download streams, and the day's searches used.
- **The merge says where it is.** Each of its four steps is logged as it starts, with its counts, and a line every 30 seconds names the step running, so a merge of millions of records never looks hung.
- **Admin > Health shows a running load's progress:** how much is searched and written, the searches Purview is running and since when.

### Changed

- **Fewer, fuller loads.** A load is sized from the last one when it held at least 10,000 records, with no growth limit (it grew fourfold a load); a quiet source grows sixteenfold, up to 180 days. A source of 4 million records over 180 days is now two loads, not about six, each of which waited for its own searches.
- **Smaller windows, more at once.** A window is sized for 500,000 records (600,000), 12 searches run at once (was 6), and downloads use 8 to 16 streams (4 to 8). A window's pages are read one after another, so smaller windows download side by side.
- **A source is measured before it is searched.** A source with nothing known of it sends one 2-hour search first and sizes the rest from what it finds. Planned blind, a busy SharePoint opened with a dozen searches over the record cap, each split and searched again; an empty source used one search for each window in flight (9 for 57 hours here; now 1 to 3). A later load starts from the last load's records an hour.
- **A search that downloads far fewer records than it reported is searched again** as two halves, once (a live SharePoint search: about 1.5 million downloaded of 1.9 million reported). Short again, it is loaded with both numbers kept in its window row and in the log.
- **Searches and Health no longer wait for a load.** The installer turns on read-committed snapshot, from the connection that holds the run lock, so no load is cut off; when a load is running it prints the command instead.
- **Faster counts beside the results.** A columnstore index of the searchable columns (`CS_AuditRecord_Search`) answers the counts and the counts beside the results. The page of results keeps reading the table from its newest end.
- **Admin > Health reads its counts from the daily summary**, not a count of every record.
- **The site keeps the catalog for a minute** instead of reading four tables on every page; an Admin change drops it at once on its own server.

### Fixed

- **Saving a search failed with an error page.** The site's database role lacked UPDATE on `app.SavedSearch`, which saving needs, so every Save failed (500).
- **A page left open across an app pool recycle failed when its form was sent.** The keys that sign the site's forms were kept in memory and lost at each recycle, and could not be shared by two web servers. They are now kept in the database (`app.DataProtectionKey`).
- **Fixes from the adversarial review:**
  - a big load of a service-only source stopped on a variable never set (strict mode);
  - two web servers could run the same background export twice, and fail one still running: a run now holds a claim token, says it is alive every minute for the whole run, the upload included, and only its own run can finish it;
  - a failed merge wrapped its error and lost its last messages;
  - Graph giving no record count made a new record type's searches go one at a time, blind;
  - a window searched again in halves could be split again after a restart;
  - the loader's schema step could time out building the columnstore on a large table (no time limit now);
  - Health showed a load of several record types as done when one was;
  - a download held a database connection for as long as the browser took (it is copied to a temporary file first).
- **Tests:** engine tests for windows by record type, a short download searched again in halves, measuring a source first, the lane budget, the new load sizes and the progress line; page tests for background exports, the grants and the catalog cache.

### Measured

On a copy of this computer's records, 4.18 million rows, SQL Server Developer on a laptop (best of two runs):

| Search | 1.1.3 | 1.1.4 |
|---|---|---|
| Record counts (Admin > Health) | 0.40 s | 0.00 s |
| All services, 180 days, with counts beside the results | 0.24 s | 0.23 s |
| SharePoint, 7 days, with counts | 0.24 s | 0.25 s |
| One activity or a person, 180 days | 0.01 s | 0.01-0.02 s |
| Object contains a word, 180 days | 0.94 s | 3.27 s |
| Object contains a word, 180 days, with counts | 33.75 s | 4.18 s |

"Contains" with counts is eight times faster; alone it is slower on this copy (3.3 s against 0.9 s), and it is a known limit below. Read-committed snapshot means none of these wait for a running merge.

### Known limits

- **Not tested against a real tenant at scale.** The load changes were tested with the mock Graph server and a load of this tenant's few thousand records. The first big load will show how Purview's search time responds to smaller windows and more searches at once; `-TargetRecordsPerWindow`, `-MaxQueriesInFlight` and `-WindowPerRecordType Off` go back toward 1.1.3's behavior.
- **SharePoint is split by type only once its types are listed,** and a type not on the list is no longer loaded.
- **A background export can only be cancelled between rows:** a search slow to return its first row runs on until it does. A background export runs on the web server, not the job server.
- **The form keys are stored unencrypted in the database,** readable by the site's role and the database's owners, as the records themselves are.
- **Health's record count can run up to a day high per source** after a purge: the purge removes the cutoff day's records but keeps that day's row of the daily summary until the next day.
- **A "contains" search without counts is slower than in 1.1.3** on the 4 million row copy (3.3 s against 0.9 s), while one with counts is eight times faster (4.2 s against 34 s).
- **The 1.1.2 known limits still stand,** except "Searches wait while a load merges", which read-committed snapshot fixes.

## 1.1.3 - 2026-12-18

A first load can start less far back than the retention, so a new install is searchable in hours, not days, and builds up to the full retention as the days pass.

**Install over 1.1.2:** copy the files and, to use it, run `Install-AuditSearch.ps1 -FirstLoadDays 30` again (or set it in Admin > Sources). Build the site and run `web/Install-AuditSearchSite.ps1` again for the new Admin field. No schema change.

### Added

- **`FirstLoadDays`: how far back a source's first load starts.** 1 to 180 days, or 0 (the default) for the retention boundary as before. With 30, a source that has never been loaded reads only the last 30 days; records are then kept for `RetentionDays` (180 unless set), so the store fills up to 180 days over the next five months. A source already loaded carries on from where its data ends and is not changed; a source added later, or switched on for the first time, uses it. Set with `Install-AuditSearch.ps1 -FirstLoadDays`, or in Admin > Sources > First load (logged in the access log). `Invoke-AuditSearchLoad.ps1 -Status` shows it, and the first load's log line names it.
### Fixed

- **`Install-AuditSearch.ps1 -RetentionDays` was ignored.** The installer looked for it in its inner function's parameters, which never hold it, so a value given on the command line was never stored: a new install kept 180 days, and a rerun kept what was there. It is now stored when given, and kept when not (as the docs said). Retention set in Admin > Sources was not affected.
- **Tests:** three load-range tests (30 days back, a setting past the retention boundary, a source already loaded) and a page test for the new field and how the setting is read.

### Known limits

- **It does not reach back later.** Days before the first load's start are never loaded: setting `FirstLoadDays` back to 0 does not fetch them, since each source carries on from where its data ends. To get them, empty the store and load again (Purview keeps 180 days).
- **The 1.1.2 known limits still stand.**

## 1.1.2 - 2026-12-17

Bigger CSV exports, and the fixes from an adversarial review of the whole code: the site, the SQL, the load engine and the installers, each read end to end by a separate reviewer.

**Install over 1.1.1:** run `Install-AuditSearch.ps1` again (it widens the access log's Detail column and updates the search procedure), then build the site and run `web/Install-AuditSearchSite.ps1` again in an elevated Windows PowerShell 5.1. To allow exports past 50,000 rows, add `"MaxExportRows": 1000000` (or less) to the site's `appsettings.Production.json` and recycle the app pool.

### Changed

- **A CSV export can hold up to 1,000,000 rows.** `MaxExportRows` (default 50,000) can now be raised to 1,000,000; it was held at 50,000. The rows are read from SQL Server as they come and written to a temporary file, then the export is logged and the file sent and deleted, so a large export uses disk in the app pool's temp folder, not memory. An export with raw JSON stays at 10,000 rows. An export may run five times `SearchTimeoutSeconds`.

### Fixed

- **An export cut at its limit now says so.** The note "Stopped at N rows: more records match" never appeared: the count behind it stopped at 10,000, so it could never exceed the 50,000-row limit. The export now counts to one past its own limit.
- **The access log keeps every search whole.** Its Detail column was 4,000 characters: a hand-made link with many made-up activities pushed the real refine rows, and what the search found, past the cut, so a searcher could keep their targeting out of the log. The column is now `NVARCHAR(MAX)` and the site keeps up to 64,000 characters, well above the longest search it accepts.
- **Another site can no longer run searches in a reviewer's name.** Windows sign-in is sent with any request, so another page's `<img src=".../?handler=Export...">` made the reviewer's browser run an export, logged as theirs. Requests the browser marks as coming from another site are refused (403) and logged as Denied, except a person following a link to a search or record; any export from another site is refused.
- **"Last hour" and the other quick ranges are right in the hour the clocks go back.** They were worked out in local time and turned back into UTC, which picks the first of the two repeated hours, so "Last hour" searched the hour before. They are now worked out in UTC, and "Last 24 hours" is always 24 real hours.
- **A crafted address no longer crashes the search page.** A date in year 1 or 9999 gave a 500; dates outside 2000-2100 are now refused with a reason. Activities with a comma, or more than 4,000 characters of them, are refused instead of being split or silently cut by SQL Server. A saved search with a line break or other unprintable character is refused instead of saved and then failing with a 500. A 1,000-character place prefix no longer overflows the search procedure's escaped value.
- **The load stops when Graph keeps rejecting its token.** Each new copy of the same rejected token restarted the 15-minute wait, so a revoked sign-in retried forever, holding the run lock. The wait now counts from the first 401 with nothing accepted since.
- **The access token only goes to Graph's own host.** A next-page link naming another host stops the load instead of being followed with the token.
- **The job server installer checks the certificate before saving anything.** A thumbprint pasted from the certificate dialog carries an invisible mark; it was saved over the working one before the lookup failed, and the next load failed. It is now cleaned like the site installer's, and checked first.
- **Site installer:**
  - an ordinary account given as `-AppPoolIdentity` without `-AppPoolCredential` is refused; it left the pool with an empty password and a 503;
  - a rerun or a certificate renewal no longer fails half way on a binding that has a certificate already;
  - a new host name or port for an HTTPS site, without its certificate, no longer adds an HTTP binding beside it; an HTTP binding left next to HTTPS is warned about;
  - Kerberos with the pool's account (`useAppPoolCredentials`) is only turned on with a host name, whose SPN belongs to that account; without one, domain users got 401s.
- **Tests:** 80 page tests (13 new) cover a full export, the stop note, the temporary file deleted, the million-row ceiling, cross-site requests, and the crafted addresses. The SQL integration test pages a million-row export and an overflowing page number.

### Known limits

- **The review's other findings are not fixed in this release:**
  - **Searches wait while a load merges.** The merge inserts and shreds in one transaction, so searches and record pages wait for it, and a record page can time out during a large merge. Turning on read-committed snapshot fixes this: `ALTER DATABASE PurviewAuditSearch SET READ_COMMITTED_SNAPSHOT ON WITH ROLLBACK IMMEDIATE` (it briefly disconnects other sessions).
  - **The site's database role can change pipeline settings and role grants** directly, as the admin pages do: the database does not tell a Searcher from an Admin; the site does.
  - **Raw record reads are logged by the site, not by the database.**
  - **Load engine:** a search Microsoft marks failed is loaded with the records it returned, and the note saying so does not outlive the merge; a load already running is not stopped by `MaxRunHours`; a window that always fails is retried and split up to the daily search budget; a resumed run counts each unfinished window's searches once; one failed beta status call turns off the over-limit check for the rest of the run; a submission retried after a timeout may have been created already.
  - **Installers:** the job server installer's scheduled task is registered again on every run and drops a password set on it by hand (use a gMSA); its 20-hour task limit can stop `-MaxRunHours 0`; a key in a provider other than the two usual folders gets no read right and no warning; `Set-AuditSearchSource.ps1 -Services` keeps the old `RequiredService`; the site installer's connection probe reports only certificate errors; `Install-AuditSearch.ps1` checks `-ReportingTimeZone` after running the SQL scripts.
  - **Saved searches with custom dates** keep wall-clock times, so they move when the reporting time zone changes; records in the stage table of a refused merge outlive retention until the next good load.
- **A million-row export was not run here.** The streaming was tested with the 300 sample records and on this computer's 18,785 records; a million rows needs a few hundred MB free in the app pool's temp folder and may need a longer `SearchTimeoutSeconds`.
- **The cross-site refusal relies on the browser's `Sec-Fetch-Site` header** (Edge, Chrome, Firefox and Safari send it). A browser that sends none is let through as before.
- 1.1.1's limits still apply: one machine, Entra-only computers need `sa` as owner, Windows 11 needs `-SkipFeatureInstall`.

## 1.1.1 - 2026-12-17

The first tagged release: 1.1.0 and one fix to the access log, found by running the site against a real tenant. It ships with a source bundle: every file needed to build and install it, in one text file that `Split-ChangeBundle.ps1` writes back into its folders.

**Install over 1.1.0:** the database does not change; the installer can be run again but has nothing to do. Build the site and run the site installer again (`web/Install-AuditSearchSite.ps1`, in an elevated Windows PowerShell 5.1). A new install follows [docs/DEPLOYMENT.md](docs/DEPLOYMENT.md), or the build guide attached to the release.

### Fixed

- **The access log says how many a search found, and which page was shown.** A search's row held the rows on the page shown, at most 50, in a column named "Records": a search that found 8,052 records read as 50, and each further page read as the same search again. Each search's detail now ends with "Found 8,052 records · Page 2" ("more than 10,000 records" past the count cap), and the column is "Records shown": the rows on the page, the rows exported, or the one record opened. Rows logged before this change have no Found or Page. A page test opens page 2 of a search and reads its row in Admin > Log.
- **The site has a version.** `AuditSearch.dll` carries 1.1.1 as its product version, so a build can be checked before it is installed.

### Known limits

- **Run once against a live tenant, on one machine.** 1.1.0 was installed on a Windows 11 computer with SQL Server 2025 and IIS on it, loading a small tenant with delegated sign-in (no app registration, no scheduled task). The first load, the search page, record pages, exports and all six admin pages worked there; the access log fault above was found there. Still untried: an app registration with a certificate, the scheduled task, a domain account or gMSA, Kerberos, a remote SQL Server, and volume.
- **On a computer joined to Entra ID only** (no on-premises domain), SQL Server cannot look up the Entra account that created the database, and every search fails with error 0x54b ("Could not obtain information about Windows NT group/user"): the search procedures run as the database owner. Make `sa` the owner once after the first install: `ALTER AUTHORIZATION ON DATABASE::PurviewAuditSearch TO sa`. `tests/Test-SqlIntegration.ps1` fails on such a computer for the same reason.
- **On Windows 11 rather than Windows Server**, the site installer's IIS role step uses `Install-WindowsFeature`, which only Windows Server has: turn on IIS and its Windows Authentication feature in Windows Features (or `dism.exe /online /enable-feature /featurename:IIS-WindowsAuthentication /all`) and run the installer with `-SkipFeatureInstall`.
- `tests/Test-SiteSmoke.ps1 -BaseUrl` against a site holding real records fails two checks by design: it expects records from the last 7 days and the CI sample user `drew@contoso.com`.

## 1.1.0 - 2026-12-17

The site now runs on a developer's computer with sample data, and CI renders its pages on every push. Before this, no page had been opened in a browser: every check stopped at the database and the C# helpers. Opening it found four defects, fixed here.

- **A submitted search now runs.** The form sends `run=1`; the page read it as a true/false value, and "1" does not bind to one, so every search, including all ten common questions, showed the empty form again. The page now reads the value as text. A page test runs each common question.
- **The form folds away once a search runs.** The results started a full screen below the top. They now follow the summary sentence and the chips, and "Change this search" opens the form again. The form stays open when there is an error to read.
- **Sentences keep a person's address as written.** "Drew@contoso.com shared…" is now "drew@contoso.com shared…". A sentence still starts with a capital when it starts with a word.
- **Places read as names.** A SharePoint site appears as "finance", not its full address, in sentences and in "Narrow to". The full address is on the link's tooltip and on the record page.
- Smaller wording: two activities both named "Approved an access request" are now told apart; account type 0 reads "Regular user"; error messages say "service" and "activity" like the rest of the page; empty rows are left off the record page; the admin activity editor shows whole names and sentences.
- **The admin pages read like the search page.** Admin > Fields shows each value's plain label ("IP address", "Connectors used") beside Purview's path, with the column name under the path only when it differs. The access log shows each search as labelled values ("Service SharePoint · Place finance · Activities FileDownloaded") instead of its JSON; the JSON is on the cell's tooltip and unchanged in the table.
- **The summary and chips name a place as people do:** "in finance", and "finance and below" for a value ending in `*`.
- **"Searched" says what was searched for:** "frankie@contoso.com searched finance for salaries".
- **Preview host** (`web/AuditSearch.Preview`): the real site with 300 sample records and the shipped catalog, signed in as a sample Admin. Run `dotnet run --project web/AuditSearch.Preview` and open http://localhost:5199/. Its README says what it does not show.
- **The real site against a real database, signed in by Windows.** `tests/Test-SiteSmoke.ps1` runs in CI after the database test, against the records that test loaded into SQL Server Express. It starts the site on Kestrel, signs in by Windows (Negotiate) as the runner's account, and checks 15 things: a request with no sign-in gets 401; the search page, a 7-day search (it finds the 3 records held), a refine row on a shredded column, a record, the CSV export and all six admin pages open; and the access log holds each search, record and export against the account's SID.
- **The site on IIS, installed by its installer.** CI now installs IIS and the ASP.NET Core 10 Hosting Bundle, runs `Install-AuditSearchSite.ps1` in Windows PowerShell 5.1, runs `Install-AuditSearch.ps1` again on the loaded database to add the app pool's account to the web role, and repeats the 15 site checks through IIS under the app pool's own identity. That run found two installer defects, fixed here:
  - **The site installer stops at once under PowerShell 7.** There the IIS module loads in a hidden Windows PowerShell session, its `IIS:` drive is not visible, and the install stopped after copying the files, with the site half-made. The installer now refuses PowerShell 7 before changing anything, as the source application's installer did, and the deployment guide and README say to use `powershell.exe`.
  - CI then runs the site installer a second time with only a certificate and a port. It keeps the database settings it is not given, adds the HTTPS binding, and the 15 checks pass again over HTTPS.
  - **A successful install exits 0.** Robocopy's code 1 ("files copied") was left as the script's exit code, so a pipeline or a calling script read every install as failed.
- **Page tests:** 7 tests render the search page, every common question, a refine row on a paired value, a place filter, an error, a record and all six admin pages. 66 tests in all.

### Known limits

- In CI the site runs on IIS and on Kestrel against a real SQL Server database with Windows sign-in, but with a handful of test records rather than real Purview records, as a local account rather than a domain account, with a self-signed certificate rather than your own, and with SQL Server on the same machine. Kerberos, a gMSA app-pool identity, a domain account and a remote SQL Server are first tried at the first install.
- The preview's search repeats the procedure's rules in C#. A difference between the two shows only in `tests/Test-SqlIntegration.ps1`, not in the preview.

## 1.0.0 - 2026-12-16

The first version. It has not been installed anywhere: read "Known limits" before the first install.

### What it does

- **Loads Purview audit records for SharePoint and Power Platform.** Five sources, each one audit-search filter
  and one row of `audit.Source`: SharePoint, Power BI, Power Platform (Power Apps, Power Automate, Power Pages,
  administration), Dataverse and Copilot Studio. Each can be turned off in Admin > Sources.
- **Leaves OneDrive out.** The SharePoint source searches for the service `SharePoint` and the merge keeps only
  records whose service is exactly `SharePoint`. What is left out is counted by reason and shown in Admin > Health.
- **Leaves SharePoint's system accounts out.** Two exclusion rules, `app@sharepoint` and `SHAREPOINT\system`, are
  created once and are yours to edit from then on. A re-install does not bring back a rule you removed.
- **Stores the raw record.** Each record's JSON is kept whole, compressed, and shown on the record page and in
  the export.
- **Shreds every value into a column, at any depth, and adds columns and tables by themselves.** Each source
  has a table in the schema `shred` with one row a record. Objects are followed down: each plain value inside
  is a column named by its path (`AppAccessContext.Client.Name` → `AppAccessContext_Client_Name`). Each list is
  a table of its own, one row per item keyed by record and position (`shred.SharePoint__ExtendedProperties`);
  a list in a list is a table again. Before a load is merged its records are walked level by level; a path the
  source has not carried before is listed in `audit.ShredField` or `audit.ShredTable` and its column or table
  added. The record and all its shredded rows are stored in one transaction. Names that would collide get
  `_2`. A table stops at 400 columns and a source at 50 tables; what is past that, deeper than 16 levels, or
  named so a JSON path cannot hold it, is listed in Admin > Fields with the reason and stays in the raw record.
  The purge deletes shredded rows with their records. `audit.usp_RebuildShred` shreds again from the raw
  records.
- **Search in plain words, by what people did.** The search page asks When (last hour to last 180 days, or two
  dates), What happened (a service, then a kind of activity such as "Sharing and access", then the activities of
  that kind to tick), Who and where (person, item, site, IP address), and up to 10 refine rows over anything in the
  record. Results read as sentences ("ann@contoso.com shared Budget.xlsx with ben@contoso.com"), each tagged with
  its activity's name. Purview's own terms stay one click away: on hover, under "By Purview's own terms", and in
  the record's raw JSON.
- **A catalog of 229 activities in 19 kinds.** `app.Interaction` names each operation of each source, puts it in a
  kind, and gives it a sentence with placeholders: `{User} shared {Item} with {field:TargetUserOrGroupName}`. An
  operation it does not name reads as its own term split into words ("File accessed") under "Anything not named
  here". Built from Microsoft's operation lists; the operations Microsoft documents only by friendly name (Power
  Apps, Power Automate) and all of Copilot Studio's are marked "to check".
- **Refine rows per kind.** Each kind offers its most useful values first under plain labels ("File type", "Shared
  with", "Workspace"), 107 in all (`app.InteractionFilter`), then every other value the source's records hold,
  each named in words: from `app.FieldLabel` (91 labels) or from its path (`AppAccessContext.ClientAppName` reads
  "App access context › Client app name"). Ten operators: is, is not, starts with, contains, has any value, is
  empty, and more or less than, as a number or a date. A value in a list matches when any item has it. A value in
  a list of name and value pairs is reached by its name (`PropertyCollection[Name=…display_name].Value`, read
  "Power app display name"), matched in the same item.
- **Ten common questions to start from.** Files shared with guests, "anyone" links created, files downloaded or
  synced, files deleted for good, site admins and permissions changed, sensitivity labels removed, malware
  found, Power BI data exported, Power BI reports made public, and DLP matches. Each opens as an ordinary search,
  filled in, to change as needed. A test checks each against the shipped catalog.
- **The search said back in one sentence**, above the results: "“Shared a file, folder or site” in SharePoint,
  last 7 days, where Shared with (guest, member or group) is “Guest from outside”." Each filter in force is a chip
  that removes it in one click.
- **Counts beside the results.** The latest 20,000 matches are counted by kind, activity, person and place; each
  count is a link that narrows the search to it.
- **Coded values in words.** `UserType` 2 reads "Admin", `ItemType` Web reads "Subsite", `TargetUserOrGroupType`
  Guest reads "Guest from outside" (`app.ValueLabel`).
- **Saved searches.** Each person saves searches under a name and finds them on the search page. A quick range
  is kept as a range: "Last 7 days" moves with today. Only that person sees them.
- **Admin > Activities and labels.** Rename an activity, move it to another kind, change its sentence; name an
  operation held but not named; offer or stop offering a refine row; label a value or a coded value. Every change
  is logged and kept when the installer runs again. Filters show "not in any record yet" until a load has
  carried their value.
- **The record page in words.** What happened as a sentence, then every value of the record under its label
  (point at a label for Purview's path), then the raw JSON.
- **CSV export says what happened.** Two columns lead each row: the activity's name and the sentence; the
  operation and the other fields follow as before.
- **A command to add or change a source.** `tools/Set-AuditSearchSource.ps1` lists what is retrieved, adds a
  workload, and changes a source's filter, keeping what it is not given and refusing a source the load could not
  search. `docs/SOURCES.md` lists the interactions each source holds.
- **Stores no record twice.** The merge skips a record id already stored, and a unique index refuses a duplicate
  whatever writes it. Each run re-reads the last 24 hours, so most of what it downloads is already there; Admin >
  Health shows how many were added and how many were already loaded.
- **Keeps 180 days.** Six months, which is as long as Purview keeps these records. `RetentionDays` (1 to 180) is read by one function that the merge, the purge and the search
  all call. A record past the boundary is not loaded, is not returned by a search, and is deleted by the next run.
  The purge runs even when the load failed.
- **Loads six months without one unbounded load.** A source far behind, as every source is on the first run, is
  brought up oldest first in loads of about 5 million records (`-TargetRecordsPerLoad`), each merged and
  searchable as it finishes. The size of each load, and of its first audit search, comes from what the source's
  last load held: a busy source gets loads of a day or two, a quiet one crosses 180 days in nine. Sources take
  turns, so Power BI does not wait days behind SharePoint. Oldest first means records about to pass Purview's
  own 180 days are taken before they go.
- **Re-reads only what could have been missed.** The 24-hour lookback is for records Purview delivers late. Old
  data loaded today missed nothing and is not read again; data loaded as it happened is re-read in full.
- **A scheduled run ends in time for the next.** It starts no new load after `MaxRunHours` (5), so the purge
  runs every time, even during a first load that takes days.
- **Resumes.** Every search window is a row in SQL. A stop, a crash or a reboot loses only what was in flight;
  the same command run again carries on. One run at a time is enforced by an application lock.
- **Shares the tenant's audit-search allowance.** The load counts its own searches across all five sources and
  stays under 100 in any 24 hours, leaving the rest of Microsoft's 200 for other tools.
- **Search site.** ASP.NET Core Razor Pages on IIS with Windows sign-in, with no script in any page: every
  control works by submitting the form.
- **Two roles.** Searcher and Admin, granted to accounts or AD groups and matched on the SID. Grants are read on
  every request. The first administrators are named in the site's configuration file.
- **Every search is logged.** Search, record opened, export and refusal are written to `app.AccessLog` before the
  result is served. When the log cannot be written the site answers 503.
- **The site cannot read the records table.** Its account can only run the search procedures, so every read goes
  through the retention rule.

### Taken from copilot-audit-backfill 3.9.16

The engine (`AuditSearchEngine.cs`), the run lock, the test doubles and the mock audit API are copies, changed
where the search differs: the engine takes a list of services, sends service searches to v1.0 and record-type
searches to beta, and counts searches earlier loads submitted. The mock still holds the Copilot app's directory
and license endpoints, which nothing here calls.

### Checked

On macOS (PowerShell 7.6.5, .NET 10 SDK) and in CI on Windows Server with SQL Server Express:

| Check | Result |
|---|---|
| `tests/Test-Engine.ps1`: the engine against a mock audit API. 36,000 records by service filter and by record type, none missing or duplicated; a run stopped part-way and resumed; raw JSON round-trips through the compression; earlier searches counted against the allowance; the load's range and filter rules; a 180-day, 540-million-record first load walked as the loader cuts it, every hour covered with no gap in 109 loads (the arithmetic only, with no records) | 59 checks passed |
| `web/AuditSearch.Tests`: 54 tests of the access rules, the CSV formula guard, the reporting time zone, the search criteria, the plain-language names, labels and sentences, paired paths, what an activity's sentence may name, and the common questions against the catalog | Passed |
| `tests/Test-SiteInstaller.ps1`: 19 checks that a re-run of the site installer keeps what it is not given | Passed |
| `tests/Test-SourceTool.ps1`: 11 checks of the source tool's rules | Passed |
| `tests/Test-SqlSyntax.ps1`: the six SQL scripts parse with Microsoft's T-SQL parser (SQL Server 2022 grammar); the installer runs every script in `sql\` | Passed |
| `tests/Test-SqlIntegration.ps1`, in CI on SQL Server Express: the database installer creates and upgrades a real database; two small loads merged; no record stored twice; OneDrive and `app@sharepoint` left out and counted; every element a column; a new element in the second load added as a column; an object kept as JSON; a name differing only by case given its own column; search by item and by shredded field; the purge of records and their shredded rows; the source tool; the installer and the merge run again. About ten records in all | 42 checks passed |
| The site builds with warnings as errors | 0 warnings |
| PSScriptAnalyzer over every script, with the repository's settings | 0 findings |

### Known limits

**The database has run, on ten records.** The integration test proves the SQL is correct on SQL Server Express
with its default collation. It says nothing about speed, or about a case-sensitive or non-Latin collation: run
`tests/Test-SqlIntegration.ps1` against your own server before the first install.

**Not run at all.** None of these has executed once. Expect to fix things at the first install.

- The loader's own path from download to merge (`Invoke-AuditSearchLoad.ps1` beyond its pure functions), and
  `Invoke-AuditSearchPipeline.ps1`: the engine is tested against a mock and the merge against a real database,
  but the two have not run joined together.
- The job-server and site installers. They are Windows-only and were only parsed and linted. The database
  installer has run, in CI.
- The site in a browser, on IIS, with Windows sign-in. It compiles; no page has been opened.
- Anything against a live tenant.

**Assumed about Microsoft's data.** Listed in `docs/DECISIONS.md` under "Hypotheses", with the checks to make
after the first load in `docs/DEPLOYMENT.md`: that OneDrive records carry the service `OneDrive`; the
record-type names for Power Platform; which endpoint takes which filter; the list of Copilot Studio operations;
and the JSON field names behind the Item and Location columns.

**Volume has not been measured.** The design is for hundreds of millions of records; the largest set actually
loaded is 36,000 test records into an in-memory double. The sizing table in `docs/DEPLOYMENT.md` is arithmetic:
about 1 KB a record, 600,000 records an audit search. Download speed from Microsoft Graph, merge time for a
5-million-record load into a table of hundreds of millions, and purge time for 3 million records a day are all
unknown. Measure the first days before trusting the dates.

**The first load takes days, and Microsoft's allowance sets how many.** One audit search returns at most about
1,000,000 records and the tenant may submit about 200 in any 24 hours, shared with every other tool. At the
default 100 a day, 500 million records take about 9 days. The newest days arrive last. A tenant
producing more than about 60 million records a day outruns the default allowance in normal running too.

**Admin > Health counts every record.** Its records-held column reads a whole index: seconds at 10 million
records, possibly a minute or more at 500 million. It is the one page not designed for that size.

**The purge deletes in batches.** There is no partitioning. At 3 million records a day that is about 150 batches
each run for the records, and as many again for the shredded rows.

**Shredding costs time and space that have not been measured.** Each load's JSON is read at the merge once for
the fixed columns, once level by level to list its paths (in tempdb, a window at a time), and once for each
shredded table. The shredded tables roughly double the database, more where records carry long lists. No shredded column is indexed, so a search by field reads every record the other filters leave.

**The catalog is a starting point.** Every activity name, kind, sentence and refine row came from Microsoft's
documentation, not from a tenant's records. 37 operation names are marked "to check": Power Apps and
Power Automate (Microsoft lists their events only by friendly name), Copilot Studio (its operation list could not
be read), and a few SharePoint names that differ between Microsoft's pages. Admin > Activities and labels lists
what is held but not named, and filters whose value no record has carried. Review both after the first load.

**Refine rows read every record the other filters leave.** No shredded column is indexed. Pair a refine row with
an activity, a person, an item or a short time range. "Contains" cannot use an index anywhere.

**The counts beside the results are of the latest 20,000 matches**, not all, and say so when that is fewer than
match. Their cost on a table of hundreds of millions of rows is not measured.

**Ticked activities match by operation across services.** `SiteDeleted` is both a SharePoint and a Power Pages
operation; ticking it with no service chosen finds both. Choosing the service or kind first avoids it.

**Power Apps and admin records name their app and environment inside `PropertyCollection`.** The Item and
Location columns now read them there too, for records loaded from now on. Records already stored keep what
they had.

**A value listed as over the limit or skipped stays so** until its row in `audit.ShredField` is deleted and
`audit.usp_RebuildShred` is run. Its run time at volume is not measured.

**A path first seen as too deep to follow and later as a plain value stays skipped.**

**While a load waits on its allowance, the purge waits behind it.** Records past retention are hidden from search
at once but can stay in the database until the run reaches its purge step: up to 20 hours, when the scheduled
task is stopped and the next run begins.

**Search speed.** "Text in the object" reads every record in the time range, which at this size means a day or two at
most before the 60-second limit; the other filters match a whole value,
or its start when it ends in `*`, and use an index where there is one. A search stops at 60 seconds. Nothing has
been timed on real row counts.

**Export size.** An export is built in memory: 50,000 rows, or 10,000 with the raw JSON.

**Exclusion rules apply at load.** A rule added today does not remove records already stored; they age out. There
is no command to delete records by rule.

**Bootstrap administrators are accounts, not groups.** They are matched on the sign-in name, `DOMAIN\name`.

**One tenant.** Records from a second tenant would load into the same tables with nothing to tell them apart.
