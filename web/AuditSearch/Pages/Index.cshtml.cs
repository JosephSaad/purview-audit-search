using System.Globalization;
using System.Text;
using AuditSearch.Infrastructure;
using Microsoft.AspNetCore.Mvc;
using Microsoft.Data.SqlClient;
using Microsoft.Extensions.Options;

namespace AuditSearch.Pages;

/// <summary>The search form, its results as sentences, the counts that narrow it, saved searches, and the CSV export of the same search.</summary>
public sealed class IndexModel(SearchService search, AdminData admin, CatalogService catalogs, ExportJobs jobs, IOptions<AppOptions> options) : AppPage
{
    /// <summary>The filters, from the query string, so a search is a link that can be kept.</summary>
    [BindProperty(SupportsGet = true, Name = "")] public SearchCriteria Q { get; set; } = new();
    [BindProperty(SupportsGet = true)] public int P { get; set; } = 1;
    /// <summary>run=1 in the query string: the form was submitted. Read as text: "1" does not bind to a bool.</summary>
    [BindProperty(SupportsGet = true, Name = "run")] public string? RunFlag { get; set; }
    public bool Run => RunFlag is "1" or "true" or "True";
    [BindProperty(SupportsGet = true, Name = "raw")] public bool Raw { get; set; }
    /// <summary>Run the search on the page even though it reads very many records: the person chose to wait.</summary>
    [BindProperty(SupportsGet = true, Name = "wait")] public bool Wait { get; set; }
    /// <summary>Set when the search was not run because it would read this many records; the page offers the background.</summary>
    public long? HeavyRecords { get; private set; }

    /// <summary>
    /// A search that has to read every record of its time range: text anywhere in the address or a refine row, with
    /// no person, item, site, IP address or record id to narrow it by an index first.
    /// </summary>
    public static bool ReadsEveryRecord(SearchCriteria q)
    {
        static bool Has(string? s) => !string.IsNullOrWhiteSpace(s);
        var scans = Has(q.ObjectContains) || Has(q.Environment) || (Has(q.Field) && Has(q.FieldValue)) || q.F.Any(f => Has(f.Field) && Has(f.Value));
        return scans && !Has(q.User) && !Has(q.Item) && !Has(q.Location) && !Has(q.ClientIp) && !Has(q.RecordId);
    }

    public Catalog Cat { get; private set; } = Catalog.Empty;
    public List<(string SourceKey, string DisplayName)> Sources { get; private set; } = [];
    public SearchResult? Result { get; private set; }
    /// <summary>The first and last record held for each service.</summary>
    public List<(string SourceKey, DateTime OldestUtc, DateTime NewestUtc)> Held { get; private set; } = [];
    /// <summary>The time range the search ran over, as UTC.</summary>
    public (DateTime FromUtc, DateTime ToUtc)? Asked { get; private set; }

    /// <summary>
    /// What the search could not look at: for each service searched, the part of the time range it holds no record
    /// for. A load that is behind holds nothing recent, and "0 records" would then read as "nothing happened".
    /// </summary>
    public List<string> CoverageNotes() => Asked is { } a ? CoverageNotes(Held, Q.Source, a.FromUtc, a.ToUtc, SourceName, Zone) : [];

    public static List<string> CoverageNotes(List<(string SourceKey, DateTime OldestUtc, DateTime NewestUtc)> held, string? source,
        DateTime fromUtc, DateTime toUtc, Func<string, string> name, ReportingZone zone)
    {
        var notes = new List<string>();
        var slack = TimeSpan.FromHours(1);
        string T(DateTime utc) => zone.ToLocal(utc).ToString("yyyy-MM-dd HH:mm", CultureInfo.InvariantCulture);
        foreach (var h in held.Where(h => source is null || h.SourceKey == source))
        {
            var early = fromUtc < h.OldestUtc - slack;
            var late = toUtc > h.NewestUtc + slack;
            if (!early && !late) continue;
            var who = name(h.SourceKey);
            if (toUtc <= h.OldestUtc || fromUtc >= h.NewestUtc)
                notes.Add($"{who}: nothing is held for this time range. Its records here run from {T(h.OldestUtc)} to {T(h.NewestUtc)}.");
            else
                notes.Add($"{who}: only {T(early ? h.OldestUtc : fromUtc)} to {T(late ? h.NewestUtc : toUtc)} of this time range is held. "
                          + (late ? $"Nothing after {T(h.NewestUtc)} is loaded yet." : $"Nothing before {T(h.OldestUtc)} is held."));
        }
        if (source is not null && held.Count > 0 && held.All(h => h.SourceKey != source))
            notes.Add($"{name(source)}: no record is held yet.");
        return notes;
    }
    /// <summary>The values with a column, by source: what a refine row can name.</summary>
    public List<(string SourceKey, string Element)> Fields { get; private set; } = [];
    public List<SavedSearchRow> Saved { get; private set; } = [];
    public string? Error { get; private set; }
    /// <summary>The search hit the page's time limit: the page offers to run it in the background.</summary>
    public bool TimedOut { get; private set; }
    [TempData] public string? Message { get; set; }
    public int RetentionDays { get; private set; } = 180;
    /// <summary>Most rows in one summary file. The rows stream to a temporary file, never all in memory, so a million fits.</summary>
    public const int MaxExportCeiling = 1_000_000;
    public int MaxExport => Math.Clamp(options.Value.MaxExportRows, 1, MaxExportCeiling);
    /// <summary>With the raw JSON a row is several kilobytes: fewer rows in one file.</summary>
    public const int MaxExportRawCeiling = 25_000;
    /// <summary>A setting out of range is brought to the nearest value allowed, never refused.</summary>
    public int MaxExportRaw => RawLimit(options.Value.MaxExportRawRows, MaxExport);
    /// <summary>A result this large is exported in the background, not downloaded while the page waits.</summary>
    public bool ExportInBackground(long matches, bool countCapped) => SendToBackground(options.Value.BackgroundExportRows, matches, countCapped);
    public static bool SendToBackground(long limit, long matches, bool countCapped) => limit > 0 && (countCapped || matches >= limit);
    public static int RawLimit(int configured, int maxExport) => Math.Min(maxExport, Math.Clamp(configured, 1, MaxExportRawCeiling));

    /// <summary>The source's display name.</summary>
    public string SourceName(string? key) => Sources.FirstOrDefault(s => s.SourceKey == key).DisplayName ?? key ?? "";

    public Dictionary<string, string> Route(int? page = null, bool raw = false) => RouteOf(Q, page, raw);

    public static Dictionary<string, string> RouteOf(SearchCriteria q, int? page = null, bool raw = false)
    {
        var d = q.RouteValues();
        if (page is { } p && p > 1) d["P"] = p.ToString(CultureInfo.InvariantCulture);
        if (raw) d["raw"] = "true";
        return d;
    }

    /// <summary>The query string of a search, as a saved search keeps it.</summary>
    public static string QueryOf(SearchCriteria q) =>
        "?" + string.Join("&", q.RouteValues().Select(kv => Uri.EscapeDataString(kv.Key) + "=" + Uri.EscapeDataString(kv.Value)));

    /// <summary>
    /// What a refine row can name for the chosen source and kind: the kind's own filters first, under their labels,
    /// then every other value the source's records have, named in words. Each is (Element, Label, group).
    /// </summary>
    public List<(string Element, string Label, string Group)> FieldChoices()
    {
        var list = new List<(string, string, string)>();
        var seen = new HashSet<string>(StringComparer.Ordinal);
        var source = Q.Source;
        foreach (var f in Cat.FiltersFor(source, Q.Category))
        {
            if (!seen.Add(f.Element)) continue;
            list.Add((f.Element, source is null ? $"{f.Label} ({SourceName(f.SourceKey)})" : f.Label, Q.Category is null ? "Suggested" : $"Suggested for {Q.Category}"));
        }
        if (source is not null)
        {
            foreach (var e in Fields.Where(f => f.SourceKey == source).Select(f => f.Element)
                                    .Select(e => (Element: e, Label: Cat.LabelOf(source, e)))
                                    .OrderBy(x => x.Label, StringComparer.CurrentCultureIgnoreCase))
            {
                if (seen.Add(e.Element)) list.Add((e.Element, e.Label, "Everything in the record"));
            }
        }
        return list;
    }

    /// <summary>The label a refine row shows for its field.</summary>
    public string FieldLabel(string? element)
    {
        if (string.IsNullOrEmpty(element)) return "";
        return Cat.FilterFor(Q.Source, Q.Category, element)?.Label ?? Cat.LabelOf(Q.Source, element);
    }

    /// <summary>The refine rows the form shows: those given, then empty ones up to two more (no script adds rows).</summary>
    public List<FilterInput> FormRows()
    {
        var rows = Q.F.ToList();
        var blanks = Math.Min(2, SearchCriteria.MaxFilters - rows.Count);
        for (var i = 0; i < blanks; i++) rows.Add(new FilterInput());
        return rows;
    }

    /// <summary>The search in one sentence: "Shared a file or Created an "anyone" link in SharePoint, last 7 days, by ann@contoso.com, where Shared with starts with ben."</summary>
    public string Summary()
    {
        var parts = new List<string>();
        string what;
        if (Q.AllOperations() is { Count: > 0 } ops) what = Join(ops.Select(o => "“" + Cat.NameOf(Q.Source, o) + "”"), "or");
        else if (Q.Category == Catalog.OtherCategoryCode) what = "Activity not named in the catalog";
        else if (Q.Category is not null) what = $"Any activity in the group “{Q.Category}”";
        else what = "Everything";
        if (Q.OperationStart() is { } start) what += $" (operation name {start})";
        var head = what + (Q.Source is null ? " in all workloads" : $" in {SourceName(Q.Source)}");
        var range = SearchCriteria.Ranges.FirstOrDefault(r => r.Code == Q.Range);
        head += range.Code is not null ? $", {Plain.LowerFirst(range.Text)}" : $", {Zone.Name} {Q.From:yyyy-MM-dd HH:mm} to {Q.To:yyyy-MM-dd HH:mm}";
        parts.Add(head);
        if (Q.User is not null) parts.Add($"by {Q.User}");
        if (Q.Item is not null) parts.Add($"on {Q.Item}");
        if (Q.Location is not null) parts.Add($"in {PlaceSaid(Q.Location)}");
        if (Q.Environment is not null) parts.Add($"in the environment at {Q.Environment}");
        if (Q.ClientIp is not null) parts.Add($"from {Q.ClientIp}");
        if (Q.ObjectContains is not null) parts.Add($"with “{Q.ObjectContains}” in its ObjectId");
        if (Q.RecordId is not null) parts.Add($"record {Q.RecordId}");
        if (Q.F.Count > 0) parts.Add("where " + Join(Q.F.Select(Describe), "and"));
        return string.Join(", ", parts) + ".";
    }

    string Describe(FilterInput f)
    {
        var op = Catalog.Operators.FirstOrDefault(o => o.Code == f.Op);
        var label = FieldLabel(f.Field);
        if (op is null) return label;
        if (!op.NeedsValue) return $"{label} {op.Text}";
        var value = f.Field is null || f.Value is null ? f.Value : Cat.ValueOf(Q.Source, f.Field, f.Value);
        return $"{label} {op.Text} “{value}”";
    }

    static string Join(IEnumerable<string> items, string word)
    {
        var l = items.ToList();
        return l.Count switch { 0 => "", 1 => l[0], _ => string.Join(", ", l.Take(l.Count - 1)) + $" {word} " + l[^1] };
    }

    /// <summary>Each filter in force, in words, with the link that removes it.</summary>
    public List<(string Text, Dictionary<string, string> Without)> Chips()
    {
        var chips = new List<(string, Dictionary<string, string>)>();
        void Add(string text, Action<SearchCriteria> remove) => chips.Add((text, RouteOf(Q.With(remove))));
        if (Q.Source is not null) Add(SourceName(Q.Source), c => { c.Source = null; c.Kind = null; c.F = []; c.Environment = null; });
        if (Q.Category is not null) Add(Q.Category == Catalog.OtherCategoryCode ? "Not named in the catalog" : Q.Category, c => { c.Kind = null; c.Ops = []; });
        foreach (var o in Q.Ops) Add(Cat.NameOf(Q.Source, o), c => c.Ops.Remove(o));
        if (Q.Operation is not null) Add($"Operation names: {Q.Operation}", c => c.Operation = null);
        if (Q.User is not null) Add($"User: {Q.User}", c => c.User = null);
        if (Q.Item is not null) Add($"Item: {Q.Item}", c => c.Item = null);
        if (Q.Location is not null) Add($"Place: {PlaceSaid(Q.Location)}", c => c.Location = null);
        if (Q.Environment is not null) Add($"Environment: {Q.Environment}", c => c.Environment = null);
        if (Q.ClientIp is not null) Add($"IP: {Q.ClientIp}", c => c.ClientIp = null);
        if (Q.ObjectContains is not null) Add($"ObjectId contains {Q.ObjectContains}", c => c.ObjectContains = null);
        if (Q.RecordId is not null) Add($"Record ID: {Q.RecordId}", c => c.RecordId = null);
        for (var i = 0; i < Q.F.Count; i++)
        {
            var at = i;
            Add(Describe(Q.F[i]), c => c.F.RemoveAt(at));
        }
        return chips;
    }

    async Task PrepareAsync()
    {
        Cat = await catalogs.GetAsync();
        Sources = await admin.SourceNamesAsync();
        Fields = await admin.SearchableFieldsAsync();
        RetentionDays = await admin.RetentionDaysAsync();
        Saved = await admin.SavedSearchesAsync(Viewer.Sid);
        Held = await admin.HeldAsync();
        if (P < 1) P = 1;
        Q = Q.Normalized();
        /* A kind belongs to one source: a refine row needs a source, so the kind's source is taken. */
        if (Q.Source is null && Q.Category is not null && Q.Category != Catalog.OtherCategoryCode)
        {
            var owners = Cat.SourcesOf(Q.Category);
            if (owners.Count == 1) Q.Source = owners[0];
        }
        /* Only one service's records name their environment's address: asked for, it is that service that is meant. */
        if (Q.Source is null && Q.Environment is not null && AddressSources() is [var only]) Q.Source = only;
        /* A date a person could not have meant (year 1, year 9999) is refused, not computed with: AddHours on it throws. */
        if (!Plausible(Q.From) || !Plausible(Q.To)) { _badDates = true; Q.From = Q.To = null; }
        var quick = SearchCriteria.Ranges.FirstOrDefault(r => r.Code == Q.Range);
        if (quick.Code is null && Q.From is null && Q.To is null)
        {
            /* The form opens on "Custom", with the last 24 hours filled in to be changed or kept. */
            Q.Range = "custom";
            quick = SearchCriteria.Ranges.First(r => r.Code == "24h");
        }
        if (quick.Code is not null)
        {
            /* Worked out in UTC and only shown in local time: in the hour the clocks go back, local "now" happens
               twice, and turning it back into UTC picks the first, an hour early. A day is also 24 real hours.
               Both ends are moved outward to a time the form's list holds, so nothing of the range is left out. */
            var nowUtc = DateTime.UtcNow;
            var toUtc = SearchCriteria.StepUp(nowUtc);
            var fromUtc = SearchCriteria.StepDown(nowUtc - quick.Span);
            _quickUtc = (fromUtc, toUtc);
            Q.To = Zone.ToLocal(toUtc);
            Q.From = Zone.ToLocal(fromUtc);
        }
        else
        {
            Q.Range = "custom";
            Q.To ??= SearchCriteria.StepUp(Zone.ToLocal(DateTime.UtcNow));
            Q.From ??= Q.To.Value.AddHours(-24);
        }
    }

    /// <summary>The services whose records name the address of their environment.</summary>
    List<string> AddressSources() => Fields.Where(f => f.Element == SearchCriteria.EnvironmentElement).Select(f => f.SourceKey).Distinct().ToList();

    /// <summary>The form's dates as UTC, or the reason the search cannot run, in words.</summary>
    (DateTime FromUtc, DateTime ToUtc)? Check()
    {
        if (_badDates) { Error = "Give dates between the years 2000 and 2100."; return null; }
        if (Q.From >= Q.To) { Error = "The Start of the date and time range must be before its End."; return null; }
        /* The activities go to SQL Server as one comma-separated NVARCHAR(4000): a comma inside one would split it,
           and a longer list would be cut short silently, so the answer would not be what the log says was asked. */
        if (Q.Ops.Any(o => o.Contains(',')) || string.Join(',', Q.AllOperations()).Length > 4000)
        {
            Error = "Those activities cannot be searched together: choose their group instead."; return null;
        }
        if (Q.MixesOperationStart()) { Error = "An operation name ending in * is searched on its own: give it alone, or give whole names separated by commas."; return null; }
        /* Purview's Users box takes several people; this one takes one, and two in it would match nobody without a word. */
        if (Q.User?.Split(',', ';') is { Length: > 1 } people && people.Count(p => p.Contains('@')) > 1) { Error = "Give one user at a time. For several, search for one, then change the user."; return null; }
        if (Q.Source is not null && Sources.All(s => s.SourceKey != Q.Source)) { Error = "That workload is not one of the workloads collected."; return null; }
        if (Q.AllOperations().Count > SearchCriteria.MaxOperations) { Error = $"Search for at most {SearchCriteria.MaxOperations} activities at once, or choose their group instead."; return null; }
        if (Q.F.Count > SearchCriteria.MaxFilters) { Error = $"Use at most {SearchCriteria.MaxFilters} refine rows."; return null; }
        if (Q.Environment is not null)
        {
            var named = AddressSources();
            if (Q.Source is null || !named.Contains(Q.Source))
            {
                Error = named.Count == 0 ? "No record held so far names the address of its environment."
                    : $"Only {Join(named.Select(SourceName), "and")} records name the address of their environment: choose that workload, or clear \"Site, workspace, or environment\".";
                return null;
            }
            if (Q.F.Count >= SearchCriteria.MaxFilters) { Error = $"With an environment address, use at most {SearchCriteria.MaxFilters - 1} refine rows."; return null; }
        }
        if (Q.F.Count > 0 && Q.Source is null)
        {
            Error = "To refine by a value of the record, choose a workload or a group of activities first: each workload names its values its own way.";
            return null;
        }
        foreach (var f in Q.F)
        {
            var label = FieldLabel(f.Field);
            var op = Catalog.Operators.FirstOrDefault(o => o.Code == f.Op);
            if (op is null) { Error = $"Choose how \"{label}\" should match."; return null; }
            if (op.NeedsValue && string.IsNullOrEmpty(f.Value)) { Error = $"Give the value \"{label}\" {op.Text}."; return null; }
            if (f.Op is "gt" or "ge" or "lt" or "le" && f.Value is not null
                && !decimal.TryParse(f.Value, NumberStyles.Number, CultureInfo.InvariantCulture, out _)
                && !DateTimeOffset.TryParse(f.Value, CultureInfo.InvariantCulture, DateTimeStyles.AssumeUniversal, out _))
            {
                Error = $"\"{label}\" {op.Text} needs a number (12.5) or a date and time (2026-03-01 or 2026-03-01T14:00Z)."; return null;
            }
            if (!Searchable(f.Field!))
            {
                var near = Fields.FirstOrDefault(x => x.SourceKey == Q.Source && string.Equals(x.Element, Pathless(f.Field!), StringComparison.OrdinalIgnoreCase));
                Error = near.Element is not null
                    ? $"No {SourceName(Q.Source)} record has \"{f.Field}\". Names match by case: did you mean \"{near.Element}\"?"
                    : $"No {SourceName(Q.Source)} record held so far has \"{label}\". Pick a value from the list; it offers what the records have.";
                return null;
            }
        }
        return _quickUtc ?? (Zone.ToUtc(Q.From!.Value), Zone.ToUtc(Q.To!.Value));
    }

    (DateTime FromUtc, DateTime ToUtc)? _quickUtc;
    bool _badDates;
    static bool Plausible(DateTime? d) => d is null || d.Value.Year is >= 2000 and <= 2100;

    /// <summary>A paired path (List[Key=k].Field) is searched as two values of the list's items; any other path as itself.</summary>
    static string Pathless(string field) => Plain.Pair(field) is { } p ? $"{p.List}[].{p.Field}" : field;

    bool Searchable(string field)
    {
        bool Has(string e) => Fields.Any(x => x.SourceKey == Q.Source && string.Equals(x.Element, e, StringComparison.Ordinal));
        if (Plain.Pair(field) is { } p) return Has($"{p.List}[].{p.Field}") && Has($"{p.List}[].{p.KeyField}");
        return Has(field);
    }

    public async Task<IActionResult> OnGetAsync()
    {
        await PrepareAsync();
        if (!Run) return Page();
        if (Check() is not { } range) return Page();
        Asked = range;
        var limit = options.Value.BackgroundSearchRecords;
        if (!Wait && limit > 0 && ReadsEveryRecord(Q))
        {
            var held = await admin.RecordsInRangeAsync(range.FromUtc, range.ToUtc, Q.Source);
            if (held >= limit) { HeavyRecords = held; return Page(); }
        }
        var result = await TrySearchAsync(range, P, SearchService.PageSize, raw: true, facets: true);
        if (result is null) return Page();
        /* Logged before it is shown: a search that cannot be logged is not answered (AccessLog). */
        await Log.WriteAsync(Viewer, AccessLog.Search, "/", Q.Describe(result, Math.Max(1, P)), result.Rows.Count);
        Result = result;
        return Page();
    }

    public async Task<IActionResult> OnGetExportAsync()
    {
        await PrepareAsync();
        if (Check() is not { } range) return Page();
        var max = Raw ? MaxExportRaw : MaxExport;

        /* The rows go from SQL Server into a temporary file as they arrive, so a million rows never sit in memory.
           Nothing is sent until the file is whole and the export is logged with the rows it holds: a failure on the
           way sends nothing. The file is deleted when it has been sent, or as soon as anything fails. */
        var path = Path.Combine(Path.GetTempPath(), $"auditsearch-export-{Guid.NewGuid():N}.csv");
        var file = new FileStream(path, FileMode.CreateNew, FileAccess.ReadWrite, FileShare.None, 1 << 16, FileOptions.DeleteOnClose | FileOptions.Asynchronous);
        try
        {
            ExportResult? result;
            await using (var w = new StreamWriter(file, new UTF8Encoding(encoderShouldEmitUTF8Identifier: true), 1 << 16, leaveOpen: true))
            {
                result = await CsvExport.WriteAsync(w, Cat, Zone, Raw, max, write => TryExportAsync(range, max, Raw, write));
            }
            if (result is null) { await file.DisposeAsync(); return Page(); }
            await Log.WriteAsync(Viewer, AccessLog.Export, "/?handler=Export", Q.Describe(result.FromUtc, result.ToUtc) + (Raw ? " +raw" : ""), result.Written);
            file.Position = 0;
            return File(file, "text/csv", $"audit-search-{DateTime.UtcNow:yyyyMMdd-HHmmss}Z.csv");   // disposed, so deleted, once sent
        }
        catch
        {
            await file.DisposeAsync();
            throw;
        }
    }

    /// <summary>The file holds as many rows as it may, and the count, taken to one past that, found more.</summary>
    public static bool StoppedAtLimit(ExportResult result, int max) => CsvExport.StoppedAtLimit(result, max);

    /// <summary>
    /// The same export, run in the background without the page's time limit: for a search too big to answer while
    /// the page waits. Its time range is fixed now ("last 7 days" means the seven days before it was asked for). The
    /// file is on My exports when it is ready, for this person only.
    /// </summary>
    public async Task<IActionResult> OnPostQueueExportAsync()
    {
        await PrepareAsync();
        if (Check() is not { } range) return Page();
        var max = Raw ? MaxExportRaw : MaxExport;
        var waiting = await jobs.OpenCountAsync(Viewer.Sid);
        if (waiting >= ExportJobs.MaxOpenPerPerson)
        {
            Message = $"You have {waiting} exports waiting or running: wait for one to finish, or cancel one on My exports.";
            return RedirectToPage("/Exports");
        }
        var detail = Q.Describe(range.FromUtc, range.ToUtc) + (Raw ? " +raw" : "") + " (background)";
        await Log.WriteAsync(Viewer, AccessLog.Export, "/?handler=QueueExport", "queued: " + detail);
        var id = await jobs.QueueAsync(Viewer, Q, Summary(), range.FromUtc, range.ToUtc, Raw, max);
        Message = $"Export {id} is queued. It runs in the background; this page shows when it is ready to download.";
        return RedirectToPage("/Exports");
    }

    /// <summary>Keeps this search under a name, for this person only.</summary>
    public async Task<IActionResult> OnPostSaveAsync(string? name, string? query)
    {
        name = name?.Trim() ?? "";
        query = query?.Trim() ?? "";
        if (name.Length is 0 or > 100) { Message = "Give the search a name of up to 100 characters."; return RedirectToPage(); }
        /* Only a query string of this page is kept: a saved search is a link to this site, never anywhere else. */
        /* Printable ASCII only, as the site's own links are: a line break or other character would be stored and then
           refused by the server as a redirect, a 500 after the save. */
        if (!query.StartsWith('?') || query.Length > 4000 || query.Contains("//") || query.Contains('\\') || query.Any(ch => ch is < '!' or > '~'))
        {
            Message = "That search could not be saved: run it first, then save it.";
            return RedirectToPage();
        }
        await Log.WriteAsync(Viewer, AccessLog.Search, "/?handler=Save", $"saved search \"{name}\"");
        await admin.SaveSearchAsync(Viewer.Sid, name, query);
        Message = $"Saved as \"{name}\". It keeps its time range as you chose it: \"Last 7 days\" moves with today.";
        return Redirect("~/" + query);   // ~: the site may be an application under another site
    }

    public async Task<IActionResult> OnPostDeleteSavedAsync(int id)
    {
        await Log.WriteAsync(Viewer, AccessLog.Search, "/?handler=DeleteSaved", $"deleted saved search {id}");
        await admin.DeleteSavedSearchAsync(Viewer.Sid, id);
        Message = "Saved search deleted.";
        return RedirectToPage();
    }

    Task<SearchResult?> TrySearchAsync((DateTime FromUtc, DateTime ToUtc) range, int page, int size, bool raw, bool facets) =>
        TryAsync(() => search.SearchAsync(Q, range.FromUtc, range.ToUtc, page, size, raw, facets));

    Task<ExportResult?> TryExportAsync((DateTime FromUtc, DateTime ToUtc) range, int max, bool raw, Func<AuditRow, Task> write) =>
        TryAsync(() => search.ExportAsync(Q, range.FromUtc, range.ToUtc, max, raw, write));

    /// <summary>Runs a search; a timeout, a refusal or an unreachable database becomes the page's error, not an exception.</summary>
    async Task<T?> TryAsync<T>(Func<Task<T>> run) where T : class
    {
        try { return await run(); }
        catch (SearchTimeoutException ex)
        {
            TimedOut = true;
            Error = $"The search ran longer than {ex.Seconds} seconds and was stopped. Shorten the time range, or add a filter that matches exactly or by its start: a user, an activity, an item name, an IP address. \"Contains\" and the refine rows read every record the other filters leave. Or export it in the background: it runs without this limit, and My exports has the file when it is done.";
        }
        catch (SearchBusyException)
        {
            Error = "The search was not run: a load is writing its records now, and this database makes searches wait until it is done. Try again in a few minutes. Admin > Health shows the load, and how to stop searches waiting for one.";
        }
        catch (SearchRefusedException ex)
        {
            Error = $"The search was refused: {ex.Message}";
        }
        catch (SqlException)
        {
            Error = "The search could not be run: the database did not answer. Try again in a minute; Admin > Health shows whether a load is running.";
        }
        return null;
    }

    /// <summary>A place filter as people say it: "finance", or "finance and below" for a value ending in *.</summary>
    static string PlaceSaid(string location) =>
        location.EndsWith('*') ? $"{Plain.Place(location.TrimEnd('*'))} and below" : Plain.Place(location) ?? location;
}
