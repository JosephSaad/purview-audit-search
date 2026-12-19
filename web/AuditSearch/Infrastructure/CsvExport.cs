using System.Globalization;
using System.Text;

namespace AuditSearch.Infrastructure;

/// <summary>
/// The CSV a search exports, written one row at a time as SQL Server sends them: the same file whether it is made
/// while the person waits (the results page) or in the background (<see cref="ExportWorker"/>).
/// </summary>
public static class CsvExport
{
    public static readonly string[] Head =
        ["TimeUtc", "What happened", "Summary", "Kind", "RecordId", "Source", "RecordType", "Operation", "Service", "User", "UserType", "Item", "Location", "ObjectId", "ClientIp", "Result"];

    /// <param name="run">Runs the search, handing each row to the function it is given; null when the search could not run.</param>
    public static async Task<ExportResult?> WriteAsync(TextWriter w, Catalog cat, ReportingZone zone, bool raw, int max,
                                                       Func<Func<AuditRow, Task>, Task<ExportResult?>> run)
    {
        var line = new StringBuilder(2048);
        string[] head = [$"Time ({zone.Name})", .. Head];
        Csv.Line(line, raw ? [.. head, "AuditData"] : head);
        await w.WriteAsync(line);
        var result = await run(async r =>
        {
            line.Clear();
            var utc = r.CreatedUtc.ToString("yyyy-MM-dd HH:mm:ss.fff", CultureInfo.InvariantCulture);
            string?[] cells = [zone.Show(r.CreatedUtc), utc, cat.NameOf(r.SourceKey, r.Operation), cat.Sentence(r), cat.CategoryOf(r.SourceKey, r.Operation),
                r.RecordId, r.SourceKey, r.RecordType, r.Operation, r.Service, r.UserId, r.UserType, r.ItemName, r.Location, r.ObjectId, r.ClientIp, r.ResultStatus];
            Csv.Line(line, raw ? [.. cells, r.AuditData] : cells);
            await w.WriteAsync(line);
        });
        /* A file that stops at the limit says so in its last line, so nobody takes it for the whole answer. */
        if (result is not null && StoppedAtLimit(result, max))
        {
            line.Clear();
            Csv.Line(line, $"Stopped at {max:N0} rows: more records match. Narrow the search and export again.");
            await w.WriteAsync(line);
        }
        return result;
    }

    /// <summary>The file holds as many rows as it may, and the count, taken to one past that, found more.</summary>
    public static bool StoppedAtLimit(ExportResult result, int max) => result.Written >= max && result.Matches > max;
}
