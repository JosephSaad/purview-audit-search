# Deployment

Three installs, in this order: the database, the scheduled load, the site. Each command is safe to run again and
keeps every setting it is not given. When a step fails, fix what it names and run the same command again.

## Before you start

| You need | Why |
|---|---|
| SQL Server 2017 or later | `COMPRESS`, `STRING_AGG`, `CREATE OR ALTER` |
| A job server: Windows, PowerShell 7.2 or later, the `Microsoft.Graph.Authentication` module | Runs the scheduled load |
| A web server: Windows Server 2019 or later | Runs the site on IIS |
| Two service accounts, gMSAs for preference: one for the load (`CONTOSO\svc-auditsearch$`), one for the site (`CONTOSO\svc-auditweb$`) | No passwords to store. The load's account owns the data; the site's can only run the search procedures. |
| An Entra app registration (below) | The load signs in as it |
| Audit logging on in Microsoft Purview | Nothing is recorded otherwise |
| A TLS certificate for the site's host name, in Local Computer > Personal on the web server | Audit records should not cross the network in clear |

## Sizing for hundreds of millions of records

The size of a record was measured on one installation: 1.09 TB for 237 million records, about 4.6 KB each with
its indexes and its searchable fields (SharePoint, mostly). The rest are planning figures: check them against the
first days of the load (Admin > Health shows the records held by each source, and the database's size) before
you fix the disk.

| | 100 million records | 300 million | 500 million |
|---|---|---|---|
| A day, over 180 days | 0.6 million | 1.7 million | 2.8 million |
| Data file, at about 4.6 KB a record: the record, its indexes and its shredded rows | 460 GB | 1,400 GB | 2,300 GB |
| Audit searches for the first load, at about 1,000,000 records each (the most `RecordsPerSearch` chooses by itself) | 100 | 300 | 500 |
| First load at 100 searches a day (the default) | 1 day | 3 days | 5 days |
| First load at 180 searches a day | 1 day | 2 days | 3 days |

- **Disk.** Create the data file at its full size on fast storage, and give the log 20 GB: each load is one
  transaction of about 5 million records. `tempdb` needs about the same.
- **File growth.** A database the installer creates grows 1 GB at a time (data) and 512 MB (log). On an existing
  database the installer changes nothing and says so when a file of 10 GB or more grows by percent or by under
  256 MB, with the statement to run; Admin > Health marks it too. A 1 TB database was found growing 64 MB at a
  time: every merge then stops many times to grow the file.
- **Memory and cores.** Every search first reads a columnstore index of the searchable columns
  (`CS_AuditRecord_Search`), a fraction of the table's size: give SQL Server memory for it, and let a query use
  several cores (the database's MAXDOP; 8 is what the timings in the changelog were taken with). A search by user,
  item, IP or record id seeks an index of its own and stays fast at any size.
- **The installer's first run over existing data builds that index**, once: about a minute for each 5 million
  records, with searches waiting meanwhile. Stop the load first (the installer waits for it anyway).
- **Read-committed snapshot.** The installer turns it on (`READ_COMMITTED_SNAPSHOT`), so searches and the Health
  page read the last committed data while a load merges, instead of waiting for it. It needs a moment with no
  other session in the database; when a load holds it, the installer prints the command to run later. `tempdb`
  holds the row versions: give it room.
- **The first load's time is set by Microsoft's allowance, not by your hardware.** One audit search returns at
  most about 1 million records, and the tenant may submit about 200 searches in any 24 hours, shared with the
  Purview portal and copilot-audit-backfill. To finish sooner, raise this load's share for the first load and
  put it back afterwards:

  ```powershell
  ./tools/Install-AuditSearchJobServer.ps1 -SqlServer sql01 -MaxSubmissionsPer24h 180
  ```

  At 180 the Copilot app's own nightly load and anyone searching in the portal are left about 20 a day. If the
  Copilot app is mid-backfill, do not run both first loads in the same week.
- **Nothing is lost while the first load runs.** It loads the oldest days first, so records about to pass
  Purview's own 180 days are taken before they go. The newest days arrive last: expect today's records to be
  searchable only when the first load has caught up.

## 1. The app registration

Create it by hand, once, in the Entra admin center. Use a registration of its own, not the Copilot app's: it
needs one permission.

1. **App registrations > New registration.** Name it `Purview Audit Search`. Single tenant. No redirect URI.
2. **API permissions > Add a permission > Microsoft Graph > Application permissions >**
   `AuditLogsQuery.Read.All`. Remove the default `User.Read`. **Grant admin consent.**
3. On the job server, create a certificate whose private key cannot be exported:

   ```powershell
   New-SelfSignedCertificate -Subject 'CN=Purview Audit Search' -CertStoreLocation Cert:\LocalMachine\My -KeyExportPolicy NonExportable -KeySpec Signature -NotAfter (Get-Date).AddYears(2)
   ```

   Export its public key (`.cer`) and upload it under **Certificates & secrets > Certificates**. Do not create a
   client secret.
4. Note the tenant, the application (client) ID and the certificate's thumbprint.

## 2. The database

From any machine with PowerShell 7 that reaches SQL Server, as an account that can create the database and
logins:

```powershell
./Install-AuditSearch.ps1 -SqlServer sql01 -ServiceAccount 'CONTOSO\svc-auditsearch$' -WebAppAccount 'CONTOSO\svc-auditweb$'
```

It creates `PurviewAuditSearch` (SIMPLE recovery), runs the six scripts in `sql\`, stores `RetentionDays` (180)
and `ReportingTimeZone` (UTC), makes the load's account owner of the data and adds the site's account to
`AuditSearchWebApp`.

- Another retention or time zone: add `-RetentionDays 90 -ReportingTimeZone 'Eastern Standard Time'`. The zone is
  a Windows time zone name. Both can be changed later in Admin > Sources.
- A shorter first load: add `-FirstLoadDays 30`. Each source's first load then reads only the last 30 days, and the
  records build up to `RetentionDays` as the days pass. Set it before the first load runs; it can also be set in
  Admin > Sources, and it applies to any source added later.
- The server is kept at MAXDOP 1: add `-DatabaseMaxDop 8` (or the cores you can give it). It sets this database's
  own MAXDOP, so merges and searches use several cores while every other database stays at the server's setting.
  The installer prints how many cores a query in the database may use.
- The database takes in millions of records a day: `-PartitionByDay` splits the record table and the field tables
  by day, once, so the purge empties whole days at once in place of deleting their rows. Run it with the load
  stopped; it rebuilds every index and cannot be undone. Not needed for a small tenant.
- A DBA creates the logins: add `-SkipLogins`.
- SQL Server uses its own self-signed certificate: add `-TrustServerCertificate` here and in the next two steps.

## 3. The scheduled load

On the job server, in an elevated PowerShell 7, from the folder holding these files:

```powershell
./tools/Install-AuditSearchJobServer.ps1 -SqlServer sql01 -TenantId contoso.onmicrosoft.com -ClientId <application id> -CertificateThumbprint <thumbprint> -ServiceAccount 'CONTOSO\svc-auditsearch$'
```

It stores the sign-in settings in the database, lets the account read the certificate's private key, and
registers the task **Purview Audit Search load**, every 6 hours. A gMSA needs no password; for any other account,
set its password on the task in Task Scheduler.

Then run the first load yourself, so you see it:

```powershell
./Invoke-AuditSearchPipeline.ps1 -SqlServer sql01 -Database PurviewAuditSearch
```

Or keep the values in a file once and start with one word after that. `Start-AuditSearch.ps1` writes what it is
given to `production.settings.psd1` beside itself (no secret: the certificate is named by its thumbprint) and reads
it on every later run:

```powershell
./Start-AuditSearch.ps1 -SqlServer sql01 -Database PurviewAuditSearch -SaveOnly   # writes the file, starts nothing
./Start-AuditSearch.ps1            # starts the pipeline
./Start-AuditSearch.ps1 -Status    # where each source stands
./Start-AuditSearch.ps1 -Stop      # from another window: stops the running load without losing work
```

Add `-TrustServerCertificate`, `-TenantId`, `-ClientId`, `-CertificateThumbprint` or `-LogFolder` to the first
command when the job server installer has not stored them.

The first load of each source starts 180 days back and takes days on a large tenant (the table above). You do
not need to watch it:

- It is cut into loads of about 5 million records, oldest first, one a source in turn. Each load is merged and
  searchable as it finishes, and Admin > Health shows how far each source has reached, and, while a load runs, how
  much of it Purview has searched and how much is written.
- The log says every 15 seconds what the load is doing: how much of its range is loaded, how many searches
  Purview is still running and for how long, how many records the finished searches found and how long their
  download will take, and, during the merge, which of its four steps it is on.
- A source that lists record types (Power Platform, Power BI) searches each type on its own in a big load, with
  windows sized for that type's volume. A source that filters by service only (SharePoint) is one search for all
  its types; the log prints the command that lists its types, to split it the same way (see SOURCES.md).
- When the day's allowance of audit searches is used, the load waits, logging "Submission budget reached" and
  the time of the next search, and carries on by itself.
- A scheduled run stops starting new loads after 5 hours (`MaxRunHours`), runs the purge, and ends. The next run,
  an hour later at most, carries on from where each source ended.
- You can stop it at any time with Ctrl+C. Run it again, or leave it to the task: it resumes.

### Check the first load (do not skip)

This version has not run against a live tenant. Four things about Microsoft's data were assumed
([DECISIONS.md](DECISIONS.md), "Hypotheses"). After the first load, in the site:

1. **Admin > Health.** Every source shows a finished load and a row count. A source whose load failed with
   "invalid filter" names a record type the audit search does not accept: correct the source's row in
   `audit.Source` and run again.
2. **Admin > Health, "Left out".** The SharePoint source shows the records left out because they were on a
   personal site ("Site: OneDrive personal site") or their service was not SharePoint. Those counts are OneDrive.
   If both are zero on a tenant that uses OneDrive, search for a file you know is in someone's OneDrive: it must
   not be found.
3. **Search each source** for the last day and open one record. Check that Item and Location are filled. Where
   they are empty, the raw JSON on the record page shows the field name to add to `audit.fnShredAuditRecord`.
   Then open **Admin > Fields**: each source lists the elements found in its records, each with a column. A red
   notice there means some elements got no column; it says why.
4. **Compare one hour** of one source with the same search in the Purview portal. The counts should match, less
   what the exclusion rules left out.

### Before the first install: run the database test

`tests/Test-SqlIntegration.ps1` installs into a scratch database on a SQL Server you name, merges two small loads
and checks the merge, the shredding, the search and the purge, then drops the database. Run it against your own
server's version and collation before the real install:

```powershell
./tests/Test-SqlIntegration.ps1 -SqlServer sql01
```

To see the site run against that database with your own Windows sign-in before IIS is involved, keep the database
and run the site test against it. It starts the site on Kestrel on this machine, opens every page as you, and checks
the access log. Drop the scratch database afterwards.

```powershell
./tests/Test-SqlIntegration.ps1 -SqlServer sql01 -Database AuditSearchTry -Keep
./tests/Test-SiteSmoke.ps1 -SqlServer sql01 -Database AuditSearchTry
```

## 4. The site

On the web server, in an elevated **Windows PowerShell 5.1** (`powershell.exe`, not PowerShell 7: the IIS module it uses works only there), from the `web` folder. The first run needs the .NET 10 SDK to
publish from source, or a published folder or zip as `-PackagePath`.

```powershell
./Install-AuditSearchSite.ps1 -SqlServer sql01 -BootstrapAdmins 'CONTOSO\avery.admin' -AppPoolIdentity 'CONTOSO\svc-auditweb$' -HostName auditsearch.contoso.com -CertificateThumbprint <thumbprint>
```

It installs the IIS role services, checks for the ASP.NET Core 10 Hosting Bundle (give `-HostingBundlePath` to
install it), copies the site, writes `appsettings.Production.json`, creates the app pool and the site, and turns
Windows authentication on and anonymous off. `-WhatIf` checks the inputs and changes nothing.

`-BootstrapAdmins` are accounts as `DOMAIN\name`, not groups. They hold Admin whatever the database says. Name one
or two, sign in, and grant everyone else, people, AD groups or all users under a leader, in **Admin > Access**.
A grant to all users under someone needs the Manager field filled in in Active Directory, and each web server able to reach
a domain controller of the people's domain on LDAP (TCP 389). Where people are in another forest, its trust must let
the site's account read them.

For single sign-on without a prompt, register the host name on the site's account once, as a domain
administrator. The installer prints the command:

```powershell
setspn -S HTTP/auditsearch.contoso.com CONTOSO\svc-auditweb$
```

## Updating

Copy the new files over the old on each server, then run the same three installers with no settings:

```powershell
./Install-AuditSearch.ps1 -SqlServer sql01
```

```powershell
# Windows PowerShell 5.1 (powershell.exe), elevated
./web/Install-AuditSearchSite.ps1
```

The database installer stops at once if a load is running; run it again when the load has finished. The job
server needs no re-install unless a setting changes.

## Removing

Delete the scheduled task, the IIS site and its app pool, the database, and the app registration. Nothing else is
installed.
