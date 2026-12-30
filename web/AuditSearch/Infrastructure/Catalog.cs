using System.Globalization;
using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;

namespace AuditSearch.Infrastructure;

/// <param name="Hidden">Left out of the site's activity lists; its records are still found and named.</param>
public sealed record InteractionRow(string SourceKey, string Operation, string Category, string Name, string? Sentence, bool Confirmed, bool Edited, bool Hidden = false);
public sealed record FilterRow(int FilterId, string SourceKey, string Category, string Label, string Element, string Match, int SortOrder, bool Confirmed, bool Edited);
public sealed record LabelRow(string SourceKey, string Element, string Label, bool Edited);
public sealed record ValueLabelRow(string SourceKey, string Element, string Value, string Label, bool Edited);

/// <summary>A refine row's operator: its code (what the search procedure takes) and how the form says it.</summary>
public sealed record FilterOperator(string Code, string Text, bool NeedsValue);

/// <summary>
/// Purview's terms in plain language: the names of interactions, the labels of fields, and a result written as a
/// sentence. Read from app.Interaction, app.InteractionFilter and app.FieldLabel once a request; what they do not name
/// is named from Purview's own term by <see cref="Plain"/>. Every page and the export use this one class.
/// </summary>
public sealed class Catalog
{
    public const string OtherCategory = "Other";
    public const string OtherCategoryCode = "~other";

    public static readonly FilterOperator[] Operators =
    [
        new("is", "is", true),
        new("isnot", "is not", true),
        new("starts", "starts with", true),
        new("contains", "contains", true),
        new("has", "has any value", false),
        new("empty", "is empty", false),
        new("gt", "is more than / after", true),
        new("ge", "is at least / on or after", true),
        new("lt", "is less than / before", true),
        new("le", "is at most / on or before", true),
    ];

    readonly Dictionary<(string, string), InteractionRow> _byOperation;
    readonly Dictionary<(string, string), string> _labels;
    readonly Dictionary<(string, string, string), string> _values;

    public IReadOnlyList<InteractionRow> Interactions { get; }
    public IReadOnlyList<FilterRow> Filters { get; }

    public IReadOnlyList<LabelRow> Labels { get; }
    public IReadOnlyList<ValueLabelRow> ValueLabels { get; }

    public Catalog(IEnumerable<InteractionRow> interactions, IEnumerable<FilterRow> filters, IEnumerable<LabelRow> labels, IEnumerable<ValueLabelRow>? values = null)
    {
        Interactions = interactions.ToList();
        Filters = filters.ToList();
        Labels = labels.ToList();
        ValueLabels = (values ?? []).ToList();
        _byOperation = Interactions.GroupBy(i => (i.SourceKey, i.Operation)).ToDictionary(g => g.Key, g => g.First());
        _labels = Labels.GroupBy(l => (l.SourceKey, l.Element)).ToDictionary(g => g.Key, g => g.First().Label);
        _values = ValueLabels.GroupBy(v => (v.SourceKey, v.Element, v.Value)).ToDictionary(g => g.Key, g => g.First().Label);
    }

    public static Catalog Empty { get; } = new([], [], []);

    /// <summary>A coded value in words (UserType 2 → "Admin"), else the value as it is.</summary>
    public string ValueOf(string? source, string element, string value)
    {
        if (source is not null && _values.TryGetValue((source, element, value), out var v)) return v;
        return _values.TryGetValue(("", element, value), out var g) ? g : value;
    }

    /// <summary>The filter a category offers for an element, if it offers one: its label and how it matches.</summary>
    public FilterRow? FilterFor(string? source, string? category, string element) =>
        FiltersFor(source, category).FirstOrDefault(f => string.Equals(f.Element, element, StringComparison.Ordinal));

    /// <summary>The operator a filter starts on: what its match says.</summary>
    public static string DefaultOperator(string? match) => match switch
    {
        "prefix" => "starts",
        "contains" => "contains",
        "number" or "date" => "ge",
        _ => "is",
    };

    public InteractionRow? Find(string? source, string? operation) =>
        source is not null && operation is not null && _byOperation.TryGetValue((source, operation), out var i) ? i : null;

    /// <summary>"Opened a file" for FileAccessed; an operation the catalog does not list is named from its own term ("File accessed").</summary>
    public string NameOf(string? source, string? operation) => Find(source, operation)?.Name ?? Plain.Operation(operation);

    public string CategoryOf(string? source, string? operation) => Find(source, operation)?.Category ?? OtherCategory;

    /// <summary>A field's plain name: the source's own label, else one for every source, else read from its path.</summary>
    public string LabelOf(string? source, string element)
    {
        if (source is not null && _labels.TryGetValue((source, element), out var l)) return l;
        if (_labels.TryGetValue(("", element), out var g)) return g;
        return Plain.Element(element);
    }

    /// <summary>
    /// The categories of a source (or of all sources), in the order the catalog lists them, each with its interactions.
    /// An activity marked hidden is left out; a category with nothing else is left out with it.
    /// </summary>
    public IEnumerable<(string Category, List<InteractionRow> Items)> Categories(string? source) =>
        Interactions.Where(i => !i.Hidden && (source is null || i.SourceKey == source))
                    .GroupBy(i => i.Category)
                    .Select(g => (g.Key, g.OrderBy(i => i.Name, StringComparer.CurrentCultureIgnoreCase).ToList()))
                    .OrderBy(g => g.Key, StringComparer.CurrentCultureIgnoreCase);

    /// <summary>The sources a category belongs to: a filter needs a source, and most categories have one.</summary>
    public List<string> SourcesOf(string category) =>
        Interactions.Where(i => i.Category == category).Select(i => i.SourceKey).Distinct().ToList();

    /// <summary>The filters a category offers, its own first, then the source's general ones.</summary>
    public List<FilterRow> FiltersFor(string? source, string? category) =>
        Filters.Where(f => (source is null || f.SourceKey == source) && (f.Category == "" || (category is not null && f.Category == category)))
               .OrderBy(f => f.Category == "" ? 1 : 0).ThenBy(f => f.SortOrder).ThenBy(f => f.Label, StringComparer.CurrentCultureIgnoreCase)
               .ToList();

    /// <summary>The result as a sentence: the interaction's own, or "Avery: opened a file · Budget.xlsx" when it has none.</summary>
    /// <param name="placeByAddress">
    /// Say an environment by its address where the record's JSON names it (a Dataverse record's Location is the
    /// environment's internal name). Costs nothing more where the JSON is at hand: the results page and the record's
    /// own page have it. An export without the raw JSON does not, so exports keep the internal name throughout.
    /// </param>
    public string Sentence(AuditRow row, bool placeByAddress = false)
    {
        var template = Find(row.SourceKey, row.Operation)?.Sentence;
        string? Resolve(string name) => name switch
        {
            "User" => Plain.Person(row.UserId),
            "Item" => row.ItemName ?? Plain.ShortObject(row.ObjectId),
            "Location" => Plain.Place((placeByAddress ? Plain.EnvironmentAddress(row.AuditData) : null) ?? row.Location),
            _ when name.StartsWith("field:", StringComparison.Ordinal) => Plain.JsonValue(row.AuditData, name[6..]),
            _ => null,
        };
        if (!string.IsNullOrWhiteSpace(template))
        {
            var s = Plain.Render(template, Resolve);
            if (s.Length > 0) return s;
        }
        var name = NameOf(row.SourceKey, row.Operation);
        var item = row.ItemName ?? Plain.ShortObject(row.ObjectId);
        var who = Plain.Person(row.UserId) ?? "Someone";
        return item is null ? $"{who}: {Plain.LowerFirst(name)}" : $"{who}: {Plain.LowerFirst(name)} · {item}";
    }
}

/// <summary>Turns Purview's terms into words. Pure, for the tests.</summary>
public static partial class Plain
{
    static readonly HashSet<string> Prepositions = new(StringComparer.OrdinalIgnoreCase)
        { "in", "to", "with", "from", "on", "for", "by", "of", "as", "into", "at", "via" };

    /// <summary>FileAccessed → "File accessed"; SharingInvitationCreated → "Sharing invitation created"; an acronym stays (SPO, URL).</summary>
    public static string Operation(string? term) => string.IsNullOrWhiteSpace(term) ? "(no operation)" : Words(term);

    /// <summary>
    /// A path as words: AppAccessContext.ClientAppName → "App access context › Client app name";
    /// ExtendedProperties[].Name → "Extended properties (any item) › Name"; Tags[] → "Tags (any item)".
    /// </summary>
    public static string Element(string? path)
    {
        if (string.IsNullOrWhiteSpace(path)) return "";
        /* A paired path names the item by its key: PropertyCollection[Name=powerplatform...power_app.display_name].Value
           reads as the key's last two parts, "Power app display name". */
        if (Pair(path) is { } pair)
        {
            var keyParts = pair.KeyValue.Split('.', StringSplitOptions.RemoveEmptyEntries);
            var tail = string.Join(' ', keyParts.Skip(Math.Max(0, keyParts.Length - 2)));
            return Words(tail.Length == 0 ? pair.KeyValue : tail);
        }
        var parts = Segments(path).Select(p =>
        {
            var lists = 0;
            while (p.EndsWith("[]", StringComparison.Ordinal)) { lists++; p = p[..^2]; }
            var w = p.Length == 0 ? "Item" : Words(p);
            for (var i = 0; i < lists; i++) w += " (any item)";
            return w;
        });
        return string.Join(" › ", parts);
    }

    /// <summary>A path's levels: split on dots, except inside [ ] (a paired key may hold dots).</summary>
    public static List<string> Segments(string path)
    {
        var list = new List<string>();
        var sb = new StringBuilder();
        var depth = 0;
        foreach (var ch in path)
        {
            if (ch == '[') depth++;
            else if (ch == ']' && depth > 0) depth--;
            if (ch == '.' && depth == 0) { if (sb.Length > 0) list.Add(sb.ToString()); sb.Clear(); }
            else sb.Append(ch);
        }
        if (sb.Length > 0) list.Add(sb.ToString());
        return list;
    }

    /// <summary>List[Key=k].Field as its parts, or null when the path is not paired.</summary>
    public static (string List, string KeyField, string KeyValue, string Field)? Pair(string path)
    {
        var b = path.IndexOf('[');
        if (b < 1) return null;
        var q = path.IndexOf('=', b + 1);
        var e = path.IndexOf("].", b + 1, StringComparison.Ordinal);
        if (q <= b + 1 || e <= q) return null;
        return (path[..b], path[(b + 1)..q], path[(q + 1)..e], path[(e + 2)..]);
    }

    /// <summary>Splits camel and Pascal case and underscores into words, the first capitalised, the rest lower case unless all capitals.</summary>
    public static string Words(string term)
    {
        var spaced = WordBreak().Replace(term.Replace('_', ' ').Replace('-', ' '), " ");
        var words = spaced.Split(' ', StringSplitOptions.RemoveEmptyEntries)
                          .Select(w => w.Length > 1 && w.All(c => !char.IsLetter(c) || char.IsUpper(c)) ? w : w.ToLowerInvariant())
                          .ToList();
        if (words.Count == 0) return term;
        words[0] = UpperFirst(words[0]);
        return string.Join(' ', words);
    }

    [GeneratedRegex(@"(?<=[a-z0-9])(?=[A-Z])|(?<=[A-Z])(?=[A-Z][a-z])|(?<=[A-Za-z])(?=[0-9])")]
    private static partial Regex WordBreak();

    public static string UpperFirst(string s) => s.Length == 0 ? s : char.ToUpperInvariant(s[0]) + s[1..];

    /// <summary>The first letter lower case, unless the first word is an acronym.</summary>
    public static string LowerFirst(string s)
    {
        if (s.Length < 2 || (char.IsUpper(s[1]) && char.IsLetter(s[1]))) return s;
        return char.ToLowerInvariant(s[0]) + s[1..];
    }

    /// <summary>The account as people know it: ann@contoso.com stays; a service account's own name is kept.</summary>
    public static string? Person(string? userId) => string.IsNullOrWhiteSpace(userId) ? null : userId.Trim();

    /// <summary>
    /// A place as people say it: a SharePoint site by its name (https://contoso.sharepoint.com/sites/finance → "finance"),
    /// another address by its host, a workspace or environment name as it is.
    /// </summary>
    public static string? Place(string? location)
    {
        if (string.IsNullOrWhiteSpace(location)) return null;
        if (!Uri.TryCreate(location.Trim(), UriKind.Absolute, out var uri) || (uri.Scheme != "https" && uri.Scheme != "http")) return location.Trim();
        var parts = uri.AbsolutePath.Split('/', StringSplitOptions.RemoveEmptyEntries);
        for (var i = 0; i < parts.Length - 1; i++)
            if (parts[i] is "sites" or "teams" or "personal") return Uri.UnescapeDataString(parts[i + 1]);
        return uri.Host;
    }

    /// <summary>
    /// The address of the environment a record names in its JSON (InstanceUrl: https://contoso.crm.dynamics.com),
    /// without a last "/"; null when it names none. The text is looked through before it is parsed, so a record of
    /// a service that names no address costs one scan of its text.
    /// </summary>
    public static string? EnvironmentAddress(string? json)
    {
        if (json is null || !json.Contains("\"" + SearchCriteria.EnvironmentElement + "\"", StringComparison.Ordinal)) return null;
        var address = JsonValues(json, SearchCriteria.EnvironmentElement).FirstOrDefault(v => v.Length > 0)?.Trim().TrimEnd('/');
        return Uri.TryCreate(address, UriKind.Absolute, out var u) && u.Scheme is "https" or "http" ? address : null;
    }

    static readonly Dictionary<string, string> LogLabels = new()
    {
        ["fromUtc"] = "Start", ["toUtc"] = "End", ["source"] = "Workload", ["category"] = "Activity group", ["operation"] = "Operation names",
        ["user"] = "User", ["item"] = "Item", ["location"] = "Place", ["environment"] = "Environment address", ["objectContains"] = "ObjectId contains", ["clientIp"] = "IP address",
        ["recordId"] = "Record ID", ["recordTypes"] = "Record types", ["keyword"] = "Keyword", ["operations"] = "Activities", ["filters"] = "Refined by", ["found"] = "Found", ["page"] = "Page",
    };

    /// <summary>
    /// An access-log detail as label and value pairs: a search's JSON (what SearchCriteria.Describe stores) reads as
    /// "From 2026-12-10 04:27 · Service SharePoint · Place finance". Any other detail is one pair with no label.
    /// </summary>
    public static List<(string? Label, string Value)> LogDetail(string? detail)
    {
        if (string.IsNullOrWhiteSpace(detail)) return [];
        if (!detail.TrimStart().StartsWith('{')) return [(null, detail)];
        try
        {
            using var doc = JsonDocument.Parse(detail);
            if (doc.RootElement.ValueKind != JsonValueKind.Object) return [(null, detail)];
            return doc.RootElement.EnumerateObject().Select(p =>
            {
                var value = p.Value.ValueKind == JsonValueKind.Array
                    ? string.Join("; ", p.Value.EnumerateArray().Select(v => v.ToString()))
                    : p.Value.ToString();
                if (p.Name == "location") value = Place(value.TrimEnd('*')) + (value.EndsWith('*') ? " and below" : "");
                if (p.Name == "found") value = FoundCount(value);
                return ((string?)LogLabels.GetValueOrDefault(p.Name, p.Name), value);
            }).ToList();
        }
        catch (JsonException) { return [(null, detail)]; }
    }

    /// <summary>"8052" as "8,052 records", "more than 10000" as "more than 10,000 records", as the search page says it.</summary>
    static string FoundCount(string value)
    {
        const string more = "more than ";
        var prefix = value.StartsWith(more, StringComparison.Ordinal) ? more : "";
        if (!long.TryParse(value[prefix.Length..], NumberStyles.None, CultureInfo.InvariantCulture, out var n)) return value;
        return $"{prefix}{n.ToString("N0", CultureInfo.InvariantCulture)} record{(n == 1 && prefix == "" ? "" : "s")}";
    }

    /// <summary>The last part of a URL or path, which is usually the item's name.</summary>
    public static string? ShortObject(string? objectId)
    {
        if (string.IsNullOrWhiteSpace(objectId)) return null;
        var t = objectId.TrimEnd('/');
        var i = t.LastIndexOf('/');
        return i >= 0 && i < t.Length - 1 ? Uri.UnescapeDataString(t[(i + 1)..]) : t;
    }

    /// <summary>
    /// Fills a sentence's placeholders ({User}, {Item}, {Location}, {field:Path}). A placeholder with no value is
    /// left out with the small word before it, so "{User} opened {Item} in {Location}" reads "ann opened Budget.xlsx"
    /// when the record names no location. Returns "" when the record has none of the values.
    /// </summary>
    public static string Render(string template, Func<string, string?> resolve)
    {
        var sb = new StringBuilder();
        var any = false;
        var i = 0;
        /* A sentence starting with a value keeps it as written: "ann@contoso.com shared …", not "Ann@contoso.com". */
        var startsWithValue = template.TrimStart().StartsWith('{');
        while (i < template.Length)
        {
            var open = template.IndexOf('{', i);
            if (open < 0) { sb.Append(template, i, template.Length - i); break; }
            var close = template.IndexOf('}', open + 1);
            if (close < 0) { sb.Append(template, i, template.Length - i); break; }
            sb.Append(template, i, open - i);
            var value = resolve(template[(open + 1)..close]);
            if (string.IsNullOrWhiteSpace(value))
            {
                /* Drop the word just written when it is a preposition: "in {Location}" goes as a whole. */
                var text = sb.ToString().TrimEnd();
                var lastSpace = text.LastIndexOf(' ');
                var lastWord = lastSpace >= 0 ? text[(lastSpace + 1)..] : text;
                if (Prepositions.Contains(lastWord)) text = lastSpace >= 0 ? text[..lastSpace] : "";
                sb.Clear().Append(text);
            }
            else { sb.Append(value.Trim()); any = true; }
            i = close + 1;
        }
        if (!any) return "";
        var s = MultiSpace().Replace(sb.ToString(), " ").Trim();
        s = s.Replace(" ,", ",").Replace(" .", ".");
        return startsWithValue ? s : UpperFirst(s);
    }

    [GeneratedRegex(@"\s{2,}")]
    private static partial Regex MultiSpace();

    /// <summary>
    /// A value from the record's JSON by its path as the shredded tables name it (a.b, list[].name). Values from the
    /// items of a list are joined: "Ann, Ben and 3 more". Null when the record does not have it.
    /// </summary>
    public static string? JsonValue(string? json, string path)
    {
        var found = JsonValues(json, path).Where(v => v.Length > 0).Distinct(StringComparer.Ordinal).ToList();
        {
            return found.Count switch
            {
                0 => null,
                1 => found[0],
                2 => $"{found[0]} and {found[1]}",
                3 => $"{found[0]}, {found[1]} and {found[2]}",
                _ => $"{found[0]}, {found[1]} and {found.Count - 2} more",
            };
        }
    }

    /// <summary>Every value at a path, one for each item of the lists on the way. Empty when the record does not have it.</summary>
    public static List<string> JsonValues(string? json, string path)
    {
        var found = new List<string>();
        if (string.IsNullOrWhiteSpace(json) || string.IsNullOrWhiteSpace(path)) return found;
        try
        {
            using var doc = JsonDocument.Parse(json);
            Walk(doc.RootElement, Segments(path).ToArray(), 0, found);
        }
        catch (JsonException) { }
        return found;
    }

    static void Walk(JsonElement e, string[] parts, int at, List<string> found)
    {
        if (found.Count > 50) return;
        if (at == parts.Length)
        {
            switch (e.ValueKind)
            {
                case JsonValueKind.String: found.Add(e.GetString() ?? ""); break;
                case JsonValueKind.Number: found.Add(e.GetRawText()); break;
                case JsonValueKind.True: found.Add("true"); break;
                case JsonValueKind.False: found.Add("false"); break;
            }
            return;
        }
        var part = parts[at];
        /* A paired level, List[Key=k]: the items of List whose Key is k. */
        var open = part.IndexOf('[');
        if (open > 0 && part.EndsWith(']') && part.IndexOf('=', open) is var eq and > 0)
        {
            var key = part[(open + 1)..eq];
            var want = part[(eq + 1)..^1];
            if (e.ValueKind != JsonValueKind.Object || !e.TryGetProperty(part[..open], out var arr) || arr.ValueKind != JsonValueKind.Array) return;
            foreach (var item in arr.EnumerateArray())
                if (item.ValueKind == JsonValueKind.Object && item.TryGetProperty(key, out var k) && k.ValueKind == JsonValueKind.String && k.GetString() == want)
                    Walk(item, parts, at + 1, found);
            return;
        }
        var lists = 0;
        while (part.EndsWith("[]", StringComparison.Ordinal)) { lists++; part = part[..^2]; }
        if (part.Length > 0)
        {
            if (e.ValueKind != JsonValueKind.Object || !e.TryGetProperty(part, out var child)) return;
            e = child;
        }
        ExpandLists(e, lists, parts, at + 1, found);
    }

    static void ExpandLists(JsonElement e, int lists, string[] parts, int next, List<string> found)
    {
        if (lists == 0) { Walk(e, parts, next, found); return; }
        if (e.ValueKind != JsonValueKind.Array) return;
        foreach (var item in e.EnumerateArray()) ExpandLists(item, lists - 1, parts, next, found);
    }

    /// <summary>Every plain value of a record's JSON with its path, for the record page's plain-language details.</summary>
    public static List<(string Path, string Value)> Flatten(string? json, int max = 500)
    {
        var list = new List<(string, string)>();
        if (string.IsNullOrWhiteSpace(json)) return list;
        try
        {
            using var doc = JsonDocument.Parse(json);
            void Go(JsonElement e, string path)
            {
                if (list.Count >= max) return;
                switch (e.ValueKind)
                {
                    case JsonValueKind.Object:
                        foreach (var p in e.EnumerateObject()) Go(p.Value, path.Length == 0 ? p.Name : path + "." + p.Name);
                        break;
                    case JsonValueKind.Array:
                        foreach (var item in e.EnumerateArray()) Go(item, path + "[]");
                        break;
                    case JsonValueKind.String: list.Add((path, e.GetString() ?? "")); break;
                    case JsonValueKind.Number: list.Add((path, e.GetRawText())); break;
                    case JsonValueKind.True: list.Add((path, "true")); break;
                    case JsonValueKind.False: list.Add((path, "false")); break;
                }
            }
            Go(doc.RootElement, "");
        }
        catch (JsonException) { }
        return list;
    }

    /// <summary>A number with its grouping, in the invariant culture the rest of the site uses.</summary>
    public static string Count(long n) => n.ToString("N0", CultureInfo.InvariantCulture);

    /// <summary>A size given in megabytes, in the unit that reads best: 648 MB, 20.0 GB, 1.09 TB.</summary>
    public static string Megabytes(long mb) =>
        mb >= 1024 * 1024 ? (mb / 1048576.0).ToString("N2", CultureInfo.InvariantCulture) + " TB"
        : mb >= 1024 ? (mb / 1024.0).ToString("N1", CultureInfo.InvariantCulture) + " GB"
        : mb.ToString("N0", CultureInfo.InvariantCulture) + " MB";
}

/// <summary>
/// The catalog kept between requests for a minute: every search page read its four tables on every request. A change
/// made on this server's Admin pages drops it at once; one made on another web server shows within the minute.
/// </summary>
public sealed class CatalogCache
{
    public static readonly TimeSpan Life = TimeSpan.FromSeconds(60);
    readonly object _gate = new();
    (Catalog Catalog, DateTime At, long Version)? _entry;
    long _version;

    public Catalog? Get(DateTime nowUtc)
    {
        lock (_gate) return _entry is { } e && e.Version == _version && nowUtc - e.At < Life ? e.Catalog : null;
    }

    /// <summary>The version to hand back to <see cref="Put"/>: a catalog read while a change was made is not kept.</summary>
    public long Version { get { lock (_gate) return _version; } }

    public void Put(Catalog catalog, long version, DateTime nowUtc)
    {
        lock (_gate) if (version == _version) _entry = (catalog, nowUtc, version);
    }

    public void Invalidate() { lock (_gate) { _version++; _entry = null; } }
}

/// <summary>The catalog for this request, from the cache or read from app.Interaction, app.InteractionFilter, app.FieldLabel and app.ValueLabel.</summary>
public sealed class CatalogService(Db db, CatalogCache cache)
{
    Catalog? _catalog;

    public async Task<Catalog> GetAsync()
    {
        if (_catalog is not null) return _catalog;
        if (cache.Get(DateTime.UtcNow) is { } kept) return _catalog = kept;
        var version = cache.Version;
        List<InteractionRow> interactions;
        try { interactions = await db.QueryAsync<InteractionRow>("SELECT SourceKey, Operation, Category, Name, Sentence, Confirmed, Edited, Hidden FROM app.Interaction"); }
        catch (Microsoft.Data.SqlClient.SqlException ex) when (ex.Number == 207)   // no Hidden column: the database installer has not run yet
        {
            interactions = (await db.QueryAsync<(string, string, string, string, string?, bool, bool)>("SELECT SourceKey, Operation, Category, Name, Sentence, Confirmed, Edited FROM app.Interaction"))
                .Select(i => new InteractionRow(i.Item1, i.Item2, i.Item3, i.Item4, i.Item5, i.Item6, i.Item7)).ToList();
        }
        var filters = await db.QueryAsync<FilterRow>("SELECT FilterId, SourceKey, Category, Label, Element, Match, SortOrder, Confirmed, Edited FROM app.InteractionFilter WHERE Hidden = 0");
        var labels = await db.QueryAsync<LabelRow>("SELECT SourceKey, Element, Label, Edited FROM app.FieldLabel");
        var values = await db.QueryAsync<ValueLabelRow>("SELECT SourceKey, Element, Value, Label, Edited FROM app.ValueLabel");
        _catalog = new Catalog(interactions, filters, labels, values);
        cache.Put(_catalog, version, DateTime.UtcNow);
        return _catalog;
    }
}
