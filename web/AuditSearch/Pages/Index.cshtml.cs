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
    /// <summary>The search has a keyword, so it was not run here: the page says why and offers the background.</summary>
    public bool KeywordNotRun { get; private set; }
    /// <summary>The form's dates were filled in by the site in this request, not given: sent back untouched, they are filled in again.</summary>
    public bool DatesFilledIn { get; private set; }
    /// <summary>Said when dates the form had filled in, left untouched, were moved to now.</summary>
    public string? DatesNote { get; private set; }
    /// <summary>The longest time range a keyword search may have, in days.</summary>
    public int KeywordMaxDays => search.KeywordMaxDays;
    /// <summary>The record types held, by workload: what "Record types" offers.</summary>
    public List<RecordTypeHeld> TypesHeld { get; private set; } = [];

    /// <summary>
    /// The record types the form lists, each with the numbers of the workloads that hold it (the style sheet shows
    /// those of the workloads ticked) and its records. A type asked for that no workload holds is listed too, so
    /// the form shows what is searched.
    /// </summary>
    public List<(string RecordType, string Workloads, long Records, bool Chosen)> TypeChoices()
    {
        var list = TypesHeld.GroupBy(t => t.RecordType, StringComparer.OrdinalIgnoreCase)
            .Select(g => (RecordType: g.Key,
                          Workloads: g.Select(t => Sources.FindIndex(s => s.SourceKey == t.SourceKey) + 1).Distinct().Order().ToList() is var ns && ns.All(n => n is > 0 and <= StyledWorkloads)
                                         ? string.Join(' ', ns) : "",   // a workload the style sheet has no rule for: its types are always listed
                          Records: g.Sum(t => t.Records),
                          Chosen: Q.RecordTypes.Contains(g.Key, StringComparer.OrdinalIgnoreCase)))
            .OrderBy(t => t.RecordType, StringComparer.OrdinalIgnoreCase).ToList();
        foreach (var asked in Q.RecordTypes.Where(a => !list.Any(t => string.Equals(t.RecordType, a, StringComparison.OrdinalIgnoreCase))))
            list.Add((asked, "", 0, true));
        return list;
    }

    /// <summary>The style sheet ties this many workloads to their groups of activities and their record types.</summary>
    public const int StyledWorkloads = 30;

    /// <summary>
    /// The address of an environment, for the place a result names by its internal name: learned from the records on
    /// this page, which hold both. Null for a place none of them names an address for.
    /// </summary>
    public string? AddressOf(string? location)
    {
        if (location is null || Result is null) return null;
        _addresses ??= Result.Rows.Where(r => r.Location is not null)
            .Select(r => (r.Location, Address: Plain.EnvironmentAddress(r.AuditData))).Where(x => x.Address is not null)
            .GroupBy(x => x.Location!, StringComparer.OrdinalIgnoreCase).ToDictionary(g => g.Key, g => g.First().Address!, StringComparer.OrdinalIgnoreCase);
        return _addresses.GetValueOrDefault(location);
    }
    Dictionary<string, string>? _addresses;

    /// <summary>An activity's friendly name in whichever of the chosen workloads names it.</summary>
    public string ActivityName(string operation) =>
        Q.AllSources().Select(s => Cat.Find(s, operation)).FirstOrDefault(i => i is not null)?.Name ?? Cat.NameOf(Q.Source, operation);

    /// <summary>
    /// A search that has to read every record of its time range: text anywhere in the address or a refine row, with
    /// no person, item, site, IP address or record id to narrow it by an index first.
    /// </summary>
    public static bool ReadsEveryRecord(SearchCriteria q)
    {
        static bool Has(string? s) => !string.IsNullOrWhiteSpace(s);
        var scans = Has(q.ObjectContains) || Has(q.Environment) || (Has(q.Field) && Has(q.FieldValue)) || q.F.Any(f => Has(f.Field) && Has(f.Value));
        return scans && !Has(q.User) && !Has(q.UserIs) && !Has(q.Item) && !Has(q.Location) && !Has(q.ClientIp) && !Has(q.RecordId);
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
    public List<string> CoverageNotes() => Asked is { } a ? CoverageNotes(Held, Q.AllSources(), a.FromUtc, a.ToUtc, SourceName, Zone) : [];

    public static List<string> CoverageNotes(List<(string SourceKey, DateTime OldestUtc, DateTime NewestUtc)> held, string? source,
        DateTime fromUtc, DateTime toUtc, Func<string, string> name, ReportingZone zone) =>
        CoverageNotes(held, source is null ? [] : [source], fromUtc, toUtc, name, zone);

    /// <param name="sources">The workloads searched; none is every workload.</param>
    public static List<string> CoverageNotes(List<(string SourceKey, DateTime OldestUtc, DateTime NewestUtc)> held, IReadOnlyCollection<string> sources,
        DateTime fromUtc, DateTime toUtc, Func<string, string> name, ReportingZone zone)
    {
        var notes = new List<string>();
        var slack = TimeSpan.FromHours(1);
        string T(DateTime utc) => zone.ToLocal(utc).ToString("yyyy-MM-dd HH:mm", CultureInfo.InvariantCulture);
        foreach (var h in held.Where(h => sources.Count == 0 || sources.Contains(h.SourceKey)))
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
        foreach (var source in sources.Where(s => held.Count > 0 && held.All(h => h.SourceKey != s)))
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
        if (Q.AllOperations() is { Count: > 0 } ops) what = Join(ops.Select(o => "“" + ActivityName(o) + "”"), "or");
        else if (Q.Category == Catalog.OtherCategoryCode) what = "Activity not named in the catalog";
        else if (Q.Category is not null) what = $"Any activity in the group “{Q.Category}”";
        else what = "Everything";
        if (Q.OperationStart() is { } start) what += $" (operation name {start})";
        var head = what + (Q.AllSources() is { Count: > 0 } sources ? " in " + Join(sources.Select(SourceName), "or") : " in all workloads");
        var range = SearchCriteria.Ranges.FirstOrDefault(r => r.Code == Q.Range);
        head += range.Code is not null ? $", {Plain.LowerFirst(range.Text)}" : $", {Zone.Name} {Q.From:yyyy-MM-dd HH:mm} to {Q.To:yyyy-MM-dd HH:mm}";
        parts.Add(head);
        if (Q.RecordTypes.Count > 0) parts.Add($"of record type {Join(Q.RecordTypes, "or")}");
        if (Q.Users() is { Count: > 0 } users) parts.Add($"by {Join(users, "or")}");
        if (Q.Item is not null) parts.Add($"on {Q.Item}");
        if (Q.Location is not null) parts.Add($"in {PlaceSaid(Q.Location)}");
        if (Q.Environment is not null) parts.Add($"in the environment at {Q.Environment}");
        if (Q.ClientIp is not null) parts.Add($"from {Q.ClientIp}");
        if (Q.ObjectContains is not null) parts.Add($"with “{Q.ObjectContains}” in its ObjectId");
        if (Q.RecordId is not null) parts.Add($"record {Q.RecordId}");
        if (Q.Keyword is not null) parts.Add($"with “{Q.Keyword}” anywhere in the record");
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
        if (Q.Source is not null) Add(SourceName(Q.Source), c => { c.Source = null; c.Sources = []; c.Kind = null; c.F = []; c.Environment = null; });
        else
            foreach (var s in Q.Sources)
                Add(SourceName(s), c =>
                {
                    c.Sources.Remove(s);
                    /* The group of activities goes with its workload: left behind, it would choose that workload again. */
                    if (c.Kind is not null && c.Kind.StartsWith(s + "|", StringComparison.Ordinal)) { c.Kind = null; c.Ops = []; }
                });
        if (Q.Category is not null) Add(Q.Category == Catalog.OtherCategoryCode ? "Not named in the catalog" : Q.Category, c => { c.Kind = null; c.Ops = []; });
        foreach (var o in Q.Ops) Add(ActivityName(o), c => c.Ops.Remove(o));
        if (Q.Operation is not null) Add($"Operation names: {Q.Operation}", c => c.Operation = null);
        foreach (var t in Q.RecordTypes) Add($"Record type: {t}", c => c.RecordTypes.Remove(t));
        foreach (var u in Q.Users()) Add($"User: {u}", c => c.RemoveUser(u));
        if (Q.Keyword is not null) Add($"Keyword: {Q.Keyword}", c => c.Keyword = null);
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
        TypesHeld = await search.RecordTypesAsync();
        if (P < 1) P = 1;
        /* Each workload ticked arrives as a value of its own (Source=SharePoint&Source=PowerBI), of which the
           binder keeps the first: all of them are read here. A link gives them in one value, separated by commas. */
        if (Request.Query["Source"] is { Count: > 1 } ticked) Q.Source = string.Join(',', ticked.ToArray());
        Q = Q.Normalized();
        /* A kind belongs to one source: a refine row needs a source, so the kind's source is taken. */
        if (Q.Sources.Count == 0 && Q.Category is not null && Q.Category != Catalog.OtherCategoryCode)
        {
            var owners = Cat.SourcesOf(Q.Category);
            if (owners.Count == 1) { Q.Source = owners[0]; Q.Sources = [owners[0]]; }
        }
        /* Only one service's records name their environment's address: asked for, it is that service that is meant. */
        if (Q.Sources.Count == 0 && Q.Environment is not null && AddressSources() is [var only]) { Q.Source = only; Q.Sources = [only]; }
        /* A date a person could not have meant (year 1, year 9999) is refused, not computed with: AddHours on it throws. */
        if (!Plausible(Q.From) || !Plausible(Q.To)) { _badDates = true; Q.From = Q.To = null; }
        var quick = SearchCriteria.Ranges.FirstOrDefault(r => r.Code == Q.Range);
        if (quick.Code is null && Q.From is null && Q.To is null)
        {
            /* The form opens on "Custom", with the last 24 hours filled in to be changed or kept. */
            Q.Range = "custom";
            quick = SearchCriteria.Ranges.First(r => r.Code == "24h");
            DatesFilledIn = !_badDates;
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
        /* Dates the form filled in when it was opened, sent back as they were, have been filled in again from now
           (SearchCriteria.Normalized): said, never done silently. Nothing is said when they come to the same. */
        if (DatesFilledIn && Q.DatesWere is { } were && (were.From != Q.From || were.To != Q.To))
            DatesNote = $"The Start and End were still the ones filled in when the form was opened ({were.From:yyyy-MM-dd HH:mm} to {were.To:yyyy-MM-dd HH:mm}), so they were moved to the 24 hours up to now. To search fixed dates, change a date or a time: dates you set are never moved.";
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
        /* Several users are whole names, any of which matches: the user index is looked up once for each. A start of
           a name (ann*) reads a range of that index, and is taken alone, as an operation name ending in * is. */
        if (Q.MixesUserStart()) { Error = "A user name ending in * is searched on its own: give it alone, or give whole user names separated by commas."; return null; }
        if (Q.Users().Count > SearchCriteria.MaxUsers) { Error = $"Search for at most {SearchCriteria.MaxUsers} users at once."; return null; }
        var chosen = Q.AllSources();
        if (chosen.Count > SearchCriteria.MaxSources || chosen.Any(c => Sources.All(s => s.SourceKey != c))) { Error = chosen.Count == 1 ? "That workload is not one of the workloads collected." : "One of those workloads is not one of the workloads collected."; return null; }
        if (Q.RecordTypes.Count > SearchCriteria.MaxRecordTypes || string.Join(',', Q.RecordTypes).Length > 4000) { Error = $"Search for at most {SearchCriteria.MaxRecordTypes} record types at once."; return null; }
        if (Q.Keyword is not null)
        {
            if (Q.Keyword.Length < SearchCriteria.MinKeyword) { Error = $"Give a keyword of at least {SearchCriteria.MinKeyword} characters: a shorter one is in nearly every record."; return null; }
            /* It reads the whole of every record of the time range: the range is bounded here, and by the procedure. */
            var (kf, kt) = _quickUtc ?? (Zone.ToUtc(Q.From!.Value), Zone.ToUtc(Q.To!.Value));
            if (kt > DateTime.UtcNow) kt = DateTime.UtcNow;
            /* A quick range is held to what it says ("Last 30 days"), not to the few minutes its ends are rounded by. */
            var quick = _quickUtc is null ? null : SearchCriteria.Ranges.Where(r => r.Code == Q.Range).Select(r => (TimeSpan?)r.Span).FirstOrDefault();
            if ((quick ?? kt - kf) > TimeSpan.FromDays(KeywordMaxDays))
            {
                Error = $"A keyword search reads the whole of every record in its time range, so the time range may be at most {KeywordMaxDays} days. Shorten the time range, or clear Keyword Search.";
                return null;
            }
        }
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
            Error = chosen.Count > 1 ? "To refine by a value of the record, tick one workload only: each workload names its values its own way."
                : "To refine by a value of the record, choose a workload or a group of activities first: each workload names its values its own way.";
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
        /* A keyword is never looked for while the page waits, whatever the link says: the page says why and offers
           the background export, which is the only way it runs. */
        if (Q.Keyword is not null) { KeywordNotRun = true; return Page(); }
        var limit = options.Value.BackgroundSearchRecords;
        if (!Wait && limit > 0 && ReadsEveryRecord(Q))
        {
            long held = 0;
            if (Q.Sources.Count > 1) foreach (var s in Q.Sources) held += await admin.RecordsInRangeAsync(range.FromUtc, range.ToUtc, s);
            else held = await admin.RecordsInRangeAsync(range.FromUtc, range.ToUtc, Q.Source);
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
        if (Q.Keyword is not null)
            return await QueueAsync(range, Raw, "A keyword search reads the whole of every record, so it is not run while a page waits.");
        /* A file of this many rows or more belongs in the background (BackgroundExportRows; 0: any size is written
           here). The results page offers that for such a result, but a link kept from before, or a result that has
           grown, still arrives here: it is queued when its rows reach the number, and when it runs into the page's
           time limit, in place of holding the request or failing. */
        var tooMany = options.Value.BackgroundExportRows;
        long rows = 0;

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
                result = await CsvExport.WriteAsync(w, Cat, Zone, Raw, max, write => TryExportAsync(range, max, Raw, async row =>
                {
                    if (tooMany > 0 && ++rows >= tooMany) throw new ExportTooLargeException();
                    await write(row);
                }));
            }
            if (result is null)
            {
                await file.DisposeAsync();
                if (!TimedOut) return Page();
                Error = null;
                return await QueueAsync(range, Raw, "The export took longer than a page waits and was stopped.");
            }
            await Log.WriteAsync(Viewer, AccessLog.Export, "/?handler=Export", Q.Describe(result.FromUtc, result.ToUtc) + (Raw ? " +raw" : ""), result.Written);
            file.Position = 0;
            return File(file, "text/csv", $"audit-search-{DateTime.UtcNow:yyyyMMdd-HHmmss}Z.csv");   // disposed, so deleted, once sent
        }
        catch (ExportTooLargeException)
        {
            await file.DisposeAsync();
            return await QueueAsync(range, Raw, $"This export holds {tooMany:N0} rows or more, too many to write while a page waits.");
        }
        catch
        {
            await file.DisposeAsync();
            throw;
        }
    }

    /// <summary>The direct export reached the number of rows that belongs in the background: it is stopped and queued.</summary>
    sealed class ExportTooLargeException : Exception;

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
        return await QueueAsync(range, Raw, because: null);
    }

    /// <summary>
    /// Queues this search as a background export and goes to My exports, which says so.
    /// </summary>
    /// <param name="because">Why the site sent it to the background itself, said first; null when the person asked for the background.</param>
    async Task<IActionResult> QueueAsync((DateTime FromUtc, DateTime ToUtc) range, bool raw, string? because)
    {
        var max = raw ? MaxExportRaw : MaxExport;
        var say = because is null ? "" : because + " ";
        var waiting = await jobs.OpenCountAsync(Viewer.Sid);
        if (waiting >= ExportJobs.MaxOpenPerPerson)
        {
            Message = because is null ? $"You have {waiting} exports waiting or running: wait for one to finish, or cancel one on My exports."
                : $"{say}It was not queued: you have {waiting} exports waiting or running. Wait for one to finish, or cancel one here, then ask for the export again.";
            return RedirectToPage("/Exports");
        }
        var detail = Q.Describe(range.FromUtc, range.ToUtc) + (raw ? " +raw" : "") + " (background)" + (because is null ? "" : " (sent to the background by the site)");
        await Log.WriteAsync(Viewer, AccessLog.Export, because is null ? "/?handler=QueueExport" : "/?handler=Export", "queued: " + detail);
        var id = await jobs.QueueAsync(Viewer, Q, Summary(), range.FromUtc, range.ToUtc, raw, max);
        Message = because is null ? $"Export {id} is queued. It runs in the background; this page shows when it is ready to download."
            : $"{say}It was queued as export {id} and runs in the background; this page shows when it is ready to download.";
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
