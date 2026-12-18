# Changelog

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
