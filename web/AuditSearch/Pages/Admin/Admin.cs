using AuditSearch.Infrastructure;
using Microsoft.AspNetCore.Mvc;

namespace AuditSearch.Pages.Admin;

/// <summary>An Admin page: refused, and logged as refused, for anyone without the Admin role.</summary>
public abstract class AdminPage : AppPage
{
    protected override bool AdminOnly => true;
    [TempData] public string? Message { get; set; }
    [TempData] public string? Problem { get; set; }
}

public sealed class HealthModel(AdminData admin) : AdminPage
{
    public List<SourceRow> Sources { get; private set; } = [];
    public List<ExclusionRow> Exclusions { get; private set; } = [];
    public List<RunRow> Runs { get; private set; } = [];
    public List<PurgeRow> Purges { get; private set; } = [];
    public List<LoadPaceRow> Pace { get; private set; } = [];
    public List<DatabaseFileRow> Files { get; private set; } = [];
    public PendingLoad? Pending { get; private set; }
    public LoadProgress? Progress { get; private set; }
    public int Searches { get; private set; }
    public string Budget { get; private set; } = "100";
    public int RetentionDays { get; private set; }
    public DateTime? CertificateExpires => Runs.FirstOrDefault()?.CertificateExpiresUtc;

    /// <summary>Parts of the page the database did not answer for in time, by name: the page is shown without them.</summary>
    public List<string> Waiting { get; } = [];
    public bool CountsWaiting { get; private set; }
    /// <summary>False when the database makes readers wait for a merge: the page says how to change it.</summary>
    public bool? SnapshotReads { get; private set; }

    /// <summary>
    /// One part of the page. While a merge writes the record table a read of it can wait until the merge is done;
    /// the page then says which part is missing, in place of failing whole (it did, during a merge's fourth step).
    /// </summary>
    async Task<T> PartAsync<T>(string name, Func<Task<T>> read, T otherwise)
    {
        try { return await read(); }
        catch (Microsoft.Data.SqlClient.SqlException) { Waiting.Add(name); return otherwise; }
        catch (InvalidOperationException) { Waiting.Add(name); return otherwise; }   // the connection pool, when every connection waits
    }

    public async Task OnGetAsync()
    {
        Sources = await admin.SourcesAsync(withCounts: false);
        SnapshotReads = await PartAsync<bool?>("how the database reads during a load", admin.SnapshotReadsAsync, null);
        CountsWaiting = !await PartAsync("the records held, oldest and newest of each source", async () => { await admin.AddCountsAsync(Sources, timeout: 10); return true; }, false);
        Exclusions = await PartAsync("what the last loads left out", admin.LastExclusionsAsync, []);
        Runs = await PartAsync("the pipeline runs", admin.RunsAsync, []);
        Purges = await PartAsync("the purges", admin.PurgesAsync, []);
        Pace = await PartAsync("the pace of the last loads", admin.LoadPaceAsync, []);
        Files = await PartAsync("the database's size", admin.DatabaseFilesAsync, []);
        Pending = await admin.PendingLoadAsync();
        if (Pending is { DownloadedUtc: null } p) Progress = await PartAsync<LoadProgress?>("the download's progress", async () => await admin.LoadProgressAsync(p.RangeStartUtc, p.RangeEndUtc), null);
        Searches = await PartAsync("the day's searches", admin.SearchesLast24hAsync, 0);
        Budget = await admin.SettingAsync("MaxSubmissionsPer24h", "100");
        RetentionDays = await admin.RetentionDaysAsync();
        await Log.WriteAsync(Viewer, AccessLog.Admin, "/Admin/Health", "viewed");
    }
}

public sealed class SourcesModel(AdminData admin) : AdminPage
{
    public static readonly string[] Fields = ["UserId", "Operation", "UserType", "RecordType"];

    public List<SourceRow> Sources { get; private set; } = [];
    public List<RuleRow> Rules { get; private set; } = [];
    public int RetentionDays { get; private set; }
    public string ZoneName { get; private set; } = "UTC";
    public int FirstLoadDays { get; private set; }

    /// <summary>The FirstLoadDays setting as the load reads it: 1 to 180, anything else 0 (the retention boundary).</summary>
    public static int ReadFirstLoadDays(string? value) =>
        int.TryParse(value, System.Globalization.NumberStyles.Integer, System.Globalization.CultureInfo.InvariantCulture, out var d) && d is >= 1 and <= 180 ? d : 0;

    async Task LoadAsync()
    {
        Sources = await admin.SourcesAsync(withCounts: false);
        Rules = await admin.RulesAsync();
        RetentionDays = await admin.RetentionDaysAsync();
        FirstLoadDays = ReadFirstLoadDays(await admin.SettingAsync("FirstLoadDays", "0"));
        ZoneName = await admin.SettingAsync("ReportingTimeZone", "UTC");
    }

    public async Task OnGetAsync()
    {
        await LoadAsync();
        await Log.WriteAsync(Viewer, AccessLog.Admin, "/Admin/Sources", "viewed");
    }

    public async Task<IActionResult> OnPostSourceAsync(string key, bool enabled)
    {
        await LoadAsync();
        var s = Sources.FirstOrDefault(x => x.SourceKey == key);
        if (s is null) { Problem = "No such source."; return RedirectToPage(); }
        /* The log row first: a change that cannot be logged is not made. */
        await Log.WriteAsync(Viewer, AccessLog.Admin, "/Admin/Sources", $"source {key}: Enabled {s.Enabled} -> {enabled}");
        await admin.SetSourceEnabledAsync(key, enabled, Viewer.Name);
        Message = enabled
            ? $"{s.DisplayName} is on. Its next load starts where its data ends, or at the retention boundary if that is later."
            : $"{s.DisplayName} is off. Nothing more is loaded for it; the records already held stay until they age out.";
        return RedirectToPage();
    }

    /// <summary>Whether a source leaves out the records of personal (OneDrive) sites. From its next load; what is held stays.</summary>
    public async Task<IActionResult> OnPostPersonalSitesAsync(string key, bool exclude)
    {
        await LoadAsync();
        var s = Sources.FirstOrDefault(x => x.SourceKey == key);
        if (s is null) { Problem = "No such source."; return RedirectToPage(); }
        await Log.WriteAsync(Viewer, AccessLog.Admin, "/Admin/Sources", $"source {key}: ExcludePersonalSites {s.ExcludePersonalSites} -> {exclude}");
        await admin.SetSourcePersonalSitesAsync(key, exclude, Viewer.Name);
        Message = exclude
            ? $"{s.DisplayName} leaves out personal (OneDrive) sites from its next load. Records already held stay until a database owner runs audit.usp_RemoveLeftOutRecords."
            : $"{s.DisplayName} keeps personal (OneDrive) sites from its next load. It does not go back for the records left out before.";
        return RedirectToPage();
    }

    public async Task<IActionResult> OnPostRetentionAsync(int days)
    {
        if (days is < 1 or > 180) { Problem = "Retention is between 1 and 180 days: Purview itself keeps these records 180 days."; return RedirectToPage(); }
        var before = await admin.RetentionDaysAsync();
        await Log.WriteAsync(Viewer, AccessLog.Admin, "/Admin/Sources", $"RetentionDays {before} -> {days}");
        await admin.SetSettingAsync("RetentionDays", days.ToString(System.Globalization.CultureInfo.InvariantCulture), Viewer.Name);
        Message = days < before
            ? $"Records are now kept {days} days. Older ones stop being shown at once and are deleted by the next run."
            : $"Records are now kept {days} days. Records already deleted do not come back; each source's next load reaches back only as far as its data ends.";
        return RedirectToPage();
    }

    public async Task<IActionResult> OnPostFirstLoadAsync(int days)
    {
        if (days is < 0 or > 180) { Problem = "The first load starts between 0 and 180 days back (0: at the retention boundary)."; return RedirectToPage(); }
        var before = ReadFirstLoadDays(await admin.SettingAsync("FirstLoadDays", "0"));
        await Log.WriteAsync(Viewer, AccessLog.Admin, "/Admin/Sources", $"FirstLoadDays {before} -> {days}");
        await admin.SetSettingAsync("FirstLoadDays", days.ToString(System.Globalization.CultureInfo.InvariantCulture), Viewer.Name);
        Message = days == 0
            ? "A source never loaded now starts at the retention boundary. Sources already loaded carry on from where their data ends."
            : $"A source never loaded now starts {days} days back, or at the retention boundary if that is later. Sources already loaded carry on from where their data ends.";
        return RedirectToPage();
    }

    public async Task<IActionResult> OnPostZoneAsync(string zone)
    {
        zone = (zone ?? "").Trim();
        if (zone.Length == 0 || zone.Length > 64 || ReportingZone.From(zone).Name != zone)
        {
            Problem = "That is not a time zone this server knows. Use a Windows zone name, such as Eastern Standard Time or UTC.";
            return RedirectToPage();
        }
        var before = await admin.SettingAsync("ReportingTimeZone", "UTC");
        await Log.WriteAsync(Viewer, AccessLog.Admin, "/Admin/Sources", $"ReportingTimeZone {before} -> {zone}");
        await admin.SetSettingAsync("ReportingTimeZone", zone, Viewer.Name);
        Message = $"Times are now shown in {zone}. Storage and retention stay in UTC.";
        return RedirectToPage();
    }

    public async Task<IActionResult> OnPostAddRuleAsync(string? source, string field, string value, string? note)
    {
        await LoadAsync();
        value = (value ?? "").Trim();
        source = string.IsNullOrWhiteSpace(source) ? null : source.Trim();
        if (!Fields.Contains(field) || value.Length == 0 || value.Length > 512) { Problem = "A rule needs a field and a value of up to 512 characters."; return RedirectToPage(); }
        if (source is not null && Sources.All(s => s.SourceKey != source)) { Problem = "No such source."; return RedirectToPage(); }
        note = string.IsNullOrWhiteSpace(note) ? null : note.Trim();
        if (note is { Length: > 400 }) note = note[..400];
        await Log.WriteAsync(Viewer, AccessLog.Admin, "/Admin/Sources", $"rule added: {source ?? "all sources"} {field} = {value}");
        await admin.AddRuleAsync(source, field, value, note, Viewer.Name);
        Message = "Rule added. It applies from the next load; records already held stay until they age out.";
        return RedirectToPage();
    }

    public async Task<IActionResult> OnPostRuleAsync(int id, bool enabled, bool delete)
    {
        var rule = (await admin.RulesAsync()).FirstOrDefault(r => r.RuleId == id);
        if (rule is null) { Problem = "That rule is no longer there."; return RedirectToPage(); }
        var what = $"rule {id} ({rule.SourceKey ?? "all sources"} {rule.Field} = {rule.MatchValue})";
        if (delete)
        {
            await Log.WriteAsync(Viewer, AccessLog.Admin, "/Admin/Sources", what + ": deleted");
            await admin.DeleteRuleAsync(id);
            Message = "Rule deleted. Records it would have left out are loaded from the next load on.";
        }
        else
        {
            await Log.WriteAsync(Viewer, AccessLog.Admin, "/Admin/Sources", what + $": Enabled {rule.Enabled} -> {enabled}");
            await admin.SetRuleEnabledAsync(id, enabled, Viewer.Name);
            Message = enabled ? "Rule switched on, from the next load." : "Rule switched off, from the next load.";
        }
        return RedirectToPage();
    }
}

public sealed class AccessModel(AdminData admin, OrgDirectory organization, Microsoft.Extensions.Options.IOptions<AppOptions> options) : AdminPage
{
    public List<GrantRow> Grants { get; private set; } = [];
    public string[] Bootstrap => options.Value.BootstrapAdmins;

    /// <summary>What was typed to find a leader, the people it matched, and the domain they are in.</summary>
    public string Typed { get; private set; } = "";
    public List<DirectoryPerson>? Found { get; private set; }
    public string LeaderDomain { get; private set; } = "";
    /// <summary>The leader chosen, and how many people a grant would reach: shown before anything is granted.</summary>
    public DirectoryPerson? Leader { get; private set; }
    public OrganizationSize? Size { get; private set; }
    public string? LeaderProblem { get; private set; }

    public async Task OnGetAsync()
    {
        Grants = await admin.GrantsAsync();
        await Log.WriteAsync(Viewer, AccessLog.Admin, "/Admin/Access", "viewed");
    }

    public async Task<IActionResult> OnPostGrantAsync(string account, string role, string type)
    {
        /* All users under someone: one role, whatever the form's Role list said. Who it reaches is shown first. */
        if (type == GrantTypes.Org) return await FindLeaderAsync(account);
        if (!Roles.Direct.Contains(role) || type is not (GrantTypes.User or GrantTypes.Group)) { Problem = "Choose a role and what kind of account it is."; return RedirectToPage(); }
        if (string.IsNullOrWhiteSpace(account) || account.Length > 256) { Problem = "Give the account as DOMAIN\\name, or its SID."; return RedirectToPage(); }
        if (AdminData.Resolve(account) is not { } who)
        {
            Problem = $"Windows knows no account named {account.Trim()}. Check the spelling (DOMAIN\\name), or give its SID (S-1-5-21-...).";
            return RedirectToPage();
        }
        await Log.WriteAsync(Viewer, AccessLog.Admin, "/Admin/Access", $"grant {role} to {who.Name} ({who.Sid}, {type})");
        var added = await admin.AddGrantAsync(who.Sid, who.Name, type, role, Viewer.Name);
        Message = added ? $"{who.Name} now holds {role}. It works at their next click." : $"{who.Name} holds {role} already.";
        return RedirectToPage();
    }

    /// <summary>Finds the person whose organization is to be granted. One match is shown with the size of their organization, several to choose from. Grants nothing.</summary>
    async Task<IActionResult> FindLeaderAsync(string? leader)
    {
        Grants = await admin.GrantsAsync();
        Typed = (leader ?? "").Trim();
        if (Typed.Length is < 2 or > 100) { LeaderProblem = "Type at least two letters of the person's name, or their account."; return Page(); }
        await Log.WriteAsync(Viewer, AccessLog.Admin, "/Admin/Access", $"looked for the person to grant all users under: {Typed}");
        try
        {
            (LeaderDomain, Found) = await organization.FindAsync(Typed, Viewer.Name);
            if (Found is [var only]) { Found = null; Leader = only; Size = await organization.SizeAsync(LeaderDomain, only); }
        }
        catch (DirectoryUnavailableException ex) { LeaderProblem = ex.Message; }
        return Page();
    }

    /// <summary>Shows the leader and the size of their organization. Grants nothing.</summary>
    public async Task<IActionResult> OnPostLeaderAsync(string? domain, string? sid)
    {
        Grants = await admin.GrantsAsync();
        LeaderDomain = (domain ?? "").Trim();
        try
        {
            Leader = await organization.PersonAsync(LeaderDomain, sid ?? "");
            if (Leader is null) LeaderProblem = "That person is no longer in the directory. Find them again.";
            else Size = await organization.SizeAsync(LeaderDomain, Leader);
        }
        catch (DirectoryUnavailableException ex) { LeaderProblem = ex.Message; }
        return Page();
    }

    /// <summary>The leader is read from the directory again: only the SID and the domain come from the form. The role is always Researcher.</summary>
    public async Task<IActionResult> OnPostGrantLeaderAsync(string? domain, string? sid)
    {
        domain = (domain ?? "").Trim();
        DirectoryPerson? who;
        try { who = await organization.PersonAsync(domain, sid ?? ""); }
        catch (DirectoryUnavailableException ex) { Problem = ex.Message; return RedirectToPage(); }
        if (who is not { Sid.Length: > 0 }) { Problem = "That person is no longer in the directory. Find them again."; return RedirectToPage(); }
        var name = $"{who.Name} ({(domain.Length > 0 ? domain + "\\" : "")}{who.Account})";
        if (name.Length > 256) name = name[..256];
        await Log.WriteAsync(Viewer, AccessLog.Admin, "/Admin/Access", $"grant {Roles.Researcher} to {name} ({who.Sid}) and everyone who reports to them, directly or not");
        try
        {
            Message = await admin.AddGrantAsync(who.Sid, name, GrantTypes.Org, Roles.Researcher, Viewer.Name)
                ? $"{name} and everyone who reports to them, directly or not, now hold {Roles.Researcher}. It works at their next click."
                : $"{name} and everyone who reports to them hold {Roles.Researcher} already.";
        }
        catch (Microsoft.Data.SqlClient.SqlException ex) when (ex.Number is 547 or 2627)
        {
            /* The table's own rules refused the row: it was made before organizations could be granted. */
            Problem = "Nothing was granted: the database does not take a grant to an organization yet. Run Install-AuditSearch.ps1 again, then grant it here.";
        }
        return RedirectToPage();
    }

    public async Task<IActionResult> OnPostRevokeAsync(int id)
    {
        if (await admin.GrantAsync(id) is not { } g) { Problem = "That grant is no longer there."; return RedirectToPage(); }
        await Log.WriteAsync(Viewer, AccessLog.Admin, "/Admin/Access", $"revoke {g.Role} from {g.PrincipalName} ({g.PrincipalSid}{(g.PrincipalType == GrantTypes.Org ? ", and everyone who reports to them" : "")})");
        await admin.DeleteGrantAsync(id);
        Message = g.PrincipalType == GrantTypes.Org
            ? $"{g.PrincipalName} and everyone who reports to them no longer hold {g.Role}. Anyone among them with no other grant is stopped at their next click."
            : $"{g.PrincipalName} no longer holds {g.Role}. It stops working at their next click.";
        return RedirectToPage();
    }
}

public sealed class LogModel(AdminData admin) : AdminPage
{
    public const int Size = 100;
    public static readonly string[] Actions = [AccessLog.Search, AccessLog.View, AccessLog.Export, AccessLog.Denied, AccessLog.Admin];

    [BindProperty(SupportsGet = true, Name = "User")] public string? Account { get; set; }
    [BindProperty(SupportsGet = true)] public string? Action { get; set; }
    [BindProperty(SupportsGet = true)] public int P { get; set; } = 1;
    public List<LogRow> Rows { get; private set; } = [];

    public async Task OnGetAsync()
    {
        if (P < 1) P = 1;
        Account = string.IsNullOrWhiteSpace(Account) ? null : Account.Trim();
        if (Account is { Length: > 256 }) Account = Account[..256];
        Action = Actions.Contains(Action) ? Action : null;
        /* LIKE's own wildcards in the name are escaped: a name is matched by its start, nothing else. */
        var like = Account?.Replace("[", "[[]").Replace("%", "[%]").Replace("_", "[_]");
        Rows = await admin.LogAsync(like, Action, P, Size);
        await Log.WriteAsync(Viewer, AccessLog.Admin, "/Admin/Log", $"viewed{(Account is null ? "" : $", user {Account}")}{(Action is null ? "" : $", action {Action}")}");
    }
}

/// <summary>Every element of the records' JSON, by source, and the column each has in the source's shredded table.</summary>
public sealed class FieldsModel(AdminData admin, CatalogService catalogs) : AdminPage
{
    /// <summary>The labels the search page shows, so each field reads here as it does there.</summary>
    public Catalog Cat { get; private set; } = Catalog.Empty;

    public List<ShredFieldRow> Fields { get; private set; } = [];
    public List<ShredTableRow> ListsWithoutTable { get; private set; } = [];
    public string MaxColumns { get; private set; } = "400";
    public string MaxTables { get; private set; } = "50";

    public async Task OnGetAsync()
    {
        Fields = await admin.ShredFieldsAsync();
        Cat = await catalogs.GetAsync();
        ListsWithoutTable = await admin.ShredTablesWithoutTableAsync();
        /* The limits as the shredder applies them (audit.ShredLimits), not the raw settings. */
        var (cols, tables) = await admin.ShredLimitsAsync();
        MaxColumns = cols.ToString(System.Globalization.CultureInfo.InvariantCulture);
        MaxTables = tables.ToString(System.Globalization.CultureInfo.InvariantCulture);
        await Log.WriteAsync(Viewer, AccessLog.Admin, "/Admin/Fields", "viewed");
    }
}

/// <summary>
/// The catalog in plain language: what each activity is called and how it reads as a sentence, which values each
/// kind offers to refine by, and what each value and coded value is called. Every change is logged, and marked so a
/// re-run of the installer keeps it.
/// </summary>
public sealed class InteractionsModel(AdminData admin, CatalogService catalogs) : AdminPage
{
    public static readonly string[] Matches = ["exact", "prefix", "contains", "number", "date"];

    [BindProperty(SupportsGet = true)] public string? Source { get; set; }
    [BindProperty(SupportsGet = true)] public string? Show { get; set; }   // all | unconfirmed | uncatalogued | unseen

    public Catalog Cat { get; private set; } = Catalog.Empty;
    public List<(string SourceKey, string DisplayName)> Sources { get; private set; } = [];
    public List<OperationHeld> Held { get; private set; } = [];
    public List<FilterAdminRow> Filters { get; private set; } = [];
    public HashSet<(string, string)> Fields { get; private set; } = [];

    public long RecordsOf(string source, string operation) => Held.Where(h => h.SourceKey == source && h.Operation == operation).Sum(h => h.Records);

    /// <summary>Operations held that the catalog does not name: each reads as Purview's term in words until named here.</summary>
    public List<OperationHeld> Uncatalogued => Held.Where(h => Cat.Find(h.SourceKey, h.Operation) is null && (Source is null || h.SourceKey == Source))
                                                   .OrderByDescending(h => h.Records).ToList();

    /// <summary>A filter whose value no record of its source has had yet: a hypothesis until a load confirms it.</summary>
    public bool Unseen(FilterAdminRow f)
    {
        var p = Plain.Pair(f.Element);
        var e = p is { } x ? $"{x.List}[].{x.Field}" : f.Element;
        return !Fields.Contains((f.SourceKey, e));
    }

    async Task LoadAsync()
    {
        Cat = await catalogs.GetAsync();
        Sources = await admin.SourceNamesAsync();
        Held = await admin.OperationsHeldAsync();
        Filters = await admin.FiltersAdminAsync();
        Fields = (await admin.SearchableFieldsAsync()).Select(f => (f.SourceKey, f.Element)).ToHashSet();
        if (Source is not null && Sources.All(s => s.SourceKey != Source)) Source = null;
    }

    public async Task OnGetAsync()
    {
        await LoadAsync();
        await Log.WriteAsync(Viewer, AccessLog.Admin, "/Admin/Interactions", "viewed");
    }

    static string? Text(string? s, int max) { s = s?.Trim(); return string.IsNullOrEmpty(s) ? null : s.Length <= max ? s : s[..max]; }

    public async Task<IActionResult> OnPostInteractionAsync(string source, string operation, string? category, string? name, string? sentence)
    {
        await LoadAsync();
        category = Text(category, 100); name = Text(name, 200); sentence = Text(sentence, 400); operation = Text(operation, 128) ?? "";
        if (Sources.All(s => s.SourceKey != source) || operation.Length == 0) { Problem = "No such source or activity."; return Back(); }
        if (category is null || name is null) { Problem = "An activity needs a kind and a name."; return Back(); }
        if (sentence is not null && SentenceProblem(sentence) is { } why) { Problem = why; return Back(); }
        var before = Cat.Find(source, operation);
        await Log.WriteAsync(Viewer, AccessLog.Admin, "/Admin/Interactions",
            $"activity {source}/{operation}: \"{before?.Category}\" \"{before?.Name}\" -> \"{category}\" \"{name}\"; sentence \"{sentence}\"");
        await admin.SetInteractionAsync(source, operation, category, name, sentence, Viewer.Name);
        Message = $"{operation} now reads as \"{name}\", under {category}.";
        return Back();
    }

    public async Task<IActionResult> OnPostFilterAsync(string source, string? category, string? label, string? element, string? match, int sortOrder = 100)
    {
        await LoadAsync();
        category = Text(category, 100) ?? ""; label = Text(label, 100); element = Text(element, 1200);
        if (Sources.All(s => s.SourceKey != source)) { Problem = "No such source."; return Back(); }
        if (label is null || element is null || !Matches.Contains(match)) { Problem = "A filter needs a label, the value it reads (its path, as Admin > Fields lists it) and how it matches."; return Back(); }
        await Log.WriteAsync(Viewer, AccessLog.Admin, "/Admin/Interactions", $"filter {source}/{(category == "" ? "every kind" : category)}: \"{label}\" = {element} ({match})");
        await admin.AddFilterAsync(source, category, label, element, match!, Math.Clamp(sortOrder, 0, 10000));
        Message = Unseen(new FilterAdminRow(0, source, category, label, element, match!, 0, true, true, false))
            ? $"\"{label}\" is offered. No {source} record held so far has {element}: it finds nothing until one does."
            : $"\"{label}\" is offered.";
        return Back();
    }

    public async Task<IActionResult> OnPostFilterHiddenAsync(int id, bool hidden)
    {
        await LoadAsync();
        var f = Filters.FirstOrDefault(x => x.FilterId == id);
        if (f is null) { Problem = "No such filter."; return Back(); }
        await Log.WriteAsync(Viewer, AccessLog.Admin, "/Admin/Interactions", $"filter {f.SourceKey}/{f.Category} \"{f.Label}\": {(hidden ? "taken off the form" : "offered again")}");
        await admin.SetFilterHiddenAsync(id, hidden);
        Message = hidden ? $"\"{f.Label}\" is no longer offered." : $"\"{f.Label}\" is offered again.";
        return Back();
    }

    public async Task<IActionResult> OnPostLabelAsync(string? source, string? element, string? label, string? value)
    {
        await LoadAsync();
        source = Text(source, 32) ?? ""; element = Text(element, 1200); label = Text(label, 200); value = Text(value, 200);
        if (source != "" && Sources.All(s => s.SourceKey != source)) { Problem = "No such source."; return Back(); }
        if (element is null || label is null) { Problem = "A label needs the value's path and the words to show."; return Back(); }
        if (value is null)
        {
            await Log.WriteAsync(Viewer, AccessLog.Admin, "/Admin/Interactions", $"label {(source == "" ? "every source" : source)} {element} -> \"{label}\"");
            await admin.SetLabelAsync(source, element, label);
            Message = $"{element} now reads as \"{label}\".";
        }
        else
        {
            await Log.WriteAsync(Viewer, AccessLog.Admin, "/Admin/Interactions", $"value label {(source == "" ? "every source" : source)} {element} = {value} -> \"{label}\"");
            await admin.SetValueLabelAsync(source, element, value, label);
            Message = $"{element} {value} now reads as \"{label}\".";
        }
        return Back();
    }

    /// <summary>A sentence may name {User}, {Item}, {Location} and {field:path}, and nothing else in braces.</summary>
    public static string? SentenceProblem(string sentence)
    {
        var i = 0;
        while ((i = sentence.IndexOf('{', i)) >= 0)
        {
            var close = sentence.IndexOf('}', i);
            if (close < 0) return "A sentence has a { with no } after it.";
            var name = sentence[(i + 1)..close];
            if (name is not ("User" or "Item" or "Location") && !(name.StartsWith("field:", StringComparison.Ordinal) && name.Length > 6))
                return $"{{{name}}} is not something a sentence can name. Use {{User}}, {{Item}}, {{Location}} or {{field:path}}.";
            i = close + 1;
        }
        return null;
    }

    IActionResult Back() => RedirectToPage(new { Source, Show });
}
