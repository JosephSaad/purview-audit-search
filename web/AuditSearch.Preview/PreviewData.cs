using System.Globalization;
using System.Text;
using System.Text.Json;
using AuditSearch.Infrastructure;
using Microsoft.Extensions.Options;

namespace AuditSearch.Preview;

/// <summary>Sample records and the shipped catalog, read from sql/Create-AuditSearchCatalog.sql so the preview shows what an install seeds.</summary>
sealed class PreviewData
{
    public required List<InteractionRow> Interactions { get; init; }
    public required List<FilterRow> Filters { get; init; }
    public required List<LabelRow> Labels { get; init; }
    public required List<ValueLabelRow> Values { get; init; }
    public required List<AuditRow> Records { get; init; }
    public List<SavedSearchRow> Saved { get; } = [];
    public Catalog Catalog => new(Interactions, Filters, Labels, Values);

    public static readonly (string Key, string Name)[] Sources =
        [("SharePoint", "SharePoint"), ("PowerBI", "Power BI"), ("PowerPlatform", "Power Platform"), ("Dataverse", "Dataverse"), ("CopilotStudio", "Copilot Studio"),
         ("Exchange", "Exchange Online")];

    /// <summary>The sources switched on. Exchange is off as shipped, with no records: the search form does not offer it, Admin > Sources does.</summary>
    public HashSet<string> SourcesOn { get; } = ["SharePoint", "PowerBI", "PowerPlatform", "Dataverse", "CopilotStudio"];
    /// <summary>Sources kept shorter than the database's retention, as an administrator set them while the preview ran.</summary>
    public Dictionary<string, int> SourceDays { get; } = [];
    /// <summary>What holds the purge's lock: a purge, as Health's sample shows, or a field table's conversion.</summary>
    public string PurgeLock { get; set; } = "Purge";
    /// <summary>audit.PipelineSetting as the preview's pages wrote it: empty at the start, so every setting reads as its default.</summary>
    public Dictionary<string, SettingRow> Settings { get; } = [];
    public int RetentionDays => Settings.TryGetValue("RetentionDays", out var r) && int.TryParse(r.Value, out var d) && d is >= 1 and <= 180 ? d : 180;

    public static PreviewData Load()
    {
        var dir = AppContext.BaseDirectory;
        while (dir is not null && !File.Exists(Path.Combine(dir, "sql", "Create-AuditSearchCatalog.sql"))) dir = Path.GetDirectoryName(dir);
        if (dir is null) throw new InvalidOperationException("Run the preview from inside the repository: it reads sql/Create-AuditSearchCatalog.sql.");
        var sql = File.ReadAllText(Path.Combine(dir, "sql", "Create-AuditSearchCatalog.sql"));
        var id = 0;
        return new PreviewData
        {
            /* The activities the catalog script marks hidden (its UPDATE ... SET Hidden = 1) are not read here: the preview starts with none. */
            Interactions = Block(sql, "@interaction").Select(v => new InteractionRow(v[0], v[1], v[2], v[3], v[4], v[5] == "1", false)).ToList(),
            Filters = Block(sql, "@filter").Select(v => new FilterRow(++id, v[0], v[1], v[2], v[3], v[4], int.Parse(v[5], CultureInfo.InvariantCulture), v[6] == "1", false)).ToList(),
            Labels = Block(sql, "@label").Select(v => new LabelRow(v[0], v[1], v[2], false)).ToList(),
            Values = Block(sql, "@value").Select(v => new ValueLabelRow(v[0], v[1], v[2], v[3], false)).ToList(),
            Records = Sample(),
        };
    }

    /// <summary>The rows of one INSERT INTO @name (...) VALUES block, each a list of its values as text.</summary>
    static List<List<string>> Block(string sql, string name)
    {
        var start = sql.IndexOf($"INSERT INTO {name} ", StringComparison.Ordinal);
        start = sql.IndexOf("VALUES", start, StringComparison.Ordinal) + 6;
        var rows = new List<List<string>>();
        var i = start;
        while (i < sql.Length)
        {
            while (i < sql.Length && char.IsWhiteSpace(sql[i])) i++;
            if (sql[i] == ';' || sql[i] != '(') break;
            i++;
            var row = new List<string>();
            while (true)
            {
                while (char.IsWhiteSpace(sql[i])) i++;
                if (sql[i] == 'N' && sql[i + 1] == '\'') i++;
                if (sql[i] == '\'')
                {
                    var sb = new StringBuilder();
                    i++;
                    while (true)
                    {
                        if (sql[i] == '\'' && sql[i + 1] == '\'') { sb.Append('\''); i += 2; }
                        else if (sql[i] == '\'') { i++; break; }
                        else sb.Append(sql[i++]);
                    }
                    row.Add(sb.ToString());
                }
                else
                {
                    var j = i;
                    while (sql[i] != ',' && sql[i] != ')') i++;
                    row.Add(sql[j..i].Trim());
                }
                while (char.IsWhiteSpace(sql[i])) i++;
                if (sql[i] == ',') { i++; continue; }
                i++; // )
                break;
            }
            rows.Add(row);
            while (i < sql.Length && char.IsWhiteSpace(sql[i])) i++;
            if (i < sql.Length && sql[i] == ',') i++;
        }
        return rows;
    }

    /// <summary>About 300 records over the last 7 days: people of CONTOSO doing what the catalog names, and a few things it does not.</summary>
    static List<AuditRow> Sample()
    {
        var rnd = new Random(42);
        string[] people = ["avery@contoso.com", "blake@contoso.com", "casey@contoso.com", "drew@contoso.com", "emery@contoso.com", "frankie@contoso.com"];
        string[] sites = ["https://contoso.sharepoint.com/sites/finance", "https://contoso.sharepoint.com/sites/hr", "https://contoso.sharepoint.com/sites/marketing"];
        string[] files = ["Budget 2027.xlsx", "Salaries.xlsx", "Board deck.pptx", "Roadmap.docx", "Brand guide.pdf", "Offer letter.docx"];
        string[] agents = ["Mozilla/5.0 (Windows NT 10.0; Win64; x64) Edge/131.0", "Microsoft Office Excel 2016", "OneDriveSync/24.1"];
        string[] workspaces = ["Finance analytics", "Sales pipeline", "HR people metrics"];
        string[] reports = ["Quarterly revenue", "Headcount by team", "Pipeline forecast"];
        string[] guests = ["partner@fabrikam.com", "auditor@tailspintoys.com"];
        (string Op, int Weight)[] sp =
        [
            ("FileAccessed", 40), ("FileModified", 15), ("FileDownloaded", 14), ("FileUploaded", 6), ("PageViewed", 18), ("SearchQueryPerformed", 6),
            ("SharingSet", 7), ("AnonymousLinkCreated", 3), ("SecureLinkCreated", 3), ("FileSyncDownloadedFull", 5), ("FileRecycled", 3),
            ("FileDeletedSecondStageRecycleBin", 2), ("SiteCollectionAdminAdded", 1), ("FileSensitivityLabelRemoved", 2), ("FileMalwareDetected", 1),
            ("FileVersionsAllDeleted", 2),
        ];
        (string Op, int Weight)[] bi = [("ViewReport", 30), ("ViewDashboard", 10), ("ExportReport", 6), ("AnalyzeInExcel", 4), ("ShareReport", 4), ("PublishToWebReport", 1), ("DLPRuleMatch", 1)];
        (string Op, int Weight)[] pp = [("LaunchPowerApp", 12), ("CreateFlow", 2), ("EditFlow", 3)];
        string Pick((string Op, int Weight)[] ops)
        {
            var n = rnd.Next(ops.Sum(o => o.Weight));
            foreach (var (op, w) in ops) { if (n < w) return op; n -= w; }
            return ops[0].Op;
        }
        var now = DateTime.UtcNow;
        var rows = new List<AuditRow>();
        for (var i = 0; i < 300; i++)
        {
            var when = now.AddMinutes(-rnd.Next(7 * 24 * 60));
            var user = people[rnd.Next(people.Length)];
            var ip = $"10.20.{rnd.Next(1, 4)}.{rnd.Next(2, 250)}";
            var bucket = rnd.Next(100);
            var d = new Dictionary<string, object?> { ["CreationTime"] = when.ToString("s", CultureInfo.InvariantCulture), ["Id"] = Guid.NewGuid().ToString(), ["UserId"] = user, ["ClientIP"] = ip, ["UserType"] = 0, ["ResultStatus"] = "Succeeded" };
            AuditRow row;
            if (bucket < 65)
            {
                var op = Pick(sp);
                var site = sites[rnd.Next(sites.Length)];
                var file = files[rnd.Next(files.Length)];
                var folder = site + "/Shared Documents";
                d["Workload"] = "SharePoint"; d["Operation"] = op; d["SiteUrl"] = site; d["SourceRelativeUrl"] = "Shared Documents";
                d["SourceFileName"] = file; d["SourceFileExtension"] = Path.GetExtension(file).TrimStart('.'); d["ItemType"] = "File";
                d["UserAgent"] = agents[rnd.Next(agents.Length)];
                d["AppAccessContext"] = new Dictionary<string, object?> { ["ClientAppName"] = rnd.Next(2) == 0 ? "Microsoft Teams" : "SharePoint Online Web Client", ["AADSessionId"] = Guid.NewGuid().ToString() };
                if (op is "SharingSet" or "SecureLinkCreated")
                {
                    var guest = rnd.Next(3) == 0;
                    d["TargetUserOrGroupName"] = guest ? guests[rnd.Next(guests.Length)] : people[rnd.Next(people.Length)];
                    d["TargetUserOrGroupType"] = guest ? "Guest" : "Member";
                    d["EventData"] = "<PermissionsGranted>Contribute</PermissionsGranted>";
                }
                if (op == "SiteCollectionAdminAdded") { d["TargetUserOrGroupName"] = people[rnd.Next(people.Length)]; d["ItemType"] = "Site"; d.Remove("SourceFileName"); }
                if (op == "SearchQueryPerformed") { d["SearchQueryText"] = new[] { "salaries", "budget", "layoffs plan" }[rnd.Next(3)]; d.Remove("SourceFileName"); }
                if (op == "PageViewed") { d["SourceFileName"] = "Home.aspx"; d["ItemType"] = "Page"; }
                if (op == "FileSensitivityLabelRemoved") d["SourceLabel"] = "Confidential";
                row = new AuditRow { SourceKey = "SharePoint", RecordType = "SharePointFileOperation", Service = "SharePoint", Operation = op, ItemName = d.GetValueOrDefault("SourceFileName") as string, Location = site, ObjectId = folder + "/" + file };
            }
            else if (bucket < 92)
            {
                var op = Pick(bi);
                var ws = workspaces[rnd.Next(workspaces.Length)];
                var rep = reports[rnd.Next(reports.Length)];
                d["Workload"] = "PowerBI"; d["Operation"] = op; d["WorkSpaceName"] = ws; d["ReportName"] = rep; d["DatasetName"] = rep + " model";
                d["ConsumptionMethod"] = rnd.Next(3) == 0 ? "Teams" : "Power BI Web"; d["DistributionMethod"] = rnd.Next(2) == 0 ? "Workspace" : "Shared";
                if (op == "ShareReport") d["SharingInformation"] = new[] { new Dictionary<string, object?> { ["RecipientEmail"] = people[rnd.Next(people.Length)], ["ResharePermission"] = "Read" }, new Dictionary<string, object?> { ["RecipientEmail"] = guests[0], ["ResharePermission"] = "Read" } };
                if (op is "ExportReport") d["ExportedArtifactInfo"] = new Dictionary<string, object?> { ["ExportType"] = rnd.Next(2) == 0 ? "PDF" : "Excel" };
                if (op == "DLPRuleMatch") d["DataClassification"] = "Credit card number";
                row = new AuditRow { SourceKey = "PowerBI", RecordType = "PowerBIAudit", Service = "PowerBI", Operation = op, ItemName = rep, Location = ws };
            }
            else if (bucket >= 96)
            {
                var org = rnd.Next(2) == 0 ? "contoso" : "contoso-test";
                d["Workload"] = "CRM"; d["Operation"] = "Update"; d["EntityName"] = "account";
                d["CrmOrganizationUniqueName"] = "unq" + org.Replace("-", ""); d["InstanceUrl"] = $"https://{org}.crm.dynamics.com/";
                row = new AuditRow { SourceKey = "Dataverse", RecordType = "CRM", Service = "CRM", Operation = "Update", ItemName = "account", Location = "unq" + org.Replace("-", "") };
            }
            else
            {
                var op = Pick(pp);
                d["Workload"] = "PowerPlatform"; d["Operation"] = op;
                string? item;
                if (op == "LaunchPowerApp")
                {
                    item = new[] { "Expense claims", "Leave requests" }[rnd.Next(2)];
                    d["PropertyCollection"] = new[]
                    {
                        new Dictionary<string, object?> { ["Name"] = "powerplatform.analytics.resource.power_app.display_name", ["Value"] = item },
                        new Dictionary<string, object?> { ["Name"] = "powerplatform.analytics.resource.environment.name", ["Value"] = "Contoso (default)" },
                        new Dictionary<string, object?> { ["Name"] = "enduser.role", ["Value"] = "User" },
                    };
                }
                else { item = new[] { "Notify finance of new invoices", "Copy HR forms" }[rnd.Next(2)]; d["FlowDisplayName"] = item; d["FlowConnectorNames"] = "SharePoint, Office 365 Outlook"; }
                row = new AuditRow { SourceKey = "PowerPlatform", RecordType = "PowerAppsApp", Service = "PowerApps", Operation = op, ItemName = item, Location = "Contoso (default)" };
            }
            row.CreatedUtc = when;
            row.RecordId = (string)d["Id"]!;
            row.UserId = user;
            row.UserType = "Regular";
            row.ClientIp = ip;
            row.ResultStatus = "Succeeded";
            row.AuditData = JsonSerializer.Serialize(d);
            rows.Add(row);
        }
        return rows.OrderByDescending(r => r.CreatedUtc).ToList();
    }

    /// <summary>The values a refine row can name: every path of the sample records, by source.</summary>
    public List<(string SourceKey, string Element)> Fields() =>
        Records.SelectMany(r => Plain.Flatten(r.AuditData).Select(v => (r.SourceKey, v.Path))).Distinct().OrderBy(x => x.SourceKey).ThenBy(x => x.Path).ToList();
}

/// <summary>Answers the site's queries from the sample data, matched by what each query reads. Nothing is written but saved searches and grants, in memory.</summary>
sealed class PreviewDb(PreviewData data, IOptions<AppOptions> options) : Db(options)
{
    static Task<List<T>> L<T>(System.Collections.IEnumerable items) => Task.FromResult(items.Cast<T>().ToList());

    /// <summary>What the site wrote to the access log while the preview ran, newest last.</summary>
    readonly List<LogRow> _log = [];
    static readonly DateTime Started = DateTime.UtcNow;
    static readonly DateTime Today = Started.Date;

    public List<GrantRow> Grants { get; } =
    [
        new(1, PreviewAuth.Sid, PreviewAuth.Name, "User", "Admin", "Install-AuditSearch.ps1", Today.AddDays(-20)),
        new(2, "S-1-5-21-1-2-3-2101", @"CONTOSO\Compliance Investigators", "Group", "Searcher", PreviewAuth.Name, Today.AddDays(-19)),
        new(3, "S-1-5-21-1-2-3-1002", @"CONTOSO\blake", "User", "Searcher", PreviewAuth.Name, Today.AddDays(-3)),
    ];

    public override Task<List<T>> QueryAsync<T>(string sql, object? args = null, int timeout = 60)
    {
        var now = DateTime.UtcNow;
        /* The role check reads (SID, role) pairs; the Access page reads whole grants. */
        if (sql.StartsWith("SELECT PrincipalSid, Role, PrincipalType FROM app.RoleGrant")) return L<T>(Grants.Select(g => (g.PrincipalSid, g.Role, g.PrincipalType)));
        if (sql.Contains("FROM app.RoleGrant"))
            return L<T>(Grants.Where(g => !sql.Contains("WHERE GrantId = @id") || Args(args).GetValueOrDefault("id") == g.GrantId.ToString()));
        /* The sources the search form offers: on, or holding records. */
        if (sql.Contains("s.RetentionDays AS Days"))
            return L<T>(PreviewData.Sources.Where(s => data.SourceDays.TryGetValue(s.Key, out var d) && d < data.RetentionDays && (data.SourcesOn.Contains(s.Key) || data.Records.Any(r => r.SourceKey == s.Key)))
                .Select(s => new OwnRetention(s.Key, s.Name, data.SourceDays[s.Key])));
        if (sql.Contains("SELECT s.SourceKey, s.DisplayName FROM audit.Source AS s"))
            return L<T>(PreviewData.Sources.Where(s => data.SourcesOn.Contains(s.Key) || data.Records.Any(r => r.SourceKey == s.Key)).Select(s => (s.Key, s.Name)));
        if (sql.Contains("FROM audit.PipelineSetting WHERE Name IN"))
        {
            var names = JsonSerializer.SerializeToElement(args).GetProperty("names").EnumerateArray().Select(n => n.GetString()).ToHashSet();
            return L<T>(data.Settings.Values.Where(r => names.Contains(r.Name)));
        }
        if (sql.Contains("FROM audit.Source AS s"))
            return L<T>(PreviewData.Sources.Select((src, i) =>
            {
                var held = data.Records.Where(r => r.SourceKey == src.Key).ToList();
                var on = held.Count > 0;
                return new SourceRow
                {
                    SourceKey = src.Key, DisplayName = src.Name, Enabled = data.SourcesOn.Contains(src.Key),
                    Note = on ? null : data.SourcesOn.Contains(src.Key) ? "On in the preview, with no sample records." : "Off as shipped. Large: read the rule for MailItemsAccessed before switching it on.",
                    RetentionDays = data.SourceDays.TryGetValue(src.Key, out var own) ? own : null, EverMerged = on,
                    Services = src.Key, DataEndsUtc = on ? Today.AddHours(now.Hour) : null, LastMergedUtc = on ? Today.AddHours(now.Hour).AddMinutes(12) : null,
                    LastAdded = on ? held.Count / 7 : null, LastAlreadyLoaded = on ? 3 : null, LastExcluded = src.Key == "SharePoint" ? 41 : on ? 0 : null,
                    LastExpired = on ? 0 : null, LastSearches = on ? 1 : null, ExcludePersonalSites = src.Key == "SharePoint",
                };
            }));
        /* About how many records a shorter retention would delete: the sample records past the boundary's day, and that day whole. */
        if (sql.Contains("FROM audit.OperationDaily AS d WITH (NOLOCK)"))
        {
            var a = Args(args);
            var day = DateTime.Parse(a["day"]!, CultureInfo.InvariantCulture, DateTimeStyles.RoundtripKind).Date;
            var days = int.Parse(a["days"]!, CultureInfo.InvariantCulture);
            return L<T>(data.Records.Where(r => r.CreatedUtc.Date <= day && (a.GetValueOrDefault("source") is { } one ? r.SourceKey == one : !data.SourceDays.TryGetValue(r.SourceKey, out var own) || own > days))
                .GroupBy(r => r.SourceKey).Select(g => new RecordsPast(g.Key, g.Count())).OrderByDescending(r => r.Records));
        }
        if (sql.Contains("usp_RecordCounts"))
            return L<T>(data.Records.GroupBy(r => r.SourceKey).Select(g => (g.Key, (long)g.Count(), (DateTime?)g.Min(r => r.CreatedUtc), (DateTime?)g.Max(r => r.CreatedUtc))));
        if (sql.Contains("FROM audit.Source ORDER BY")) return L<T>(PreviewData.Sources.Select(s => (s.Key, s.Name)));
        if (sql.Contains("FROM audit.ShredField AS f")) return L<T>(ShredFields());
        if (sql.Contains("FROM audit.ShredTable")) return Task.FromResult(new List<T>());
        if (sql.Contains("FROM audit.ShredField WHERE Status = 'Column'")) return L<T>(data.Fields());
        if (sql.Contains("FROM audit.ExclusionRule"))
            return L<T>(new[]
            {
                new RuleRow(1, "SharePoint", "UserId", "app@sharepoint", true, "SharePoint's own app-only account: background jobs, not a person.", Today.AddDays(-20), "Install-AuditSearch.ps1"),
                new RuleRow(2, "SharePoint", "UserId", @"SHAREPOINT\system", true, "SharePoint's system account: timer jobs and maintenance.", Today.AddDays(-20), "Install-AuditSearch.ps1"),
            });
        /* A run under way and a load in progress, for Health's panel. */
        if (sql.Contains("FROM audit.PipelineRun WHERE Status = 'Running'")) return L<T>(new[] { new RunningRun(101, now.AddMinutes(-80), "JOBS01") });
        if (sql.Contains("FROM audit.Load WHERE MergedUtc IS NULL"))
            return L<T>(new[] { new PendingLoad(513, "SharePoint", Today.AddHours(now.Hour), Today.AddHours(now.Hour).AddHours(6), now.AddMinutes(-75), null) });
        if (sql.Contains("FROM audit.LoadWindow"))
            return L<T>(new[] { new LoadProgress(8, 0, 8, 2_400_000, 900_000, 2.25m, 6m, null, now.AddMinutes(-2),
                Waiting: 0, Loaded: 3, Failed: 0, Merged: 2, RowsMerged: 600_000, Reported: 3_800_000, RecentRows: 900_000, FirstLoadedUtc: now.AddMinutes(-45), Submissions: 9) });
        if (sql.Contains("FROM audit.PipelineRun"))
            return L<T>(Enumerable.Range(0, 7).Select(d => new RunRow(100 - d, Today.AddDays(-d).AddHours(2), Today.AddDays(-d).AddHours(2).AddMinutes(14 + d),
                d == 4 ? "Failed" : "Succeeded", d == 4 ? "Download" : null, d == 4 ? "Graph returned 503 for 2 of 5 searches; the next run fetched them." : null, "JOBS01", Today.AddDays(200))));
        /* One purge of each kind: running (the preview answers that a purge holds its lock), and every way one can have ended. */
        if (sql.Contains("FROM audit.PurgeRun"))
            return L<T>(new[]
            {
                new PurgeRow(36, now.AddMinutes(-25), null, now.AddDays(-180), 180, false, 1_250_000, "Fields", "shred.SharePoint__Tags", 3, 11, 4_800_000, now.AddSeconds(-20), null, "Sources at a retention of their own: Exchange 30 d", 71),
                new PurgeRow(35, Today.AddDays(-1).AddHours(3), Today.AddDays(-1).AddHours(3).AddMinutes(9), Today.AddDays(-181), 180, false, 310_000, null, null, 11, 11, 1_100_000, Today.AddDays(-1).AddHours(3).AddMinutes(9), "Completed", null, 64),
                new PurgeRow(34, Today.AddDays(-2).AddHours(3), Today.AddDays(-2).AddHours(4), Today.AddDays(-182), 180, false, 2_000_000, "Records", null, 0, 11, 0, Today.AddDays(-2).AddHours(4), "Stopped", @"Stopped on request of CONTOSO\avery at " + Today.AddDays(-2).AddHours(4).ToString("yyyy-MM-dd HH:mm", CultureInfo.InvariantCulture) + "Z.", 70),
                new PurgeRow(33, Today.AddDays(-3).AddHours(3), Today.AddDays(-3).AddHours(3).AddMinutes(2), Today.AddDays(-183), 180, false, 40_000, "Fields", "shred.PowerBI", 1, 11, 90_000, Today.AddDays(-3).AddHours(3).AddMinutes(2), "Failed", "Sample error text that the page must not show.", 58),
                new PurgeRow(32, Today.AddDays(-4).AddHours(3), Today.AddDays(-4).AddHours(5), Today.AddDays(-184), 180, false, 5_000_000, "Records", null, 0, 11, 0, Today.AddDays(-4).AddHours(5), "Abandoned", null, 66),
                new PurgeRow(31, Today.AddDays(-5).AddHours(3), null, Today.AddDays(-185), 180, false, 700_000, "Records", null, 0, 11, 0, Today.AddDays(-5).AddHours(4), null, null, 61),
                new PurgeRow(30, Today.AddDays(-6).AddHours(3), null, Today.AddDays(-186), 180, false, 12_000),
                new PurgeRow(29, Today.AddDays(-7).AddHours(3), Today.AddDays(-7).AddHours(3).AddMinutes(1), Today.AddDays(-187), 180, false, 0),
            });
        if (sql.Contains("FROM audit.Load WHERE MergedUtc IS NOT NULL ORDER BY LoadId DESC"))
            return L<T>(new[]
            {
                new LoadPaceRow(512, "SharePoint", Today.AddHours(now.Hour).AddMinutes(12), 1_240_000, 24m, 95, 1),
                new LoadPaceRow(511, "PowerBI", Today.AddHours(now.Hour).AddMinutes(-40), 3_100, 24m, 4, 1),
            });
        if (sql.Contains("FROM sys.database_files"))
            return L<T>(new[] { new DatabaseFileRow("AuditSearch", "ROWS", 20_480, 15_300, 64, 0), new DatabaseFileRow("AuditSearch_log", "LOG", 2_048, 120, 512, 0) });
        if (sql.Contains("FROM audit.LoadExclusion"))
            return L<T>(new[] { new ExclusionRow("SharePoint", 512, "Exclusion rule: UserId is app@sharepoint", 38), new ExclusionRow("SharePoint", 512, "OneDrive (not collected)", 3) });
        if (sql.Contains("FROM app.AccessLog"))
        {
            var a = Args(args);
            return L<T>(_log.AsEnumerable().Reverse()
                .Where(l => a.GetValueOrDefault("user") is not string u || l.UserName.StartsWith(u, StringComparison.OrdinalIgnoreCase))
                .Where(l => a.GetValueOrDefault("action") is not string act || l.Action == act).Take(100));
        }
        if (sql.Contains("FROM app.InteractionFilter WHERE Hidden")) return L<T>(data.Filters);
        if (sql.Contains("FROM app.InteractionFilter")) return L<T>(data.Filters.Select(f => new FilterAdminRow(f.FilterId, f.SourceKey, f.Category, f.Label, f.Element, f.Match, f.SortOrder, f.Confirmed, f.Edited, false)));
        if (sql.Contains("FROM app.Interaction")) return L<T>(data.Interactions);
        if (sql.Contains("FROM app.FieldLabel")) return L<T>(data.Labels);
        if (sql.Contains("FROM app.ValueLabel")) return L<T>(data.Values);
        if (sql.Contains("FROM app.SavedSearch")) return L<T>(data.Saved.OrderBy(s => s.Name));
        if (sql.Contains("usp_ListRecordTypes"))
            return L<T>(data.Records.Where(r => r.RecordType is not null).GroupBy(r => (r.SourceKey, r.RecordType!))
                .Select(g => new RecordTypeHeld(g.Key.SourceKey, g.Key.Item2, g.Count())));
        if (sql.Contains("usp_ListOperations"))
            return L<T>(data.Records.GroupBy(r => (r.SourceKey, r.Operation!))
                .Select(g => new OperationHeld(g.Key.SourceKey, g.Key.Item2, g.Count(), g.Min(r => r.CreatedUtc).Date, g.Max(r => r.CreatedUtc).Date)));
        if (sql.Contains("audit.ShredLimits")) return L<T>(new[] { (400, 50) });
        return Task.FromResult(new List<T>());
    }

    static Dictionary<string, string?> Args(object? args) => args is null ? [] :
        JsonSerializer.Deserialize<Dictionary<string, JsonElement>>(JsonSerializer.Serialize(args))!
            .ToDictionary(kv => kv.Key, kv => kv.Value.ValueKind == JsonValueKind.Null ? null : kv.Value.ToString());

    /// <summary>The shred registry as the load would leave it: one column per value of the sample records, lists in tables of their own.</summary>
    List<ShredFieldRow> ShredFields()
    {
        static string Name(string path) => new(path.Replace("[]", "").Select(c => char.IsLetterOrDigit(c) ? c : '_').ToArray());
        var rows = new List<ShredFieldRow>();
        foreach (var g in data.Records.GroupBy(r => r.SourceKey))
        {
            var seen = g.SelectMany(r => Plain.Flatten(r.AuditData).Select(v => v.Path).Distinct()).GroupBy(p => p).ToDictionary(x => x.Key, x => (long)x.Count());
            foreach (var (path, times) in seen.OrderBy(x => x.Key))
            {
                var cut = path.IndexOf("[]", StringComparison.Ordinal);
                var list = cut < 0 ? "" : path[..(cut + 2)];
                var table = cut < 0 ? g.Key : $"{g.Key}__{Name(list)}";
                rows.Add(new ShredFieldRow(g.Key, table, list, path, Name(cut < 0 ? path : path[(cut + 2)..].TrimStart('.')), "Column", null, Today.AddDays(-7), Today, times));
            }
        }
        return rows;
    }

    public override Task<T?> ScalarAsync<T>(string sql, object? args = null, int timeout = 60) where T : default
    {
        object? v = sql.Contains("APPLOCK_TEST") ? data.PurgeLock
                    : sql.Contains("N'PurgeStopRequested'") ? (data.Settings.TryGetValue("PurgeStopRequested", out var stop) && stop.Value == "1" ? 1 : null)
                    : sql.Contains("FROM audit.PipelineSetting WHERE Name = @name") ? (data.Settings.TryGetValue(Args(args).GetValueOrDefault("name") ?? "", out var row) ? row.Value : null)
                    : sql.Contains("RetentionCutoffUtc") ? data.RetentionDays : sql.Contains("ReportingTimeZone") ? "UTC" : sql.Contains("SearchSubmission") ? 5
                    : sql.Contains("usp_RecordsInRange") ? 300L : null;
        return Task.FromResult(v is T t ? t : default);
    }

    public override Task<int> ExecuteAsync(string sql, object? args = null, int timeout = 60)
    {
        if (sql.Contains("INSERT INTO app.AccessLog"))
        {
            var a = Args(args);
            _log.Add(new LogRow(_log.Count + 1, DateTime.UtcNow, a.GetValueOrDefault("name") ?? "", a.GetValueOrDefault("action") ?? "", a.GetValueOrDefault("path") ?? "",
                a.GetValueOrDefault("detail"), int.TryParse(a.GetValueOrDefault("records"), out var n) ? n : null, a.GetValueOrDefault("ip")));
        }
        if (sql.Contains("INSERT INTO app.RoleGrant"))
        {
            var a = Args(args);
            if (Grants.Any(g => g.PrincipalSid == a["sid"] && g.Role == a["role"] && g.PrincipalType == a["type"])) return Task.FromResult(0);
            Grants.Add(new GrantRow(Grants.Max(g => g.GrantId) + 1, a["sid"]!, a["name"]!, a["type"]!, a["role"]!, a["by"]!, DateTime.UtcNow));
        }
        if (sql.Contains("MERGE audit.PipelineSetting"))
        {
            var a = Args(args);
            data.Settings[a["name"]!] = new SettingRow(a["name"]!, a["value"], DateTime.UtcNow, a.GetValueOrDefault("by") ?? "");
        }
        if (sql.Contains("UPDATE audit.Source SET RetentionDays"))
        {
            var a = Args(args);
            if (int.TryParse(a.GetValueOrDefault("days"), out var days)) data.SourceDays[a["key"]!] = days; else data.SourceDays.Remove(a["key"]!);
        }
        if (sql.Contains("UPDATE audit.Source SET Enabled = 0")) data.SourcesOn.Remove(Args(args)["key"]!);
        if (sql.Contains("SET Enabled = 1,")) data.SourcesOn.Add(Args(args)["key"]!);
        if (sql.Contains("UPDATE app.Interaction SET Hidden"))
        {
            var a = Args(args);
            var at = data.Interactions.FindIndex(i => i.SourceKey == a["source"] && i.Operation == a["operation"]);
            if (at < 0) return Task.FromResult(0);
            data.Interactions[at] = data.Interactions[at] with { Hidden = a["hidden"] == "True" || a["hidden"] == "true", Edited = true };
        }
        if (sql.Contains("DELETE FROM app.RoleGrant")) Grants.RemoveAll(g => g.GrantId.ToString() == Args(args).GetValueOrDefault("id"));
        if (sql.Contains("MERGE app.SavedSearch") && args is not null)
        {
            var a = JsonSerializer.Deserialize<Dictionary<string, string>>(JsonSerializer.Serialize(args))!;
            data.Saved.RemoveAll(s => s.Name == a["name"]);
            data.Saved.Add(new SavedSearchRow(data.Saved.Count + 1, a["name"], a["query"], DateTime.UtcNow));
        }
        if (sql.Contains("DELETE FROM app.SavedSearch") && args is not null)
        {
            var id = JsonDocument.Parse(JsonSerializer.Serialize(args)).RootElement.GetProperty("id").GetInt32();
            data.Saved.RemoveAll(s => s.SavedSearchId == id);
        }
        return Task.FromResult(1);
    }
}

/// <summary>The search procedure's rules, applied in memory to the sample records: enough to see the pages behave.</summary>
sealed class PreviewSearch(PreviewData data, Db db, IOptions<AppOptions> options) : SearchService(db, options)
{
    static bool Text(string? have, string? want)
    {
        if (want is null) return true;
        if (have is null) return false;
        return want.EndsWith('*') ? have.StartsWith(want[..^1], StringComparison.OrdinalIgnoreCase) : string.Equals(have, want, StringComparison.OrdinalIgnoreCase);
    }

    /// <summary>A place matches with or without its last "/", as the procedure matches it.</summary>
    static bool Place(string? have, string? want) =>
        want is null || want.EndsWith('*') ? Text(have, want) : Text(have?.TrimEnd('/'), want.TrimEnd('/'));

    static bool Refine(AuditRow r, FilterInput f)
    {
        var values = Plain.JsonValues(r.AuditData, f.Field!);
        var v = f.Value ?? "";
        bool Cmp(string x, Func<int, bool> ok)
        {
            if (decimal.TryParse(v, NumberStyles.Number, CultureInfo.InvariantCulture, out var n) && decimal.TryParse(x, NumberStyles.Number, CultureInfo.InvariantCulture, out var m)) return ok(m.CompareTo(n));
            if (DateTimeOffset.TryParse(v, CultureInfo.InvariantCulture, out var dv) && DateTimeOffset.TryParse(x, CultureInfo.InvariantCulture, out var dx)) return ok(dx.CompareTo(dv));
            return false;
        }
        return f.Op switch
        {
            "is" => values.Any(x => string.Equals(x, v, StringComparison.OrdinalIgnoreCase)),
            "isnot" => !values.Any(x => string.Equals(x, v, StringComparison.OrdinalIgnoreCase)),
            "starts" => values.Any(x => x.StartsWith(v, StringComparison.OrdinalIgnoreCase)),
            "contains" => values.Any(x => x.Contains(v, StringComparison.OrdinalIgnoreCase)),
            "has" => values.Any(x => x.Length > 0),
            "empty" => !values.Any(x => x.Length > 0),
            "gt" => values.Any(x => Cmp(x, c => c > 0)),
            "ge" => values.Any(x => Cmp(x, c => c >= 0)),
            "lt" => values.Any(x => Cmp(x, c => c < 0)),
            "le" => values.Any(x => Cmp(x, c => c <= 0)),
            _ => false,
        };
    }

    public override Task<SearchResult> SearchAsync(SearchCriteria c, DateTime fromUtc, DateTime toUtc, int page, int pageSize, bool includeRaw, bool withFacets = false)
    {
        if (c.Keyword is not null) throw new SearchRefusedException("a keyword search runs in the background only.");
        var m = Matching(c, ref fromUtc, toUtc);
        var rows = m.Skip((Math.Max(1, page) - 1) * pageSize).Take(pageSize).ToList();
        List<FacetRow> facets = [];
        if (withFacets)
        {
            var s = m.Take(20000).ToList();
            facets.AddRange(s.GroupBy(r => (r.SourceKey, r.Operation!)).OrderByDescending(g => g.Count()).Take(50).Select(g => new FacetRow("Interaction", g.Key.SourceKey, g.Key.Item2, g.Count(), s.Count, 20000)));
            facets.AddRange(s.Where(r => r.UserId is not null).GroupBy(r => r.UserId!).OrderByDescending(g => g.Count()).Take(10).Select(g => new FacetRow("Person", null, g.Key, g.Count(), s.Count, 20000)));
            facets.AddRange(s.Where(r => r.Location is not null).GroupBy(r => r.Location!).OrderByDescending(g => g.Count()).Take(10).Select(g => new FacetRow("Location", null, g.Key, g.Count(), s.Count, 20000)));
        }
        return Task.FromResult(new SearchResult(rows, Math.Min(m.Count, 10001), 10000, fromUtc, toUtc, facets));
    }

    /// <summary>Like the procedure: the first maxRows rows, and the count taken to one past maxRows.</summary>
    public override async Task<ExportResult> ExportAsync(SearchCriteria c, DateTime fromUtc, DateTime toUtc, int maxRows, bool includeRaw, Func<AuditRow, Task> write, int? timeoutSeconds = null)
    {
        var m = Matching(c, ref fromUtc, toUtc);
        var written = 0;
        foreach (var r in m.Take(maxRows)) { await write(r); written++; }
        return new ExportResult(written, Math.Min(m.Count, maxRows + 1), fromUtc, toUtc);
    }

    List<AuditRow> Matching(SearchCriteria c, ref DateTime fromUtc, DateTime toUtc)
    {
        var cat = data.Catalog;
        var cutoff = DateTime.UtcNow.AddDays(-180);
        if (fromUtc < cutoff) fromUtc = cutoff;
        var from = fromUtc;
        var sources = c.AllSources();
        var users = c.Users();
        var keyword = c.KeywordText();
        return data.Records.Where(r => r.CreatedUtc >= from && r.CreatedUtc < toUtc
                && (sources.Count == 0 || sources.Contains(r.SourceKey))
                && (c.RecordTypes.Count == 0 || c.RecordTypes.Contains(r.RecordType ?? "", StringComparer.OrdinalIgnoreCase))
                && (keyword is null || (r.AuditData ?? "").Contains(keyword, StringComparison.OrdinalIgnoreCase))
                && (c.Category is null || (c.Category == Catalog.OtherCategoryCode ? cat.Find(r.SourceKey, r.Operation) is null : cat.Find(r.SourceKey, r.Operation)?.Category == c.Category))
                && (c.AllOperations() is not { Count: > 0 } ops || ops.Contains(r.Operation!, StringComparer.OrdinalIgnoreCase))
                && Text(r.Operation, c.OperationStart()) && (users.Count == 0 || users.Any(u => Text(r.UserId, u))) && Text(r.ItemName, c.Item) && Place(r.Location, c.Location) && Text(r.ClientIp, c.ClientIp)
                && (c.RecordId is null || r.RecordId == c.RecordId)
                && (c.ObjectContains is null || (r.ObjectId ?? "").Contains(c.ObjectContains, StringComparison.OrdinalIgnoreCase))
                && c.AllFilters().All(f => Refine(r, f)))
            .ToList();
    }

    public override Task<AuditRecordDetail?> GetAsync(string recordId)
    {
        var r = data.Records.FirstOrDefault(x => x.RecordId == recordId);
        return Task.FromResult(r is null ? null : new AuditRecordDetail
        {
            CreatedUtc = r.CreatedUtc, RecordId = r.RecordId, SourceKey = r.SourceKey, RecordType = r.RecordType, Operation = r.Operation, Service = r.Service,
            UserId = r.UserId, UserType = "0", ItemName = r.ItemName, Location = r.Location, ObjectId = r.ObjectId, ClientIp = r.ClientIp,
            ResultStatus = r.ResultStatus, AuditData = r.AuditData, LoadId = 1, LoadedUtc = r.CreatedUtc.AddHours(2),
        });
    }
}
