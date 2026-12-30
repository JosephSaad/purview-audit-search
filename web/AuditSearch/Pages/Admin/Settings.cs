using System.Globalization;
using AuditSearch.Infrastructure;
using Microsoft.AspNetCore.Mvc;

namespace AuditSearch.Pages.Admin;

/// <summary>How a setting is typed, checked and stored.</summary>
public enum SettingKind
{
    /// <summary>A whole number between Min and Max.</summary>
    Whole,
    /// <summary>A number between Min and Max that may have a decimal part.</summary>
    Number,
    /// <summary>The word Auto (also empty or 0: the load chooses), or a whole number between Min and Max.</summary>
    AutoOrWhole,
    /// <summary>On or off, stored as 1 or 0.</summary>
    OnOff,
    /// <summary>One of Choices.</summary>
    Choice,
    /// <summary>Free text, checked by Check where the entry has one. Empty: not set.</summary>
    Text,
    /// <summary>A web address that works as a password: shown only as its host once set, and never written to the access log.</summary>
    SecretUrl,
    /// <summary>Shown, and never changed here: a setting that only an administrator of the job server may make.</summary>
    ServerOnly,
}

/// <summary>
/// One setting of audit.PipelineSetting that Admin > Settings offers. To add one, add an entry to
/// <see cref="LoadSettings.All"/>; to rename one, change its Name there. Nothing else names a setting.
/// </summary>
/// <param name="Name">The row's Name in audit.PipelineSetting, as the scripts read it.</param>
/// <param name="Group">The heading it is listed under.</param>
/// <param name="Label">What the page calls it.</param>
/// <param name="Help">What it does, in plain words, and what its special values mean.</param>
/// <param name="Default">What the scripts use when the row is missing, as it would be stored.</param>
/// <param name="Min">The least the scripts take (numbers).</param>
/// <param name="Max">The most the scripts take (numbers).</param>
/// <param name="Unit">What the number counts: "hours", "records".</param>
/// <param name="Choices">The values of a Choice, each with the words shown for it.</param>
/// <param name="Check">For Text: what is wrong with a value, or null.</param>
/// <param name="Effect">When a change takes effect, where it is not "from the next run".</param>
public sealed record SettingDef(string Name, string Group, string Label, string Help, SettingKind Kind, string Default,
    double Min = 0, double Max = 0, string? Unit = null, (string Value, string Text)[]? Choices = null, Func<string, string?>? Check = null, string? Effect = null)
{
    /// <summary>The row's width: audit.PipelineSetting.Value is NVARCHAR(400).</summary>
    public const int MaxLength = 400;

    public bool IsNumber => Kind is SettingKind.Whole or SettingKind.Number or SettingKind.AutoOrWhole;

    /// <summary>"1 to 200", "Auto, or 10,000 to 5,000,000".</summary>
    public string Range => Kind switch
    {
        SettingKind.Whole or SettingKind.Number => $"{Show(Min)} to {Show(Max)}",
        SettingKind.AutoOrWhole => $"Auto, or {Show(Min)} to {Show(Max)}",
        _ => "",
    };

    static string Show(double n) => n.ToString("#,0.##", CultureInfo.InvariantCulture);

    /// <summary>A stored value as the page shows it: a number with its grouping, On or Off, a choice in its words.</summary>
    public string Display(string? stored)
    {
        stored = stored?.Trim() ?? "";
        return Kind switch
        {
            SettingKind.OnOff => stored == "1" ? "On" : stored == "0" ? "Off" : stored,
            SettingKind.Choice => Choices?.FirstOrDefault(c => string.Equals(c.Value, stored, StringComparison.OrdinalIgnoreCase)).Text ?? stored,
            SettingKind.AutoOrWhole when IsAuto(stored) => "Auto",
            _ when IsNumber && double.TryParse(stored, NumberStyles.Float | NumberStyles.AllowThousands, CultureInfo.InvariantCulture, out var n) => Show(n),
            _ => stored,
        };
    }

    /// <summary>Left to the load to choose, as the pipeline reads it: empty, the word Auto, or a number of 0 or less.</summary>
    public static bool IsAuto(string? value)
    {
        var v = (value ?? "").Trim();
        return v.Length == 0 || v.Equals("auto", StringComparison.OrdinalIgnoreCase)
            || (double.TryParse(v, NumberStyles.Float, CultureInfo.InvariantCulture, out var n) && n <= 0);
    }

    /// <summary>
    /// What was typed, as it is stored, or what is wrong with it. The same limits as the scripts': a value they
    /// would bring inside their range or ignore is refused here, with the range.
    /// </summary>
    public (string? Value, string? Problem) Read(string? typed)
    {
        var v = (typed ?? "").Trim();
        if (v.Length > MaxLength) return (null, $"{Label} takes up to {MaxLength} characters.");
        switch (Kind)
        {
            case SettingKind.AutoOrWhole when IsAuto(v) && !v.StartsWith('-'):
                return ("Auto", null);
            case SettingKind.Whole or SettingKind.AutoOrWhole:
                /* 1000000 or 1,000,000. A comma anywhere else is not read as grouping: "1,5" is refused, not taken as 15. */
                if (!System.Text.RegularExpressions.Regex.IsMatch(v, @"^(\d{1,15}|\d{1,3}(,\d{3}){1,4})$") || !long.TryParse(v, NumberStyles.AllowThousands, CultureInfo.InvariantCulture, out var whole))
                    return (null, $"{Label} is a whole number{(Kind == SettingKind.AutoOrWhole ? ", or the word Auto" : "")}: {Range}.");
                if (whole < Min || whole > Max) return (null, $"{Label} is {Range}{(Unit is null ? "" : " " + Unit)}: {whole.ToString("N0", CultureInfo.InvariantCulture)} is outside that.");
                return (whole.ToString(CultureInfo.InvariantCulture), null);
            case SettingKind.Number:
                /* No grouping here: "2,5" would read as 25. */
                if (!double.TryParse(v, NumberStyles.AllowDecimalPoint, CultureInfo.InvariantCulture, out var n) || double.IsNaN(n) || double.IsInfinity(n))
                    return (null, $"{Label} is a number: {Range}. Write a decimal part with a point (2.5).");
                if (n < Min || n > Max) return (null, $"{Label} is {Range}{(Unit is null ? "" : " " + Unit)}: {Show(n)} is outside that.");
                var kept = n.ToString("0.###", CultureInfo.InvariantCulture);
                /* 0 turns most of these off or takes a limit away: a number too small to be kept must not become it. */
                if (n != 0 && kept == "0") return (null, $"{Label} takes up to three decimals: {v} would be kept as 0. Type 0 if that is what you mean.");
                return (kept, null);
            case SettingKind.OnOff:
                return v is "1" or "0" ? (v, null) : (null, $"{Label} is On or Off.");
            case SettingKind.Choice:
                var choice = Choices?.FirstOrDefault(c => string.Equals(c.Value, v, StringComparison.OrdinalIgnoreCase)).Value;
                return choice is null ? (null, $"{Label} is one of: {string.Join(", ", (Choices ?? []).Select(c => c.Text))}.") : (choice, null);
            case SettingKind.SecretUrl:
                if (v.Length == 0) return ("", null);
                /* https only: over http the address, which is a password, and the alert travel in the clear. */
                return Uri.TryCreate(v, UriKind.Absolute, out var u) && u.Scheme == "https" && u.Host.Length > 0
                    ? (v, null) : (null, $"{Label} is a whole web address starting with https://.");
            case SettingKind.ServerOnly:
                return (null, $"{Label} is set on the job server only, not here.");
            default:
                if (v.Length > 0 && Check?.Invoke(v) is { } why) return (null, why);
                return (v, null);
        }
    }

    /// <summary>
    /// Whether a stored value is one the scripts use as written. A missing row is: the default applies. A number
    /// with thousands separators is not: typed here it is stored without them, but SQL Server, which reads the
    /// stored text for the load, does not take "1,500,000" as a number and the default is used in its place.
    /// </summary>
    public bool Valid(string? stored) => stored is null || Kind == SettingKind.ServerOnly || (Kind is SettingKind.Text or SettingKind.SecretUrl && stored.Trim().Length == 0)
        || (Read(stored).Problem is null && !(IsNumber && stored.Contains(',')));

    /// <summary>A secret's host, which is all the page shows of it: "contoso.webhook.office.com".</summary>
    public static string HostOf(string? url) => Uri.TryCreate(url?.Trim(), UriKind.Absolute, out var u) ? u.Host : "";
}

/// <summary>
/// The settings Admin > Settings offers: the load's, then the alerts'. Each range and default is the one the script
/// that reads the setting holds it to; the comment beside an entry says where that is.
/// </summary>
public static class LoadSettings
{
    public const string Load = "Load", Lookback = "Reading back for late records", Alerts = "Alerts";

    static string? Host(string v) =>
        v.Length <= 253 && Uri.CheckHostName(v) != UriHostNameType.Unknown ? null : "The mail server is a host name or an address, such as smtp.contoso.com, with no https:// and no port.";

    static bool Address(string a) => a.Length is >= 3 and <= 254 && a.IndexOf('@') is > 0 and var at && at == a.LastIndexOf('@') && at < a.Length - 1 && !a.Any(char.IsWhiteSpace);

    static string? From(string v) => Address(v) ? null : "The sender is one mail address, such as auditsearch@contoso.com.";

    static string? To(string v)
    {
        var all = v.Split([';', ','], StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries);
        return all.Length > 0 && all.All(Address) ? null : "The recipients are mail addresses, separated by semicolons: ops@contoso.com; dba@contoso.com.";
    }

    public static readonly IReadOnlyList<SettingDef> All =
    [
        /* Invoke-AuditSearchPipeline.ps1 (Get-PipelineNumber) and the load's own parameter: 1 to 200, 100. */
        new("MaxSubmissionsPer24h", Load, "Audit searches a day",
            "The most audit searches the load sends Microsoft in any 24 hours, shared between the sources. Microsoft allows about 200 for the whole tenant, shared with every other tool that searches the audit log, so leave room for them. More searches let a busy day be cut into smaller pieces, which Microsoft answers faster.",
            SettingKind.Whole, "100", 1, 200, "searches"),
        /* Invoke-AuditSearchPipeline.ps1: not set, empty, 0 or Auto leaves it to the load; a number is held to 10,000 to 5,000,000 (the load's -TargetRecordsPerWindow). */
        new("RecordsPerSearch", Load, "Records per search",
            "How many records one audit search is sized to bring. Auto lets the load choose for each load, from what the source brought before and the searches left today. Microsoft answers one very large search slowly, so a number over 1,000,000 is rarely right; a small number uses up the day's searches sooner.",
            SettingKind.AutoOrWhole, "Auto", 10_000, 5_000_000, "records"),
        /* Invoke-AuditSearchPipeline.ps1 (Get-PipelineNumber) and the load's -MaxRunHours: 0 to 168, 5; 0 is no limit. */
        new("MaxRunHours", Load, "Maximum run hours",
            "How long one run may go on loading. When the time is up, the run finishes the load in hand and leaves the other sources to the next run, which carries on from where each ends. 0 sets no limit. Keep it under the time between two scheduled runs.",
            SettingKind.Number, "5", 0, 168, "hours"),
        /* Invoke-AuditSearchLoad.ps1 (Get-SourceNeed): SettingInt, 0 is an even share, anything else by need; 1. */
        new("SearchShareByNeed", Load, "Share the day's searches by need",
            "On: a source that brings more records gets more of the day's audit searches. Off: every source that is switched on gets an even share.",
            SettingKind.OnOff, "1"),
        /* Invoke-AuditSearchLoad.ps1 (Test-ProbeFirst -MinHours): SettingInt, 24; 0 turns it off. No upper limit in the script; a year of hours here. */
        new("ProbeFirstHours", Load, "Send the newest two searches first, for a load this long",
            "For a long load that reaches the present, such as the first day back after a holiday, the load sends the two newest searches first and sizes the rest from what they find. This is the length of load, in hours, from which it does so. It also takes a load of five searches or more, and a source with under 14 days of loads or one that was busier in the weeks before them. A load that is resumed does not do it. 0 turns it off.",
            SettingKind.Whole, "24", 0, 8760, "hours"),
        /* Invoke-AuditSearchLoad.ps1: SettingInt, 0 is off, anything else on; 1. */
        new("MergeDuringDownload", Load, "Merge while the download runs",
            "On: records are merged into the record table in rounds while the rest still downloads, so the merge keeps up with the download. Off: everything is merged when the download ends.",
            SettingKind.OnOff, "1"),
        /* Invoke-AuditSearchLoad.ps1: SettingInt, 0 is off, anything else on; 1. */
        new("StaggerDownloads", Load, "Finish the searches furthest along first when downloading",
            "On: when more searches are downloading than there are download streams, the streams go first to the searches furthest along, so searches finish one after another and can be merged while the rest download. Off: the streams are shared evenly.",
            SettingKind.OnOff, "1"),

        /* Invoke-AuditSearchPipeline.ps1 (Get-PipelineNumber) and the load's -LookbackHours: 0 to 168, 24. */
        new("LookbackHours", Lookback, "Hours read back at every load",
            "Purview can deliver a record hours after the event, so every load searches the last hours again and adds what arrived late. Records already held are never stored twice. A larger number catches later arrivals and costs more searching.",
            SettingKind.Whole, "24", 0, 168, "hours"),
        /* Invoke-AuditSearchLoad.ps1 (Get-BusySetting): 0 to 168, else 6. */
        new("BusyLookbackHours", Lookback, "Hours read back for a busy source",
            "A busy source reads back this many hours in place of the number above, when this is shorter: reading a day of millions of records again at every run costs most of the load. \"Busy\" is set on the next line.",
            SettingKind.Whole, "6", 0, 168, "hours"),
        /* Invoke-AuditSearchLoad.ps1 (Get-BusySetting): 0 or more, else 1,000,000; 0 turns it off. Read with audit.SettingInt, so no more than a whole number holds. */
        new("BusyRecordsPerDay", Lookback, "Records a day that make a source busy",
            "A source whose last load averaged this many records a day or more is busy, and reads back the shorter hours. 0 turns that off: every source then reads back the full hours.",
            SettingKind.Whole, "1000000", 0, 2_000_000_000, "records"),
        /* Invoke-AuditSearchLoad.ps1 (Get-AdaptiveSetting): on only when 1; 0. */
        new("AdaptiveLookback", Lookback, "Size the read-back from how late records really arrive",
            "On: once a busy source has been measured on 7 of the last 14 days, its loads read back only as far as records have really arrived late, plus the margin below. The first load of each day (UTC) still reads the full hours. A record that arrives later than any seen in those two weeks may be missed until that full read, or altogether if it is by then older than the full hours. Off: every load reads back the full hours.",
            SettingKind.OnOff, "0"),
        /* Invoke-AuditSearchLoad.ps1 (Get-AdaptiveSetting): 1 to 168, else 2. */
        new("AdaptiveLookbackFloorHours", Lookback, "Least hours read back when sized",
            "With the sizing above on, a load never reads back fewer hours than this, however promptly the records have been arriving.",
            SettingKind.Whole, "2", 1, 168, "hours"),
        /* Invoke-AuditSearchLoad.ps1 (Get-AdaptiveSetting): 0 to 24, else 1. */
        new("AdaptiveLookbackMarginHours", Lookback, "Hours added to the latest arrival seen",
            "With the sizing above on, the read-back is the latest arrival measured in the last two weeks plus this many hours, for safety.",
            SettingKind.Whole, "1", 0, 24, "hours"),

        /* Invoke-AuditSearchPipeline.ps1 (ConvertTo-AlertSetting): an absolute https address, else not set. */
        new("AlertWebhookUrl", Alerts, "Teams or chat webhook address",
            "Where alerts are posted: the address of an incoming webhook, or of a Teams workflow that posts to a channel. Anyone who has the address can post there, so it is shown here only as its host once saved, and its value is never written to the access log. Alerts are sent when a run fails, a source falls behind, or a database file or its disk is nearly full. What leaves this network, here and by mail: the names of the SQL Server and the database, the run's number, the step that failed and the first 1,500 characters of its error, the names of sources, database files and disks, and their figures. In the error, ids, certificate thumbprints, mail and network addresses, account names and file paths are replaced by a word such as (id); a name of another kind can still be in it. The run's log on the job server keeps it whole.",
            SettingKind.SecretUrl, "", Effect: "At the end of the next run."),
        /* ConvertTo-AlertSetting: card when the value is card, else text. */
        new("AlertWebhookFormat", Alerts, "What the webhook is sent",
            "Plain text suits an incoming webhook and most chat tools. A card suits a Teams workflow that expects an adaptive card.",
            SettingKind.Choice, "text", Choices: [("text", "Plain text"), ("card", "A card (Teams workflow)")], Effect: "At the end of the next run."),
        /* ConvertTo-AlertSetting: text; mail is sent when the server, the sender and at least one recipient are set. */
        new("AlertSmtpServer", Alerts, "Mail server",
            "The mail (SMTP) server that sends alerts, by name. Mail is sent only when the server, the sender and at least one recipient are all filled in.",
            SettingKind.Text, "", Check: Host, Effect: "At the end of the next run."),
        /* ConvertTo-AlertSetting: 1 to 65535, 25. */
        new("AlertSmtpPort", Alerts, "Mail server port",
            "The port the mail server listens on: 25 for most relays inside a network, 587 where the server asks for sign-in.",
            SettingKind.Whole, "25", 1, 65535, Effect: "At the end of the next run."),
        new("AlertSmtpFrom", Alerts, "Mail sender",
            "The address alerts are sent from. The mail server must accept it.",
            SettingKind.Text, "", Check: From, Effect: "At the end of the next run."),
        /* ConvertTo-AlertSetting: split on ; and , */
        new("AlertSmtpTo", Alerts, "Mail recipients",
            "Who gets the alerts: one or more addresses, separated by semicolons.",
            SettingKind.Text, "", Check: To, Effect: "At the end of the next run."),
        /* ConvertTo-AlertSetting: on only when 1. */
        new("AlertSmtpTls", Alerts, "Encrypt the mail connection (TLS)",
            "On: the connection to the mail server is encrypted, which a server on port 587 requires. Off: it is not, as most relays on port 25 inside a network expect.",
            SettingKind.OnOff, "0", Effect: "At the end of the next run."),
        /* ConvertTo-AlertSetting: used only when it equals AlertSmtpServer and AlertSmtpTls is 1. Written by
           tools\Install-AuditSearchJobServer.ps1 alone: changed here, whoever may open this page could have the
           job's account sign in to a server of their own. */
        new("AlertSmtpSignInServer", Alerts, "Mail server the job's account signs in to",
            "The run signs in to a mail server, as the Windows account the scheduled task runs under, only when this names the same server as Mail server above and the connection is encrypted. In every other case it sends without signing in, which a relay that trusts the job server allows. It cannot be changed here: an administrator of the job server sets it there, with tools\\Install-AuditSearchJobServer.ps1 -AlertMailSignInServer.",
            SettingKind.ServerOnly, ""),
        /* ConvertTo-AlertSetting: 0 to 8760, 48; 0 is not checked. */
        new("AlertBehindHours", Alerts, "Alert when a source is this many hours behind",
            "A source is behind when the end of its last merged load is more than this many hours ago. 0 turns this alert off. A source just switched on, with nothing loaded yet, is not behind.",
            SettingKind.Number, "48", 0, 8760, "hours", Effect: "At the end of the next run."),
        /* ConvertTo-AlertSetting: 0 to 100, 90; 0 is not checked. */
        new("AlertFileFullPercent", Alerts, "Alert when a database file that cannot grow is this full",
            "For a data or log file that cannot grow further (growth is off, or it is at its size limit): alert when this percent of it is in use. 0 turns this alert off.",
            SettingKind.Number, "90", 0, 100, "percent", Effect: "At the end of the next run."),
        /* ConvertTo-AlertSetting: 0 to 100,000, 10; 0 is not checked. */
        new("AlertDiskFreeGB", Alerts, "Alert when a database disk has under this many GB free",
            "For a file that can still grow, up to a size limit or without one: alert when the disk it is on has less than this free. 0 turns this alert off. The job's account needs the right to see the server's disks; the run's log says when it does not.",
            SettingKind.Number, "10", 0, 100_000, "GB", Effect: "At the end of the next run."),
        /* ConvertTo-AlertSetting: 0 to 8760, 24. */
        new("AlertRepeatHours", Alerts, "Hours before the same alert is sent again",
            "A problem that stays is not sent at every run: it is sent again only after this many hours. When it goes away and comes back, it is sent at once.",
            SettingKind.Number, "24", 0, 8760, "hours", Effect: "At the end of the next run."),
    ];

    public static SettingDef? Find(string? name) => All.FirstOrDefault(d => string.Equals(d.Name, name, StringComparison.Ordinal));
}

/// <summary>
/// The load's settings and the alerts', one row each in audit.PipelineSetting, with what each does and the values
/// the scripts take. A change is checked by the same limits as the scripts hold, logged with the old and new value
/// (a secret only as changed), and read by the scripts at their next run.
/// </summary>
public sealed class SettingsModel(AdminData admin) : AdminPage
{
    public Dictionary<string, SettingRow> Rows { get; private set; } = [];

    public SettingRow? RowOf(SettingDef d) => Rows.GetValueOrDefault(d.Name);

    /// <summary>Whether the job's account signs in to the mail server as things are set, by the rule the pipeline holds it to.</summary>
    public static string SignInState(string? named, IReadOnlyDictionary<string, SettingRow> rows)
    {
        named = named?.Trim() ?? "";
        if (named.Length == 0 || named.Equals("none", StringComparison.OrdinalIgnoreCase)) return "Off: mail is sent without signing in.";
        var server = rows.GetValueOrDefault("AlertSmtpServer")?.Value?.Trim() ?? "";
        if (!named.Equals(server, StringComparison.OrdinalIgnoreCase)) return $"Set for {named}, which is not the mail server above: mail is sent without signing in.";
        return rows.GetValueOrDefault("AlertSmtpTls")?.Value?.Trim() == "1" ? $"On, for {named}." : $"Set for {named}, but the connection is not encrypted: mail is sent without signing in.";
    }

    public async Task OnGetAsync()
    {
        Rows = (await admin.SettingsAsync(LoadSettings.All.Select(d => d.Name))).ToDictionary(r => r.Name, StringComparer.Ordinal);
        await Log.WriteAsync(Viewer, AccessLog.Admin, "/Admin/Settings", "viewed");
    }

    public async Task<IActionResult> OnPostSaveAsync(string? name, string? value, bool remove = false)
    {
        if (LoadSettings.Find(name) is not { } d) { Problem = "No such setting."; return RedirectToPage(); }
        if (d.Kind == SettingKind.ServerOnly) { Problem = $"Not changed. {d.Read(value).Problem}"; return RedirectToPage(); }
        var secret = d.Kind == SettingKind.SecretUrl;
        if (secret && !remove && string.IsNullOrWhiteSpace(value)) { Problem = $"{d.Label}: paste the new address, or use Remove to stop using it."; return RedirectToPage(); }
        var (stored, problem) = d.Read(remove ? "" : value);
        if (problem is not null || stored is null) { Problem = $"Not changed. {problem}"; return RedirectToPage(); }
        var before = (await admin.SettingsAsync([d.Name])).FirstOrDefault()?.Value;
        if (string.Equals(before ?? (secret ? "" : null), stored, StringComparison.Ordinal))
        {
            Message = $"{d.Label} is {(secret ? (stored.Length == 0 ? "not set" : "that address") : d.Display(stored))} already.";
            return RedirectToPage();
        }
        /* The log row first: a change that cannot be logged is not made. A secret's value is in neither. */
        await Log.WriteAsync(Viewer, AccessLog.Admin, "/Admin/Settings", secret
            ? $"setting {d.Name}: {(stored.Length == 0 ? "removed" : string.IsNullOrEmpty(before) ? "set" : "changed")} (its value is not logged)"
            : $"setting {d.Name}: {before ?? $"(not set: {d.Default})"} -> {stored}");
        await admin.SetSettingAsync(d.Name, stored, Viewer.Name);
        var when = d.Effect is null ? "It takes effect at the next run; a run under way keeps the value it started with." : $"It takes effect {char.ToLowerInvariant(d.Effect[0])}{d.Effect[1..]}";
        Message = secret ? (stored.Length == 0 ? $"{d.Label} is removed. {when}" : $"{d.Label} is saved, at {SettingDef.HostOf(stored)}. {when}")
            : stored.Length == 0 ? $"{d.Label} is cleared. {when}"
            : $"{d.Label} is now {d.Display(stored)}. {when}";
        return RedirectToPage();
    }
}
