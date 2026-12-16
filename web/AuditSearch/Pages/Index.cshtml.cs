using System.Globalization;
using System.Text;
using AuditSearch.Infrastructure;
using Microsoft.AspNetCore.Mvc;
using Microsoft.Data.SqlClient;
using Microsoft.Extensions.Options;

namespace AuditSearch.Pages;

/// <summary>The search form, its results, and the CSV export of the same search.</summary>
public sealed class IndexModel(SearchService search, AdminData admin, IOptions<AppOptions> options) : AppPage
{
    /// <summary>The filters, from the query string (From, To, Source, ...), so a search is a link that can be kept.</summary>
    [BindProperty(SupportsGet = true, Name = "")] public SearchCriteria Q { get; set; } = new();
    [BindProperty(SupportsGet = true)] public int P { get; set; } = 1;
    [BindProperty(SupportsGet = true, Name = "run")] public bool Run { get; set; }
    [BindProperty(SupportsGet = true, Name = "raw")] public bool Raw { get; set; }

    public List<(string SourceKey, string DisplayName)> Sources { get; private set; } = [];
    public SearchResult? Result { get; private set; }
    /// <summary>The JSON elements that have a column, by source: what the field filter can name.</summary>
    public List<(string SourceKey, string JsonKey)> Fields { get; private set; } = [];
    public string? Error { get; private set; }
    public int RetentionDays { get; private set; } = 180;
    public int MaxExport => Math.Clamp(options.Value.MaxExportRows, 1, 50000);
    /// <summary>With the raw JSON a row is several kilobytes: fewer rows in one file.</summary>
    public int MaxExportRaw => Math.Min(MaxExport, 10000);

    public Dictionary<string, string> Route(int? page = null, bool raw = false)
    {
        var d = Q.RouteValues();
        if (page is { } p && p > 1) d["P"] = p.ToString(CultureInfo.InvariantCulture);
        if (raw) d["raw"] = "true";
        return d;
    }

    async Task PrepareAsync()
    {
        Sources = await admin.SourceNamesAsync();
        Fields = await admin.SearchableFieldsAsync();
        RetentionDays = await admin.RetentionDaysAsync();
        if (P < 1) P = 1;
        /* The form opens on the last 24 hours, in the reporting zone. */
        var now = Zone.ToLocal(DateTime.UtcNow);
        now = new DateTime(now.Year, now.Month, now.Day, now.Hour, now.Minute, 0);
        Q.To ??= now.AddMinutes(1);
        Q.From ??= Q.To.Value.AddHours(-24);
    }

    /// <summary>The form's dates as UTC, or the reason they cannot be searched.</summary>
    (DateTime FromUtc, DateTime ToUtc)? Range()
    {
        if (Q.From >= Q.To) { Error = "From must be before To."; return null; }
        if (Q.Source is not null && Sources.All(s => s.SourceKey != Q.Source)) { Error = "That source is not one of the sources collected."; return null; }
        /* A field is an element of one source's records: the same name in two sources is two columns. */
        var field = string.IsNullOrWhiteSpace(Q.Field) ? null : Q.Field.Trim();
        var value = string.IsNullOrWhiteSpace(Q.FieldValue) ? null : Q.FieldValue.Trim();
        if (field is null != value is null) { Error = "To search a field, give both its name and the value to match."; return null; }
        if (field is not null)
        {
            if (string.IsNullOrWhiteSpace(Q.Source)) { Error = "To search a field, choose the source it belongs to: fields are kept per source."; return null; }
            if (!Fields.Any(f => f.SourceKey == Q.Source && string.Equals(f.JsonKey, field, StringComparison.Ordinal)))
            {
                var near = Fields.FirstOrDefault(f => f.SourceKey == Q.Source && string.Equals(f.JsonKey, field, StringComparison.OrdinalIgnoreCase));
                Error = near.JsonKey is not null
                    ? $"No record of that source has a field named \"{field}\". Field names match by case: did you mean \"{near.JsonKey}\"?"
                    : $"No record of that source has a field named \"{field}\". The field list offers the names that exist.";
                return null;
            }
        }
        return (Zone.ToUtc(Q.From!.Value), Zone.ToUtc(Q.To!.Value));
    }

    public async Task<IActionResult> OnGetAsync()
    {
        await PrepareAsync();
        if (!Run) return Page();
        if (Range() is not { } range) return Page();
        var result = await TrySearchAsync(range, P, SearchService.PageSize, false);
        if (result is null) return Page();
        /* Logged before it is shown: a search that cannot be logged is not answered (AccessLog). */
        await Log.WriteAsync(Viewer, AccessLog.Search, "/", Q.Normalized().Describe(result.FromUtc, result.ToUtc) , result.Rows.Count);
        Result = result;
        return Page();
    }

    public async Task<IActionResult> OnGetExportAsync()
    {
        await PrepareAsync();
        if (Range() is not { } range) return Page();
        var max = Raw ? MaxExportRaw : MaxExport;
        var result = await TrySearchAsync(range, 1, max, Raw);
        if (result is null) return Page();
        await Log.WriteAsync(Viewer, AccessLog.Export, "/?handler=Export", Q.Normalized().Describe(result.FromUtc, result.ToUtc) + (Raw ? " +raw" : ""), result.Rows.Count);

        var sb = new StringBuilder();
        var time = $"Time ({Zone.Name})";
        if (Raw) Csv.Line(sb, time, "TimeUtc", "RecordId", "Source", "RecordType", "Operation", "Service", "User", "UserType", "Item", "Location", "ObjectId", "ClientIp", "Result", "AuditData");
        else Csv.Line(sb, time, "TimeUtc", "RecordId", "Source", "RecordType", "Operation", "Service", "User", "UserType", "Item", "Location", "ObjectId", "ClientIp", "Result");
        foreach (var r in result.Rows)
        {
            var utc = r.CreatedUtc.ToString("yyyy-MM-dd HH:mm:ss.fff", CultureInfo.InvariantCulture);
            if (Raw) Csv.Line(sb, Zone.Show(r.CreatedUtc), utc, r.RecordId, r.SourceKey, r.RecordType, r.Operation, r.Service, r.UserId, r.UserType, r.ItemName, r.Location, r.ObjectId, r.ClientIp, r.ResultStatus, r.AuditData);
            else Csv.Line(sb, Zone.Show(r.CreatedUtc), utc, r.RecordId, r.SourceKey, r.RecordType, r.Operation, r.Service, r.UserId, r.UserType, r.ItemName, r.Location, r.ObjectId, r.ClientIp, r.ResultStatus);
        }
        /* A file that stops at the limit says so in its last line, so nobody takes it for the whole answer. */
        if (result.Rows.Count >= max && result.Matches > max)
            Csv.Line(sb, $"Stopped at {max:N0} rows: more records match. Narrow the search and export again.");
        var bytes = Encoding.UTF8.GetPreamble().Concat(Encoding.UTF8.GetBytes(sb.ToString())).ToArray();
        return File(bytes, "text/csv", $"audit-search-{DateTime.UtcNow:yyyyMMdd-HHmmss}Z.csv");
    }

    async Task<SearchResult?> TrySearchAsync((DateTime FromUtc, DateTime ToUtc) range, int page, int size, bool raw)
    {
        try { return await search.SearchAsync(Q, range.FromUtc, range.ToUtc, page, size, raw); }
        catch (SearchTimeoutException ex)
        {
            Error = $"The search ran longer than {ex.Seconds} seconds and was stopped. Shorten the date range, or add a filter that matches exactly or by its start (user, operation, item name, client IP). \"Object contains\" and the field filter read every record the other filters leave.";
        }
        catch (SqlException)
        {
            Error = "The search could not be run: the database did not answer. Try again in a minute; Admin > Health shows whether a load is running.";
        }
        return null;
    }
}
