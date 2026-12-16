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
| 5 | **Get all data for the last 6 months; there may be hundreds of millions of records.** This replaces the 30 days first asked for. | `RetentionDays` defaults to 180, which is also the longest Purview keeps these records, so the store holds everything Purview has. The first load is cut into loads of about 5 million records, oldest first, one a source in turn. Sizing and the first load's duration are in DEPLOYMENT.md. |

| 6 | **Shred the JSON, and add columns by themselves when a record carries an element the shredded tables do not have.** | One shredded table a source (`shred.<SourceKey>`), one column an element, listed in `audit.ShredField`. A load's new elements become columns before it is merged. |

Assumed in building number 6, not asked:

- **Top-level elements only.** An element that is an object or a list is one column holding JSON text, not a
  column for each thing inside it. Going deeper multiplies the columns and has no natural end.
- **One table a source**, not one wide table: SharePoint and Power BI records share few elements.
- **Every column is text** (`NVARCHAR(MAX)`). An element's type can differ between records, and a column's type
  cannot be changed cheaply once hundreds of millions of rows have it.
- **400 columns a source at most** (`MaxShredColumns`, never more than 1,000, which is near SQL Server's own
  limit). Elements past that stay in the raw record and are listed as over the limit in Admin > Fields.
- **Columns are never dropped or renamed.**
- **No shredded column is indexed.** A search by field reads every record the other filters leave.

## Assumed, not asked

Each of these was chosen to keep the build moving. Say so if one is wrong; each is one place in the code.

| Assumption | Where it lives |
|---|---|
| The names: application "Purview Audit Search", database `PurviewAuditSearch`, schemas `audit` and `app`, database role `AuditSearchWebApp`, scheduled task "Purview Audit Search load". | Installer defaults. The database name is a parameter; the rest are fixed. |
| "Razor aspx" means ASP.NET Core Razor Pages (`.cshtml`), as the Copilot dashboard is built. Web Forms (`.aspx`) is a different, older framework and was not used. | `web/AuditSearch` |
| The 180 days are counted from the time of the event (`CreationTime`), in UTC, not from when the record was loaded. A record loaded on day 179 of its life is deleted a day later. | `audit.RetentionCutoffUtc()` |
| Retention can be set from 1 to 180 days. 180 is how long Purview keeps a record under Audit (Standard). Tenants with Audit (Premium) keep some records a year; this app does not load past 180 days. | `RetentionDays`, Admin > Sources |
| Times are shown in UTC until a reporting time zone is set. Storage is always UTC. | `ReportingTimeZone`, Admin > Sources |
| The load runs every 6 hours and re-reads the last 24 hours each time, because Purview can deliver a record hours after the event. Records are therefore up to about 6 hours behind, plus Purview's own delay. | `-EveryHours`, `LookbackHours` |
| The load uses at most 100 audit-search submissions in any 24 hours. Microsoft allows about 200 for the whole tenant, and the Copilot app draws on the same allowance. This is what sets how long the first load takes; DEPLOYMENT.md says when to raise it. | `MaxSubmissionsPer24h` |
| The access log is kept 365 days, and never less than 30. | `AccessLogRetentionDays` |
| A separate app registration from the Copilot app's, with only `AuditLogsQuery.Read.All`. No script creates it; DEPLOYMENT.md has the steps. | docs |
| Admin includes everything a Searcher does. An administrator's searches are logged like anyone's. | `AccessRules` |
| Nobody can "view as" another person, in any environment. | Not built |
| The site cannot read the records table. It can only run the search procedures, so every read goes through the retention rule. | `AuditSearchWebApp` grants |
| No Power BI model, no email, no API. The request was for a search page. | Not built |

## Hypotheses about Microsoft's data

None of these has been checked against a live tenant. Each is checked in the first-install steps in
DEPLOYMENT.md, and each can be corrected in `audit.Source` without a code change, except the last.

1. OneDrive records carry a service of `OneDrive`, not `SharePoint`, in the audit search's result.
2. The record-type names the audit search accepts for Power Platform: `PowerAppsApp`, `PowerAppsPlan`,
   `PowerAppsResource`, `MicrosoftFlow`, `PowerPagesSite`, `PowerPlatformAdminDlp`,
   `PowerPlatformAdminEnvironment`, `PowerPlatformAdministratorActivity`, `PowerBIAudit`, `PowerBIDlp`, `CRM`.
3. Record-type searches are sent to the beta endpoint, as copilot-audit-backfill does; service searches to v1.0.
4. Copilot Studio records are found by a fixed list of 14 operation names (`BotCreate`, `BotDelete`, `BotUpdateOperation-BotPublish` and the rest, in `audit.Source`). An operation Microsoft adds later is not loaded until it is added to the list.
5. The JSON field names the search columns are read from (`ObjectId`, `SourceFileName`, `SiteUrl`, `ClientIP`,
   and the Power Platform equivalents) in `audit.fnShredAuditRecord`. A field read from the wrong name leaves a
   search column empty; the raw record is still stored whole and still found by record id, user, operation and date.
