# Preview: the site with sample data

The preview runs the real site on your own computer against 300 made-up records from the last 7 days (people at CONTOSO, guests at fabrikam and tailspintoys) and the catalog the installer ships, read from `sql/Create-AuditSearchCatalog.sql`. It needs the .NET 10 SDK and nothing else: no SQL Server, no IIS, no Windows sign-in. It is a development tool and is not deployed.

```bash
dotnet run --project web/AuditSearch.Preview -- 5199
```

Open http://localhost:5199/. You are signed in as `CONTOSO\avery` with the Admin role.

What it does and does not show:

- The pages, sentences, filters, common questions, saved searches and admin pages are the shipped code.
- The search runs in memory with the same rules as `app.usp_SearchAuditRecords`, written again in C#. It shows how the pages behave, not how the procedure performs. `tests/Test-SqlIntegration.ps1` tests the procedure itself.
- Edits on the admin pages are not kept. Saved searches and grants last until the preview stops. A sample organization stands in for Active Directory: look for the leader "Rowan".

The page tests in `web/AuditSearch.Tests/PageTests.cs` use the same host, so CI renders every page on each push.
