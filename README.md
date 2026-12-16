# Purview Audit Search

Loads Microsoft Purview audit records for **SharePoint** (OneDrive left out) and **Power Platform** (Power BI,
Power Apps, Power Automate, Power Pages, Copilot Studio, Dataverse and Power Platform administration) into SQL
Server, keeps them for **180 days** (six months, as long as Purview itself keeps them), and gives named people a web page to search them.

- **The raw record is kept.** Every record's full JSON is stored as Purview returned it, compressed, beside the
  columns the search uses.
- **Nothing is stored twice.** One row per Purview record id, enforced by the merge and by a unique index.
- **180 days, then gone.** One setting (`RetentionDays`) decides what the load accepts, what the purge deletes and
  what a search can return. Retention is counted from the time of the event, in UTC.
- **Searches are logged.** Every search, record opened and export is written to an access log before the result
  is shown. When the log cannot be written, the page is not served.

It is built on the framework of [copilot-audit-backfill](https://github.com/JosephSaad/copilot-audit-backfill)
3.9.16: the same engine, window state in SQL, run lock, installers and site conventions.

## What is in it

| Part | What it does |
|---|---|
| `Install-AuditSearch.ps1`, `sql/` | Creates or upgrades the database |
| `Invoke-AuditSearchLoad.ps1`, `AuditSearchEngine.cs` | Loads each source through the Microsoft Graph audit log query API |
| `Invoke-AuditSearchPipeline.ps1` | The scheduled run: load, then purge |
| `tools/Install-AuditSearchJobServer.ps1` | Stores the sign-in settings and registers the scheduled task |
| `web/AuditSearch/` | The search site: ASP.NET Core Razor Pages (`.cshtml`) on IIS, Windows sign-in |
| `web/Install-AuditSearchSite.ps1` | Installs or updates the site on IIS |
| `tests/`, `web/AuditSearch.Tests/` | Tests |
| `docs/` | [Deployment](docs/DEPLOYMENT.md), [operations](docs/OPERATIONS.md), [decisions](docs/DECISIONS.md) |

## The sources

Each source is one row of `audit.Source` and one audit-search filter. Turn one off in **Admin > Sources**.

| Source | Search filter | Kept |
|---|---|---|
| SharePoint | service `SharePoint` | Records whose service is exactly `SharePoint`. OneDrive records are dropped and counted. Records by `app@sharepoint` and `SHAREPOINT\system` are dropped by two exclusion rules you can edit. |
| Power BI | record types `PowerBIAudit`, `PowerBIDlp` | All |
| Power Platform | record types for Power Apps, Power Automate, Power Pages and Power Platform administration | All |
| Dataverse | record type `CRM` | All |
| Copilot Studio | 14 named operations (`BotCreate`, `BotDelete`, `BotUpdateOperation-BotPublish` …) | All |

## Install, in short

```powershell
# 1. The database (any machine with PowerShell 7 that reaches SQL Server)
./Install-AuditSearch.ps1 -SqlServer sql01 -ServiceAccount 'CONTOSO\svc-auditsearch$' -WebAppAccount 'CONTOSO\svc-auditweb$'

# 2. The scheduled load (on the job server, elevated)
./tools/Install-AuditSearchJobServer.ps1 -SqlServer sql01 -TenantId contoso.onmicrosoft.com -ClientId <app id> `
    -CertificateThumbprint <thumbprint> -ServiceAccount 'CONTOSO\svc-auditsearch$'

# 3. The site (on the web server, elevated)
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

Built for volume: the first load brings in six months oldest first, in loads of about 5 million records, so a
tenant with hundreds of millions of records is loaded over days without one unbounded transaction.
[docs/DEPLOYMENT.md](docs/DEPLOYMENT.md) has the sizing and how long the first load takes.

Version 1.0.0 has not been installed anywhere. The engine, the site's rules and the installers' decisions are
tested; the SQL scripts are checked for syntax only and have not run on a SQL Server; nothing has run against a
live tenant or IIS. [CHANGELOG.md](CHANGELOG.md) lists what was checked and what was not, under "Known limits".
Read it before the first install.
