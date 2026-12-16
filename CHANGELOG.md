# Changelog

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
- **Shreds every element into a column, and adds columns by themselves.** Each source has a table in the schema
  `shred` with one row a record and one column for every top-level element of the JSON. Before a load is merged,
  every element name in it is read; one the source has not carried before is added to `audit.ShredField` and its
  column to the table. The record and its shredded row are stored in one transaction. An object or list is kept
  as JSON text in its column. Names that would collide (`Workload` and `workload`) get `_2`. A source stops at
  400 columns; what is past that, or has a name that cannot be used, is listed in Admin > Fields and stays in
  the raw record. The purge deletes shredded rows with their records.
- **Search by any element.** The search form takes a field name and a value, for one source at a time. Admin >
  Fields lists every element, its column and when it was first seen.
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
- **Search site.** ASP.NET Core Razor Pages on IIS with Windows sign-in. Search by time, source, operation, user,
  item, location, client IP, record id or text in the object; open a record; export to CSV.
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
| `web/AuditSearch.Tests`: 29 tests of the access rules, the CSV formula guard, the reporting time zone and the search criteria | Passed |
| `tests/Test-SiteInstaller.ps1`: 19 checks that a re-run of the site installer keeps what it is not given | Passed |
| `tests/Test-SourceTool.ps1`: 11 checks of the source tool's rules | Passed |
| `tests/Test-SqlSyntax.ps1`: the five SQL scripts parse with Microsoft's T-SQL parser (SQL Server 2022 grammar); the installer runs every script in `sql\` | Passed |
| `tests/Test-SqlIntegration.ps1`, in CI on SQL Server Express: the database installer creates and upgrades a real database; two small loads merged; no record stored twice; OneDrive and `app@sharepoint` left out and counted; every element a column; a new element in the second load added as a column; an object kept as JSON; a name differing only by case given its own column; search by item and by shredded field; the purge of records and their shredded rows; the source tool; the installer and the merge run again. About ten records in all | 40 checks passed |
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

**Shredding costs time and space that have not been measured.** Each load's JSON is read three times at the merge:
once for the fixed columns, once to list its element names, once to shred it. The shredded tables roughly double
the database. No shredded column is indexed, so a search by field reads every record the other filters leave.

**Shredding goes one level deep.** An object or list inside a record is one column of JSON text.

**Records loaded before an element was listed as over the limit or skipped are not re-shredded** if the limit is
raised later, and there is no command to rebuild the shredded tables from the raw records.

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
