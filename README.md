# Purview Audit Search

Loads Microsoft Purview audit records for **SharePoint** (OneDrive left out) and **Power Platform** (Power BI,
Power Apps, Power Automate, Power Pages, Copilot Studio, Dataverse and Power Platform administration) into SQL
Server, keeps them for **30 days** unless you ask for more (up to 180, as long as Purview itself keeps them), and
gives named people a web page to search them. OneDrive, Teams, Exchange and Entra ID are built in too, switched off.

- **The raw record is kept.** Every record's full JSON is stored as Purview returned it, compressed, beside the
  columns the search uses.
- **Every value is a column, at any depth.** Each source has a shredded table (`shred.SharePoint`, `shred.PowerBI`
  ...) with one row per record. A value inside an object is a column named by its path
  (`AppAccessContext.ClientAppName` → `AppAccessContext_ClientAppName`). A list is a table of its own, one row
  per item (`shred.SharePoint__ExtendedProperties`). When a load brings a value or list not seen before, its
  column or table is added before that load is merged. Any value can be searched by its path.
- **Nothing is stored twice.** One row per Purview record id, enforced by the merge and by a unique index.
- **30 days, then gone.** One setting (`RetentionDays`: 30 in a new database, 180 at most) decides what the load
  accepts, what the purge deletes and what a search can return. A source can be kept for fewer days than that.
  Retention is counted from the time of the event, in UTC.
- **Searches are logged.** Every search, record opened and export is written to an access log before the result
  is shown. When the log cannot be written, the page is not served.

It is built on the framework of copilot-audit-backfill
3.9.16: the same engine, window state in SQL, run lock, installers and site conventions.

## What is in it

| Part | What it does |
|---|---|
| `Install-AuditSearch.ps1`, `sql/` | Creates or upgrades the database |
| `Invoke-AuditSearchLoad.ps1`, `AuditSearchEngine.cs` | Loads each source through the Microsoft Graph audit log query API |
| `Invoke-AuditSearchPipeline.ps1` | The scheduled run: load, then purge |
| `Start-AuditSearch.ps1` | Starts the pipeline by hand from `production.settings.psd1` (written on its first run); `-Stop` stops a running load safely, `-Status` shows where each source stands |
| `tools/Install-AuditSearchJobServer.ps1` | Stores the sign-in settings and registers the scheduled task |
| `web/AuditSearch/` | The search site: ASP.NET Core Razor Pages (`.cshtml`) on IIS, Windows sign-in. Search by what people did, in plain words |
| `sql/Create-AuditSearchCatalog.sql` | The activities, their kinds and sentences, the refine rows each kind offers, and the labels for values |
| `web/Install-AuditSearchSite.ps1` | Installs or updates the site on IIS |
| `tools/Set-AuditSearchSource.ps1` | Lists the sources; adds or changes one |
| `tools/Update-AuditSearchJobServer.ps1`, `tools/Test-AuditSearchSignIn.ps1` | Upgrades the job server's scripts; checks the load's sign-in |
| `tools/Stop-AuditSearchPurge.ps1` | Asks a running purge to stop after the batch in hand |
| `tools/Convert-AuditSearchToDaily.ps1`, `tools/Set-AuditSearchIndexes.ps1`, `tools/Convert-AuditSearchFieldTable.ps1` | Storage of a large database: split it by day, drop indexes nobody uses, keep a field table as a columnstore. Each reports first and changes nothing until told to |
| `tools/measure/` | Scripts that measure loads, storage and use ([operations](docs/OPERATIONS.md), "Measuring") |
| `tests/`, `web/AuditSearch.Tests/` | Tests |
| `docs/` | [Deployment](docs/DEPLOYMENT.md), [what is retrieved and how to add to it](docs/SOURCES.md), [operations](docs/OPERATIONS.md), [decisions](docs/DECISIONS.md) |

## The sources

Each source is one row of `audit.Source` and one audit-search filter. Turn one on or off in **Admin > Sources**,
where each can also be kept for fewer days than the rest. Load and alert settings are in **Admin > Load settings**.
[docs/SOURCES.md](docs/SOURCES.md) lists the interactions each one holds and how to add a workload.

| Source | Search filter | Kept |
|---|---|---|
| SharePoint | service `SharePoint` | Records whose service is exactly `SharePoint` and whose site is not a personal (OneDrive) site. OneDrive records are dropped and counted. Records by `app@sharepoint` and `SHAREPOINT\system` are dropped by two exclusion rules you can edit. |
| Power BI | record types `PowerBIAudit`, `PowerBIDlp` | All |
| Power Platform | record types for Power Apps, Power Automate, Power Pages and Power Platform administration | All |
| Dataverse | record type `CRM` | All |
| Copilot Studio | 14 named operations (`BotCreate`, `BotDelete`, `BotUpdateOperation-BotPublish` …) | All |
| OneDrive, Teams, Exchange, Entra ID (**switched off**) | service `OneDrive`, `MicrosoftTeams`, `Exchange`, `AzureActiveDirectory`, one source each | Records of exactly that service. Read [docs/SOURCES.md](docs/SOURCES.md) before switching on Exchange or Entra ID: both are large in most tenants. |

## Install, in short

```powershell
# 1. The database (any machine with PowerShell 7 that reaches SQL Server)
./Install-AuditSearch.ps1 -SqlServer sql01 -ServiceAccount 'CONTOSO\svc-auditsearch$' -WebAppAccount 'CONTOSO\svc-auditweb$'

# 2. The scheduled load (on the job server, elevated)
./tools/Install-AuditSearchJobServer.ps1 -SqlServer sql01 -TenantId contoso.onmicrosoft.com -ClientId <app id> `
    -CertificateThumbprint <thumbprint> -ServiceAccount 'CONTOSO\svc-auditsearch$'

# 3. The site (on the web server, elevated Windows PowerShell 5.1: powershell.exe)
./web/Install-AuditSearchSite.ps1 -SqlServer sql01 -BootstrapAdmins 'CONTOSO\avery.admin' `
    -AppPoolIdentity 'CONTOSO\svc-auditweb$' -HostName auditsearch.contoso.com -CertificateThumbprint <thumbprint>
```

Every command is safe to run again, and keeps each setting it is not given. [docs/DEPLOYMENT.md](docs/DEPLOYMENT.md)
has the prerequisites and each step.

## Requirements

- SQL Server 2017 or later.
- PowerShell 7.2 or later on the job server, with the `Microsoft.Graph.Authentication` module.
- Windows Server 2019 or later with IIS and the ASP.NET Core 10 Hosting Bundle on the web server.
- An Entra app registration with the Microsoft Graph application permission `AuditLogsQuery.Read.All`, admin
  consent, and a certificate.
- Audit logging turned on in Microsoft Purview.

## Status

Built for volume: a first load, 7 days or six months, comes in oldest first, in loads of about 5 million records, so
a tenant with hundreds of millions of records is loaded over days without one unbounded transaction.
[docs/DEPLOYMENT.md](docs/DEPLOYMENT.md) has the sizing and how long the first load takes.

Version 1.1.1 has been installed on one computer, loading a small tenant with delegated sign-in, with the site on
IIS. The engine, the site's rules and the installers' decisions are tested, and CI installs the database on SQL
Server Express and the site on IIS on every push. One installation's first load, 237 million records held, was
measured for 1.1.17. What 1.2.0 added had not run against a live tenant or at that size when it was
released, and 1.2.1 was tried on made-up records only. [CHANGELOG.md](CHANGELOG.md)
lists what was checked and what was not, under "Known limits".
Read it before the first install.
