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
    public PendingLoad? Pending { get; private set; }
    public int Searches { get; private set; }
    public string Budget { get; private set; } = "100";
    public int RetentionDays { get; private set; }
    public DateTime? CertificateExpires => Runs.FirstOrDefault()?.CertificateExpiresUtc;

    public async Task OnGetAsync()
    {
        Sources = await admin.SourcesAsync(withCounts: true);
        Exclusions = await admin.LastExclusionsAsync();
        Runs = await admin.RunsAsync();
        Purges = await admin.PurgesAsync();
        Pending = await admin.PendingLoadAsync();
        Searches = await admin.SearchesLast24hAsync();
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

    async Task LoadAsync()
    {
        Sources = await admin.SourcesAsync(withCounts: false);
        Rules = await admin.RulesAsync();
        RetentionDays = await admin.RetentionDaysAsync();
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

public sealed class AccessModel(AdminData admin, Microsoft.Extensions.Options.IOptions<AppOptions> options) : AdminPage
{
    public List<GrantRow> Grants { get; private set; } = [];
    public string[] Bootstrap => options.Value.BootstrapAdmins;

    public async Task OnGetAsync()
    {
        Grants = await admin.GrantsAsync();
        await Log.WriteAsync(Viewer, AccessLog.Admin, "/Admin/Access", "viewed");
    }

    public async Task<IActionResult> OnPostGrantAsync(string account, string role, string type)
    {
        if (!Roles.All.Contains(role) || type is not ("User" or "Group")) { Problem = "Choose a role and whether the account is a person or a group."; return RedirectToPage(); }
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

    public async Task<IActionResult> OnPostRevokeAsync(int id)
    {
        if (await admin.GrantAsync(id) is not { } g) { Problem = "That grant is no longer there."; return RedirectToPage(); }
        await Log.WriteAsync(Viewer, AccessLog.Admin, "/Admin/Access", $"revoke {g.Role} from {g.PrincipalName} ({g.PrincipalSid})");
        await admin.DeleteGrantAsync(id);
        Message = $"{g.PrincipalName} no longer holds {g.Role}. It stops working at their next click.";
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
public sealed class FieldsModel(AdminData admin) : AdminPage
{
    public List<ShredFieldRow> Fields { get; private set; } = [];
    public List<ShredTableRow> ListsWithoutTable { get; private set; } = [];
    public string MaxColumns { get; private set; } = "400";
    public string MaxTables { get; private set; } = "50";

    public async Task OnGetAsync()
    {
        Fields = await admin.ShredFieldsAsync();
        ListsWithoutTable = await admin.ShredTablesWithoutTableAsync();
        MaxColumns = await admin.SettingAsync("MaxShredColumns", "400");
        MaxTables = await admin.SettingAsync("MaxShredTables", "50");
        await Log.WriteAsync(Viewer, AccessLog.Admin, "/Admin/Fields", "viewed");
    }
}
