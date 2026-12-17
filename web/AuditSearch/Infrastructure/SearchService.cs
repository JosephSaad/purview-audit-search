using System.Data;
using System.Globalization;
using System.Text;
using System.Text.Json;
using Dapper;
using Microsoft.Data.SqlClient;
using Microsoft.Extensions.Options;

namespace AuditSearch.Infrastructure;

/// <summary>What a search asks for. Dates are local times in the reporting zone, as the form shows them.</summary>
public sealed class SearchCriteria
{
    public DateTime? From { get; set; }
    public DateTime? To { get; set; }
    public string? Source { get; set; }
    public string? Operation { get; set; }
    public string? User { get; set; }
    public string? Item { get; set; }
    public string? Location { get; set; }
    public string? ObjectContains { get; set; }
    public string? ClientIp { get; set; }
    public string? RecordId { get; set; }
    /// <summary>One element of the record's JSON, by its name as the JSON writes it, and the value it must have. Needs Source.</summary>
    public string? Field { get; set; }
    public string? FieldValue { get; set; }

    static string? Clean(string? s, int max)
    {
        s = s?.Trim();
        if (string.IsNullOrEmpty(s)) return null;
        return s.Length <= max ? s : s[..max];
    }

    /// <summary>Trimmed, blanks to null, each value cut to its parameter's width.</summary>
    public SearchCriteria Normalized() => new()
    {
        From = From, To = To,
        Source = Clean(Source, 32), Operation = Clean(Operation, 128), User = Clean(User, 512), Item = Clean(Item, 400),
        Location = Clean(Location, 1000), ObjectContains = Clean(ObjectContains, 400), ClientIp = Clean(ClientIp, 128),
        RecordId = Clean(RecordId, 64), Field = Clean(Field, 1200), FieldValue = Clean(FieldValue, 400),
    };

    /// <summary>The filters as one line of JSON, for the access log: what was searched for, not what was found.</summary>
    public string Describe(DateTime fromUtc, DateTime toUtc)
    {
        var d = new Dictionary<string, string> { ["fromUtc"] = fromUtc.ToString("yyyy-MM-dd HH:mm", CultureInfo.InvariantCulture), ["toUtc"] = toUtc.ToString("yyyy-MM-dd HH:mm", CultureInfo.InvariantCulture) };
        void Add(string k, string? v) { if (v is not null) d[k] = v; }
        Add("source", Source); Add("operation", Operation); Add("user", User); Add("item", Item); Add("location", Location);
        Add("objectContains", ObjectContains); Add("clientIp", ClientIp); Add("recordId", RecordId);
        Add("field", Field); Add("fieldValue", FieldValue);
        return JsonSerializer.Serialize(d);
    }

    /// <summary>The query string that repeats this search, for paging and export links.</summary>
    public Dictionary<string, string> RouteValues()
    {
        var d = new Dictionary<string, string> { ["run"] = "1" };
        void Add(string k, string? v) { if (!string.IsNullOrWhiteSpace(v)) d[k] = v.Trim(); }
        if (From is { } f) d["From"] = f.ToString("yyyy-MM-ddTHH:mm", CultureInfo.InvariantCulture);
        if (To is { } t) d["To"] = t.ToString("yyyy-MM-ddTHH:mm", CultureInfo.InvariantCulture);
        Add("Source", Source); Add("Operation", Operation); Add("User", User); Add("Item", Item); Add("Location", Location);
        Add("ObjectContains", ObjectContains); Add("ClientIp", ClientIp); Add("RecordId", RecordId);
        Add("Field", Field); Add("FieldValue", FieldValue);
        return d;
    }
}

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

public sealed record SearchResult(List<AuditRow> Rows, int Matches, int CountCap, DateTime FromUtc, DateTime ToUtc)
{
    /// <summary>The count stopped at the cap: there are more matches than were counted.</summary>
    public bool CountCapped => Matches > CountCap;
}

/// <summary>The search took longer than it is allowed: the page says how to narrow it.</summary>
public sealed class SearchTimeoutException(int seconds) : Exception($"The search ran longer than {seconds} seconds.")
{
    public int Seconds { get; } = seconds;
}

/// <summary>
/// The one way the site reads audit records: app.usp_SearchAuditRecords and app.usp_GetAuditRecord. The results
/// page and the CSV export call the same method with the same criteria, so they cannot disagree, and the procedures
/// apply the retention boundary whatever is asked.
/// </summary>
public sealed class SearchService(Db db, IOptions<AppOptions> options)
{
    public const int PageSize = 50;

    public async Task<SearchResult> SearchAsync(SearchCriteria criteria, DateTime fromUtc, DateTime toUtc, int page, int pageSize, bool includeRaw)
    {
        var c = criteria.Normalized();
        var timeout = Math.Clamp(options.Value.SearchTimeoutSeconds, 5, 600);
        if (includeRaw || pageSize > PageSize) timeout *= 5;   // an export reads far more than a page
        var args = new DynamicParameters();
        args.Add("FromUtc", fromUtc, DbType.DateTime2);
        args.Add("ToUtc", toUtc, DbType.DateTime2);
        args.Add("SourceKey", c.Source, DbType.AnsiString, size: 32);
        args.Add("Operation", c.Operation);
        args.Add("UserId", c.User);
        args.Add("ItemName", c.Item);
        args.Add("Location", c.Location);
        args.Add("ObjectContains", c.ObjectContains);
        args.Add("ClientIp", c.ClientIp);
        args.Add("RecordId", c.RecordId, DbType.AnsiString, size: 64);
        args.Add("Field", c.Field);
        args.Add("FieldValue", c.FieldValue);
        args.Add("Page", Math.Clamp(page, 1, 100000));
        args.Add("PageSize", pageSize);
        args.Add("IncludeRaw", includeRaw);
        try
        {
            await using var conn = db.Connection();
            await using var grid = await conn.QueryMultipleAsync(new CommandDefinition("app.usp_SearchAuditRecords", args, commandType: CommandType.StoredProcedure, commandTimeout: timeout));
            var rows = (await grid.ReadAsync<AuditRow>()).AsList();
            var (matches, cap, f, t) = await grid.ReadSingleAsync<(int, int, DateTime, DateTime)>();
            return new SearchResult(rows, matches, cap, f, t);
        }
        catch (SqlException ex) when (ex.Number == -2)
        {
            throw new SearchTimeoutException(timeout);
        }
    }

    public async Task<AuditRecordDetail?> GetAsync(string recordId)
    {
        await using var conn = db.Connection();
        var p = new DynamicParameters();
        p.Add("RecordId", recordId.Length > 64 ? recordId[..64] : recordId, DbType.AnsiString, size: 64);
        return await conn.QuerySingleOrDefaultAsync<AuditRecordDetail>(new CommandDefinition("app.usp_GetAuditRecord", p, commandType: CommandType.StoredProcedure, commandTimeout: 30));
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
