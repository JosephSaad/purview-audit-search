using System.Data;
using System.Globalization;
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;
using Dapper;
using Microsoft.Data.SqlClient;
using Microsoft.Extensions.Options;

namespace AuditSearch.Infrastructure;

/// <summary>One refine row: a value of the record, an operator, and what to compare with.</summary>
public sealed class FilterInput
{
    public string? Field { get; set; }
    public string? Op { get; set; }
    public string? Value { get; set; }
}

/// <summary>What a search asks for. Dates are local times in the reporting zone, as the form shows them.</summary>
public sealed class SearchCriteria
{
    public const int MaxFilters = 10;
    public const int MaxOperations = 60;
    /// <summary>Whole user names in one search. The procedure takes up to 200.</summary>
    public const int MaxUsers = 50;
    public const int MaxRecordTypes = 60;
    public const int MaxSources = 30;
    /// <summary>A keyword shorter than this is in nearly every record.</summary>
    public const int MinKeyword = 3;

    /// <summary>The quick ranges the form offers, and how far back each reaches.</summary>
    public static readonly (string Code, string Text, TimeSpan Span)[] Ranges =
    [
        ("1h", "Last hour", TimeSpan.FromHours(1)),
        ("24h", "Last 24 hours", TimeSpan.FromHours(24)),
        ("7d", "Last 7 days", TimeSpan.FromDays(7)),
        ("30d", "Last 30 days", TimeSpan.FromDays(30)),
        ("90d", "Last 90 days", TimeSpan.FromDays(90)),
        ("180d", "Last 180 days", TimeSpan.FromDays(180)),
    ];

    public DateTime? From { get; set; }
    public DateTime? To { get; set; }
    /// <summary>A quick range (24h, 7d...): From and To are then worked out from now. Empty or "custom" uses From and To.</summary>
    public string? Range { get; set; }
    /// <summary>
    /// The dates the form showed when it was sent. With a quick range chosen the form still shows dates, and a person
    /// who types other dates over them means those dates: without this the quick range won, and the search ran over
    /// a period the form no longer showed.
    /// </summary>
    public DateTime? From0 { get; set; }
    public DateTime? To0 { get; set; }
    /// <summary>
    /// The form sends each date and its time of day apart ("2026-12-01" and "14:05"): the browser's own date-and-time
    /// box shows AM and PM or not as the computer is set, and has nothing to press when done. Read into From and To.
    /// </summary>
    public DateTime? FromDay { get; set; }
    public string? FromTime { get; set; }
    public DateTime? ToDay { get; set; }
    public string? ToTime { get; set; }

    /// <summary>The step of the form's times.</summary>
    public const int MinuteStep = 5;

    /// <summary>The time brought back, or on, to a time the form's list holds.</summary>
    public static DateTime StepDown(DateTime t) => t.AddTicks(-(t.Ticks % TimeSpan.FromMinutes(MinuteStep).Ticks));
    public static DateTime StepUp(DateTime t) => StepDown(t) is var d && d == t ? t : d.AddMinutes(MinuteStep);

    /// <summary>
    /// The times of day the form offers, on the 24-hour clock. A search from an older link may hold a time between
    /// two steps: it is offered too, so that the form shows what is searched.
    /// </summary>
    public static List<string> TimesOfDay(DateTime? chosen)
    {
        var minutes = Enumerable.Range(0, 24 * 60 / MinuteStep).Select(i => i * MinuteStep);
        if (chosen is { } c) minutes = minutes.Append(c.Hour * 60 + c.Minute).Distinct().Order();
        return minutes.Select(m => $"{m / 60:00}:{m % 60:00}").ToList();
    }

    static DateTime? Moment(DateTime? day, string? time, DateTime? whole)
    {
        if (day is not { } d) return whole;
        return TimeOnly.TryParseExact(time?.Trim(), "HH:mm", CultureInfo.InvariantCulture, DateTimeStyles.None, out var t) ? d.Date + t.ToTimeSpan() : d.Date;
    }
    /// <summary>
    /// The workload searched when it is one. A link may give several here, separated by commas, as the form's ticked
    /// boxes arrive; <see cref="Normalized"/> moves them to <see cref="Sources"/> and leaves this for exactly one.
    /// </summary>
    public string? Source { get; set; }
    /// <summary>The workloads ticked. None is every workload.</summary>
    public List<string> Sources { get; set; } = [];
    /// <summary>The workloads searched: the one, or the several. Empty for every workload.</summary>
    public List<string> AllSources() => Source is not null ? [Source] : Sources;

    /// <summary>Record types ticked (Purview's "Record types"): a record of any of them matches. A link gives them separated by commas.</summary>
    public List<string> RecordTypes { get; set; } = [];

    /// <summary>
    /// Text looked for anywhere in the record's own JSON (Purview's "Keyword Search"). It reads the whole of every
    /// record the other filters leave, so it is run only in the background.
    /// </summary>
    public string? Keyword { get; set; }

    /// <summary>
    /// The keyword as the record's JSON would hold it: a backslash and a double quote are written there with a
    /// backslash before them (CONTOSO\ann).
    /// </summary>
    public string? KeywordText() => Keyword?.Replace("\\", "\\\\").Replace("\"", "\\\"");

    /// <summary>
    /// "1" when the dates the form showed (From0, To0) were filled in by the site, not chosen by the person. Sent
    /// back untouched, they are filled in again from now: a form left open would otherwise search up to the time
    /// it was opened.
    /// </summary>
    public string? Auto { get; set; }

    /// <summary>The dates the form had filled in, when they were left untouched and so are filled in again.</summary>
    [JsonIgnore] public (DateTime From, DateTime To)? DatesWere { get; private set; }

    /// <summary>A kind of interaction, as the form's list sends it: "SharePoint|Sharing and access", or "~other".</summary>
    public string? Kind { get; set; }
    /// <summary>Operation names as typed: one or several separated by commas, or a single one ending in *.</summary>
    public string? Operation { get; set; }

    static List<string> Names(string? typed) =>
        (typed ?? "").Split(',').Select(o => Clean(o, 128)).OfType<string>().Distinct(StringComparer.OrdinalIgnoreCase).Take(MaxOperations + 1).ToList();

    /// <summary>Values given one by one or several in one, separated by commas: each trimmed and cut, no blank, none twice.</summary>
    static List<string> Parts(IEnumerable<string?> given, int width, int most, StringComparer same, params char[] separators) =>
        given.SelectMany(g => (g ?? "").Split(separators)).Select(p => Clean(p, width)).OfType<string>().Distinct(same).Take(most).ToList();

    /// <summary>
    /// The users typed: one, or several separated by commas or semicolons, as Purview's Users box takes them. Whole
    /// names, any of which matches; or one name ending in *, alone.
    /// </summary>
    List<string> UsersTyped() => Parts([User], 512, MaxUsers + 1, StringComparer.OrdinalIgnoreCase, ',', ';');

    /// <summary>
    /// One user's whole name as a record holds it, never split and never taken as the start of a name. Set by the
    /// page's own links for a name the Users box cannot hold: one with a comma or a semicolon in it, or ending in *.
    /// </summary>
    public string? UserIs { get; set; }

    /// <summary>The users searched for, any of which matches: those typed, and the one a link named whole.</summary>
    public List<string> Users() => UserIs is null ? UsersTyped() : [.. UsersTyped().Where(u => !u.Equals(UserIs, StringComparison.OrdinalIgnoreCase)), UserIs];

    /// <summary>Makes this a search for one user, by the name a record holds: the Users box where it can hold the name.</summary>
    public void OnlyUser(string? name)
    {
        var whole = name is not null && (name.AsSpan().IndexOfAny(',', ';') >= 0 || name.TrimEnd().EndsWith('*'));
        User = whole ? null : name;
        UserIs = whole ? name : null;
    }

    /// <summary>Takes one user out of those searched for.</summary>
    public void RemoveUser(string name)
    {
        if (name == UserIs) UserIs = null;
        else User = string.Join(", ", UsersTyped().Where(u => u != name));
    }

    /// <summary>A user name ending in * typed among others: the search takes such a name only alone.</summary>
    public bool MixesUserStart() => Users().Count > 1 && UsersTyped().Any(u => u.EndsWith('*'));

    /// <summary>The start that operation names must have (File*), or null when whole names were typed.</summary>
    public string? OperationStart() => Names(Operation) is [var one] && one.EndsWith('*') ? one : null;

    /// <summary>A name ending in * typed among others: the search takes such a name only alone.</summary>
    public bool MixesOperationStart() => Names(Operation) is { Count: > 1 } several && several.Any(o => o.EndsWith('*'));

    /// <summary>The whole operations searched for, any of which matches: those ticked and those typed.</summary>
    public List<string> AllOperations() => OperationStart() is not null ? Ops : [.. Ops.Union(Names(Operation), StringComparer.OrdinalIgnoreCase)];
    /// <summary>Interactions ticked: exact operations.</summary>
    public List<string> Ops { get; set; } = [];
    public string? User { get; set; }
    public string? Item { get; set; }
    /// <summary>The form's one box for a place: a site, a workspace, an environment's name, or a Dataverse environment's address.</summary>
    public string? Location { get; set; }
    /// <summary>The address of a Dataverse environment (https://contoso.crm.dynamics.com), when that is what the place box held.</summary>
    public string? Environment { get; set; }
    public string? ObjectContains { get; set; }
    public string? ClientIp { get; set; }
    public string? RecordId { get; set; }
    public List<FilterInput> F { get; set; } = [];
    /// <summary>The single field filter of earlier links: kept so a saved link still works, read as one refine row.</summary>
    public string? Field { get; set; }
    public string? FieldValue { get; set; }

    /// <summary>The category the Kind names, or null. "~other" is every operation the catalog does not list.</summary>
    public string? Category => Kind is null ? null : Kind.Contains('|') ? Kind[(Kind.IndexOf('|') + 1)..] : Kind;

    static string? Clean(string? s, int max)
    {
        s = s?.Trim();
        if (string.IsNullOrEmpty(s)) return null;
        return s.Length <= max ? s : s[..max];
    }

    /// <summary>The value of a record that holds the address of its environment.</summary>
    public const string EnvironmentElement = "InstanceUrl";

    /// <summary>
    /// An environment's address as records hold it: a page's address copied from the browser is cut to its host, and
    /// https:// is put before a bare host. It is matched by its start, so a * at the end adds nothing.
    /// </summary>
    static string? Address(string? typed)
    {
        var s = Clean(typed, 1000)?.TrimEnd('*');
        if (string.IsNullOrEmpty(s)) return null;
        if (!s.Contains("://")) s = "https://" + s;
        if (Uri.TryCreate(s, UriKind.Absolute, out var u) && u.Host.Length > 0) s = $"{u.Scheme}://{u.Host}";
        return Clean(s, 400);
    }

    /// <summary>
    /// The place typed is a Dataverse environment's address, told by its host (crm4.dynamics.com and the like, and the
    /// government and China clouds'). Records keep that address apart from the environment's name.
    /// </summary>
    static bool IsEnvironmentAddress(string? address) =>
        Uri.TryCreate(address, UriKind.Absolute, out var u)
        && System.Text.RegularExpressions.Regex.IsMatch(u.Host, @"\.crm\d*\.(dynamics\.com|dynamics\.cn|microsoftdynamics\.us|appsplatform\.us)$", System.Text.RegularExpressions.RegexOptions.IgnoreCase | System.Text.RegularExpressions.RegexOptions.CultureInvariant);

    /// <summary>The refine rows with the environment's address, which is searched as one more of them.</summary>
    public List<FilterInput> AllFilters() => Environment is null ? F
        : [new FilterInput { Field = EnvironmentElement, Op = "starts", Value = Environment }, .. F];

    /// <summary>Trimmed, blanks to null, each value cut to its parameter's width; empty refine rows dropped; Kind's source made Source.</summary>
    public SearchCriteria Normalized()
    {
        var kind = Clean(Kind, 140);
        var sources = Parts([Source, .. Sources], 32, MaxSources + 1, StringComparer.Ordinal, ',');
        if (kind is not null && kind.Contains('|'))
        {
            var ks = kind[..kind.IndexOf('|')];
            if (ks.Length > 0 && sources.Count == 0) sources.Add(ks);
            if (!sources.Contains(ks, StringComparer.Ordinal)) kind = null;   // a kind of another workload than those chosen
        }
        var filters = F.Select(f => new FilterInput { Field = Clean(f.Field, 1200), Op = Clean(f.Op, 16)?.ToLowerInvariant(), Value = Clean(f.Value, 400) })
                       .Where(f => f.Field is not null)
                       .ToList();
        var field = Clean(Field, 1200);
        var fieldValue = Clean(FieldValue, 400);
        if (field is not null && fieldValue is not null)
            filters.Insert(0, fieldValue.EndsWith('*')
                ? new FilterInput { Field = field, Op = "starts", Value = fieldValue.TrimEnd('*') }
                : new FilterInput { Field = field, Op = "is", Value = fieldValue });
        /* One box takes every place: an environment's address is searched as the address, anything else as the place. */
        var place = Clean(Location, 1000);
        var address = place is null ? Address(Environment) : Address(place) is { } a && IsEnvironmentAddress(a) ? a : null;
        if (address is not null) place = null;
        var from = Moment(FromDay, FromTime, From);
        var to = Moment(ToDay, ToTime, To);
        var range = Clean(Range, 8);
        if (range is not null && range != "custom" && From0 is not null && To0 is not null && from is not null && to is not null && (from != From0 || to != To0))
            range = "custom";   // the dates were typed over: they are what is meant
        /* The dates the site filled in, sent back as they were: nobody chose them, so they are filled in again from
           now. A date or a time the person changed is never touched: it no longer equals what the form showed. */
        (DateTime, DateTime)? were = null;
        if (Auto == "1" && range is null or "custom" && From0 is { } f0 && To0 is { } t0 && from == f0 && to == t0)
        {
            were = (f0, t0);
            from = to = null;
        }
        var users = UsersTyped();
        return new()
        {
            DatesWere = were,
            Sources = sources, RecordTypes = Parts(RecordTypes, 128, MaxRecordTypes + 1, StringComparer.OrdinalIgnoreCase, ','),
            Keyword = Clean(Keyword?.Trim().Trim('*'), 150),   // it matches any part already
            From = from, To = to, Range = range, Source = sources is [var one] ? one : null, Kind = kind,
            Operation = Names(Operation) is { Count: > 0 } names ? string.Join(", ", names) : null,
            Ops = Ops.Select(o => Clean(o, 128)).OfType<string>().Distinct(StringComparer.Ordinal).Take(MaxOperations + 1).ToList(),
            User = users.Count > 0 ? string.Join(", ", users) : null, UserIs = Clean(UserIs, 512), Item = Clean(Item, 400), Location = place, Environment = address, ObjectContains = Clean(ObjectContains?.Trim().Trim('*'), 400),   // it matches any part already: a * typed at an end, as in Purview, adds nothing
           
            ClientIp = Clean(ClientIp, 128), RecordId = Clean(RecordId, 64), F = filters,
        };
    }

    /// <summary>The refine rows as the search procedure takes them: a JSON list of {field, op, value}; null for none.</summary>
    public string? FiltersJson() => AllFilters() is not { Count: > 0 } all ? null
        : JsonSerializer.Serialize(all.Select(f => new Dictionary<string, string?> { ["field"] = f.Field, ["op"] = f.Op, ["value"] = f.Value }));

    /// <summary>The filters as one line of JSON, for the access log: what was searched for, not what was found.</summary>
    public string Describe(DateTime fromUtc, DateTime toUtc) => Describe(fromUtc, toUtc, found: null, page: null);

    /// <summary>
    /// The same, with what the search found and which page of it was shown. The log's Records column holds the rows
    /// shown, at most a page; without these a search of thousands read as 50, and each page as the same search again.
    /// </summary>
    public string Describe(SearchResult shown, int page) =>
        Describe(shown.FromUtc, shown.ToUtc, shown.CountCapped ? $"more than {shown.CountCap}" : shown.Matches.ToString(CultureInfo.InvariantCulture), page);

    string Describe(DateTime fromUtc, DateTime toUtc, string? found, int? page)
    {
        var d = new Dictionary<string, object> { ["fromUtc"] = fromUtc.ToString("yyyy-MM-dd HH:mm", CultureInfo.InvariantCulture), ["toUtc"] = toUtc.ToString("yyyy-MM-dd HH:mm", CultureInfo.InvariantCulture) };
        void Add(string k, string? v) { if (v is not null) d[k] = v; }
        Add("source", AllSources() is { Count: > 0 } s ? string.Join(", ", s) : null); Add("category", Category); Add("operation", Operation); Add("user", UserIs is null ? User : string.Join(", ", UsersTyped().Append($"\"{UserIs}\""))); Add("item", Item); Add("location", Location); Add("environment", Environment);
        Add("objectContains", ObjectContains); Add("clientIp", ClientIp); Add("recordId", RecordId); Add("keyword", Keyword);
        if (RecordTypes.Count > 0) d["recordTypes"] = RecordTypes;
        if (Ops.Count > 0) d["operations"] = Ops;
        if (F.Count > 0) d["filters"] = F.Select(f => $"{f.Field} {f.Op} {f.Value}".TrimEnd()).ToList();
        Add("found", found);
        if (page is { } p) d["page"] = p;
        return JsonSerializer.Serialize(d);
    }

    /// <summary>The query string that repeats this search, for paging, export and saved-search links.</summary>
    public Dictionary<string, string> RouteValues()
    {
        var d = new Dictionary<string, string> { ["run"] = "1" };
        void Add(string k, string? v) { if (!string.IsNullOrWhiteSpace(v)) d[k] = v.Trim(); }
        if (!string.IsNullOrEmpty(Range) && Range != "custom") d["Range"] = Range;
        else
        {
            if (From is { } f) d["From"] = f.ToString("yyyy-MM-ddTHH:mm", CultureInfo.InvariantCulture);
            if (To is { } t) d["To"] = t.ToString("yyyy-MM-ddTHH:mm", CultureInfo.InvariantCulture);
        }
        Add("Source", string.Join(",", AllSources())); Add("Kind", Kind); Add("Operation", Operation); Add("User", User); Add("UserIs", UserIs); Add("Item", Item); Add("Location", Location ?? Environment);
        Add("ObjectContains", ObjectContains); Add("ClientIp", ClientIp); Add("RecordId", RecordId);
        Add("RecordTypes", string.Join(",", RecordTypes)); Add("Keyword", Keyword);
        for (var i = 0; i < Ops.Count; i++) d[$"Ops[{i}]"] = Ops[i];
        for (var i = 0; i < F.Count; i++)
        {
            d[$"F[{i}].Field"] = F[i].Field ?? "";
            Add($"F[{i}].Op", F[i].Op);
            Add($"F[{i}].Value", F[i].Value);
        }
        return d;
    }

    /// <summary>A copy of these criteria with one change, for the links that narrow a search.</summary>
    public SearchCriteria With(Action<SearchCriteria> change)
    {
        var c = new SearchCriteria
        {
            From = From, To = To, Range = Range, Source = Source, Sources = [.. Sources], RecordTypes = [.. RecordTypes], Keyword = Keyword,
            Kind = Kind, Operation = Operation, Ops = [.. Ops],
            User = User, UserIs = UserIs, Item = Item, Location = Location, Environment = Environment, ObjectContains = ObjectContains, ClientIp = ClientIp, RecordId = RecordId,
            F = F.Select(f => new FilterInput { Field = f.Field, Op = f.Op, Value = f.Value }).ToList(),
        };
        change(c);
        return c;
    }
}

/// <summary>A count of the latest matches by interaction, person or location.</summary>
public sealed record FacetRow(string Dimension, string? SourceKey, string Value, int Records, int Sampled, int FacetCap);

public sealed class AuditRow
{
    public DateTime CreatedUtc { get; set; }
    public string RecordId { get; set; } = "";
    public string SourceKey { get; set; } = "";
    public string? RecordType { get; set; }
    public string? Operation { get; set; }
    public string? Service { get; set; }
    public string? UserId { get; set; }
    public string? UserType { get; set; }
    public string? ItemName { get; set; }
    public string? Location { get; set; }
    public string? ObjectId { get; set; }
    public string? ClientIp { get; set; }
    public string? ResultStatus { get; set; }
    public string? AuditData { get; set; }
}

public sealed class AuditRecordDetail
{
    public DateTime CreatedUtc { get; set; }
    public string RecordId { get; set; } = "";
    public string SourceKey { get; set; } = "";
    public string? RecordType { get; set; }
    public string? Operation { get; set; }
    public string? Service { get; set; }
    public string? OrganizationId { get; set; }
    public string? UserType { get; set; }
    public string? UserId { get; set; }
    public string? UserPrincipalName { get; set; }
    public string? ObjectId { get; set; }
    public string? ClientIp { get; set; }
    public string? AdministrativeUnits { get; set; }
    public string? ItemName { get; set; }
    public string? Location { get; set; }
    public string? ResultStatus { get; set; }
    public string? AuditData { get; set; }
    public int LoadId { get; set; }
    public DateTime LoadedUtc { get; set; }
}

public sealed record SearchResult(List<AuditRow> Rows, int Matches, int CountCap, DateTime FromUtc, DateTime ToUtc, List<FacetRow> Facets)
{
    /// <summary>The facets counted fewer records than match: they describe the latest FacetCap, not all.</summary>
    public bool FacetsSampled => Facets.Count > 0 && Facets[0].Sampled >= Facets[0].FacetCap && Matches > Facets[0].Sampled;

    /// <summary>The count stopped at the cap: there are more matches than were counted.</summary>
    public bool CountCapped => Matches > CountCap;
}

/// <summary>A record type a source holds, and how many records of it.</summary>
public sealed record RecordTypeHeld(string SourceKey, string RecordType, long Records);

/// <summary>What an export wrote: the rows in the file, and the matches counted up to one past its limit.</summary>
public sealed record ExportResult(int Written, int Matches, DateTime FromUtc, DateTime ToUtc);

/// <summary>The procedure refused the filters as malformed (50140): the page shows why.</summary>
public sealed class SearchRefusedException(string message) : Exception(message);

/// <summary>The search took longer than it is allowed: the page says how to narrow it.</summary>
public sealed class SearchTimeoutException(int seconds) : Exception($"The search ran longer than {seconds} seconds.")
{
    public int Seconds { get; } = seconds;
}

/// <summary>A load holds the records the page asked for (lock time-out, 1222): the page says so within seconds in place of waiting.</summary>
public sealed class SearchBusyException() : Exception("A load is writing the records now.");

/// <summary>
/// The one way the site reads audit records: app.usp_SearchAuditRecords and app.usp_GetAuditRecord. The results
/// page and the CSV export call the same method with the same criteria, so they cannot disagree, and the procedures
/// apply the retention boundary whatever is asked.
/// </summary>
public class SearchService(Db db, IOptions<AppOptions> options)
{
    public const int PageSize = 50;

    /// <param name="criteria">Normalized criteria (SearchCriteria.Normalized).</param>
    public virtual async Task<SearchResult> SearchAsync(SearchCriteria criteria, DateTime fromUtc, DateTime toUtc, int page, int pageSize, bool includeRaw, bool withFacets = false)
    {
        /* A page never looks for a keyword: that reads the whole of every record, and runs only as a background export. */
        if (criteria.Keyword is not null) throw new SearchRefusedException("a keyword search runs in the background only.");
        var timeout = Timeout(pageSize);
        var args = Args(criteria, fromUtc, toUtc, page, pageSize, includeRaw, withFacets);
        args.Add("CountCap", PageCountCap(options.Value.BackgroundExportRows));
        try
        {
            await using var conn = db.Connection();
            await WaitBrieflyAsync(conn);
            await using var grid = await conn.QueryMultipleAsync(new CommandDefinition("app.usp_SearchAuditRecords", args, commandType: CommandType.StoredProcedure, commandTimeout: timeout));
            var rows = (await grid.ReadAsync<AuditRow>()).AsList();
            var (matches, cap, f, t) = await grid.ReadSingleAsync<(int, int, DateTime, DateTime)>();
            var facets = withFacets ? (await grid.ReadAsync<FacetRow>()).AsList() : [];
            return new SearchResult(rows, matches, cap, f, t, facets);
        }
        catch (SqlException ex) when (ex.Number == -2)
        {
            throw new SearchTimeoutException(timeout);
        }
        catch (SqlException ex) when (IsBusy(ex))
        {
            throw new SearchBusyException();
        }
        catch (SqlException ex) when (ex.Number == 50140)
        {
            throw new SearchRefusedException(ex.Message);
        }
    }

    /// <summary>How long a page waits for records a load is writing, before it says so.</summary>
    public const int BusyWaitSeconds = 5;

    /// <summary>
    /// A page does not queue behind a load. With read-committed snapshot on (the installer and the pipeline turn
    /// it on) a search reads the last committed records and never waits; with it off, a merge holds the record
    /// table and a search would sit until its own time limit. This makes the wait short and the reason plain.
    /// The setting lasts for this use of the connection: the pool resets it.
    /// </summary>
    static async Task WaitBrieflyAsync(SqlConnection conn)
    {
        await conn.OpenAsync();
        await conn.ExecuteAsync($"SET LOCK_TIMEOUT {BusyWaitSeconds * 1000};");
    }

    static bool IsBusy(SqlException ex) => ex.Errors.Cast<SqlError>().Any(e => e.Number == 1222);

    /// <summary>
    /// The CSV export: the same search as the results page, its first <paramref name="maxRows"/> rows handed to
    /// <paramref name="write"/> one at a time as SQL Server sends them, so a file of a million rows is never held in
    /// memory. The count is taken up to <paramref name="maxRows"/>: Matches above it means more records match than
    /// the file holds.
    /// </summary>
    /// <param name="timeoutSeconds">For the background export: its own limit, not the page's.</param>
    public virtual async Task<ExportResult> ExportAsync(SearchCriteria criteria, DateTime fromUtc, DateTime toUtc, int maxRows, bool includeRaw, Func<AuditRow, Task> write, int? timeoutSeconds = null)
    {
        var timeout = timeoutSeconds ?? Timeout(maxRows);
        /* 0 is "no limit" to SQL Server: a keyword search never runs without one, whatever the settings file says. */
        if (criteria.Keyword is not null && timeout <= 0) timeout = KeywordTimeoutSeconds;
        var args = Args(criteria, fromUtc, toUtc, 1, maxRows, includeRaw, withFacets: false);
        args.Add("CountCap", maxRows);
        try
        {
            await using var conn = db.Connection();
            await using var grid = await conn.QueryMultipleAsync(new CommandDefinition("app.usp_SearchAuditRecords", args, commandType: CommandType.StoredProcedure, commandTimeout: timeout));
            var written = 0;
            await foreach (var row in grid.ReadUnbufferedAsync<AuditRow>())
            {
                await write(row);
                written++;
            }
            var (matches, _, f, t) = await grid.ReadSingleAsync<(int, int, DateTime, DateTime)>();
            return new ExportResult(written, matches, f, t);
        }
        catch (SqlException ex) when (ex.Number == -2)
        {
            throw new SearchTimeoutException(timeout);
        }
        catch (SqlException ex) when (ex.Number == 50140)
        {
            throw new SearchRefusedException(ex.Message);
        }
    }

    /// <summary>A page gets SearchTimeoutSeconds; anything bigger than a page (an export) five times that.</summary>
    int Timeout(int rows)
    {
        var timeout = Math.Clamp(options.Value.SearchTimeoutSeconds, 5, 600);
        return rows > PageSize ? timeout * 5 : timeout;
    }

    /// <summary>
    /// How far the results page counts: far enough to tell whether the result is one for the background export.
    /// The procedure counts to 500,000 whatever is asked (it needs that to choose how to read), so a count to
    /// 100,000 costs no more than one to 10,000.
    /// </summary>
    public static int PageCountCap(long backgroundExportRows) => (int)Math.Clamp(backgroundExportRows, 10_000, 500_000);

    /// <summary>The time limit of a keyword search where the settings give none.</summary>
    public const int KeywordTimeoutSeconds = 3600;

    /// <summary>The longest time range a keyword search may have, in days: the setting, between 1 and 180.</summary>
    public int KeywordMaxDays => Math.Clamp(options.Value.KeywordSearchMaxDays, 1, 180);

    internal DynamicParameters Args(SearchCriteria c, DateTime fromUtc, DateTime toUtc, int page, int pageSize, bool includeRaw, bool withFacets)
    {
        var args = new DynamicParameters();
        args.Add("FromUtc", fromUtc, DbType.DateTime2);
        args.Add("ToUtc", toUtc, DbType.DateTime2);
        var sources = c.AllSources();
        var users = c.Users();
        args.Add("SourceKey", sources is [var oneSource] ? oneSource : null, DbType.AnsiString, size: 32);
        /* The parameters for several at once, record types and a keyword are sent only when used, so a search
           without them is the call it always was. */
        if (sources.Count > 1) args.Add("SourceKeys", string.Join(',', sources), DbType.AnsiString, size: 4000);
        /* A name taken whole goes in the list too when it is alone: the list matches exactly, where UserId takes a
           name ending in * as the start of one. */
        var listed = users.Count > 1 || c.UserIs is not null;
        if (listed) args.Add("UserIds", JsonSerializer.Serialize(users));
        if (c.RecordTypes.Count > 0) args.Add("RecordTypes", string.Join(',', c.RecordTypes), DbType.AnsiString, size: 4000);
        if (c.Keyword is not null)
        {
            args.Add("Keyword", c.KeywordText());
            /* A day over the setting: a quick range reaches up to 5 minutes further at each end (StepDown, StepUp),
               and "Last 30 days" was refused at a limit of 30. The page holds the dates a person typed to the exact
               number; this one keeps the procedure from reading far more than was meant. */
            args.Add("KeywordMaxDays", KeywordMaxDays + 1);
        }
        args.Add("Operation", c.OperationStart());
        args.Add("Category", c.Category);
        args.Add("Operations", c.AllOperations() is { Count: > 0 } ops ? string.Join(',', ops) : null);
        args.Add("Filters", c.FiltersJson());
        args.Add("WithFacets", withFacets);
        args.Add("UserId", !listed && users is [var oneUser] ? oneUser : null);
        args.Add("ItemName", c.Item);
        args.Add("Location", c.Location);
        args.Add("ObjectContains", c.ObjectContains);
        args.Add("ClientIp", c.ClientIp);
        args.Add("RecordId", c.RecordId, DbType.AnsiString, size: 64);
        args.Add("Page", Math.Clamp(page, 1, 100000));
        args.Add("PageSize", pageSize);
        args.Add("IncludeRaw", includeRaw);
        return args;
    }

    /// <summary>
    /// The record types held, by source, for the form's "Record types" list. Read from the search index over the
    /// whole of retention, so it is asked at most every ten minutes and kept; an empty list when the database does
    /// not answer or does not have the procedure yet, and the form then offers no record types.
    /// </summary>
    public virtual async Task<List<RecordTypeHeld>> RecordTypesAsync()
    {
        var key = options.Value.ConnectionString;
        lock (TypesGate)
            if (_types is { } kept && kept.Key == key && kept.At > DateTime.UtcNow.AddMinutes(-10)) return kept.Rows;
        List<RecordTypeHeld> rows;
        try { rows = await db.QueryAsync<RecordTypeHeld>("EXEC app.usp_ListRecordTypes", timeout: 30); }
        catch (SqlException)
        {
            /* Not asked again for a minute: the page does not wait 30 seconds on every view of a busy database. */
            lock (TypesGate)
            {
                rows = _types is { } old && old.Key == key ? old.Rows : [];
                _types = (key, DateTime.UtcNow.AddMinutes(-9), rows);
            }
            return rows;
        }
        lock (TypesGate) _types = (key, DateTime.UtcNow, rows);
        return rows;
    }

    static readonly object TypesGate = new();
    static (string Key, DateTime At, List<RecordTypeHeld> Rows)? _types;

    public virtual async Task<AuditRecordDetail?> GetAsync(string recordId)
    {
        await using var conn = db.Connection();
        var p = new DynamicParameters();
        p.Add("RecordId", recordId.Length > 64 ? recordId[..64] : recordId, DbType.AnsiString, size: 64);
        try
        {
            await WaitBrieflyAsync(conn);
            return await conn.QuerySingleOrDefaultAsync<AuditRecordDetail>(new CommandDefinition("app.usp_GetAuditRecord", p, commandType: CommandType.StoredProcedure, commandTimeout: 30));
        }
        catch (SqlException ex) when (ex.Number == -2 || IsBusy(ex))
        {
            throw new SearchBusyException();
        }
    }

    /// <summary>The record's JSON indented for reading. What cannot be parsed is shown as stored.</summary>
    public static string Pretty(string? json)
    {
        if (string.IsNullOrWhiteSpace(json)) return "";
        try
        {
            using var doc = JsonDocument.Parse(json);
            return JsonSerializer.Serialize(doc.RootElement, new JsonSerializerOptions { WriteIndented = true, Encoder = System.Text.Encodings.Web.JavaScriptEncoder.UnsafeRelaxedJsonEscaping });
        }
        catch (JsonException) { return json; }
    }
}

/// <summary>The reporting time zone: the form's dates are read in it, and every time on a page is shown in it and named.</summary>
public sealed class ReportingZone(TimeZoneInfo zone, string name)
{
    public string Name { get; } = name;

    /// <summary>The zone the setting names; UTC when it names none this server knows.</summary>
    public static ReportingZone From(string? setting)
    {
        if (!string.IsNullOrWhiteSpace(setting))
        {
            try { return new ReportingZone(TimeZoneInfo.FindSystemTimeZoneById(setting.Trim()), setting.Trim()); }
            catch (Exception ex) when (ex is TimeZoneNotFoundException or InvalidTimeZoneException) { }
        }
        return new ReportingZone(TimeZoneInfo.Utc, "UTC");
    }

    public DateTime ToLocal(DateTime utc) => TimeZoneInfo.ConvertTimeFromUtc(DateTime.SpecifyKind(utc, DateTimeKind.Utc), zone);

    /// <summary>
    /// A local time in the zone, as UTC. A time the clocks skip (spring forward) is moved on to the first that
    /// exists; one that happens twice (fall back) is taken as its first occurrence.
    /// </summary>
    public DateTime ToUtc(DateTime local)
    {
        local = DateTime.SpecifyKind(local, DateTimeKind.Unspecified);
        for (var i = 0; i < 8 && zone.IsInvalidTime(local); i++) local = local.AddMinutes(15);
        if (zone.IsAmbiguousTime(local))
        {
            var offsets = zone.GetAmbiguousTimeOffsets(local);
            return DateTime.SpecifyKind(local - offsets.Max(), DateTimeKind.Utc);
        }
        return TimeZoneInfo.ConvertTimeToUtc(local, zone);
    }

    public string Show(DateTime utc) => ToLocal(utc).ToString("yyyy-MM-dd HH:mm:ss", CultureInfo.InvariantCulture);
}

/// <summary>CSV as Excel reads it: quoted where needed, and a cell that would run as a formula made text.</summary>
public static class Csv
{
    public static string Cell(string? value)
    {
        if (string.IsNullOrEmpty(value)) return "";
        /* A value starting with = + - @ (or a tab or return) is run by a spreadsheet as a formula: an audit record's
           file name is whatever someone named a file. A leading apostrophe makes it text. */
        if (value[0] is '=' or '+' or '-' or '@' or '\t' or '\r') value = "'" + value;
        return value.IndexOfAny([',', '"', '\n', '\r']) >= 0 ? "\"" + value.Replace("\"", "\"\"") + "\"" : value;
    }

    public static void Line(StringBuilder sb, params string?[] cells)
    {
        for (var i = 0; i < cells.Length; i++)
        {
            if (i > 0) sb.Append(',');
            sb.Append(Cell(cells[i]));
        }
        sb.Append("\r\n");
    }
}
