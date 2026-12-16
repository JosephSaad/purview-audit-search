using AuditSearch.Infrastructure;
using Microsoft.AspNetCore.Mvc;

namespace AuditSearch.Pages;

/// <summary>One record with its raw JSON. Opening it is logged, found or not.</summary>
public sealed class RecordModel(SearchService search) : AppPage
{
    public AuditRecordDetail? Record { get; private set; }
    public string Json { get; private set; } = "";

    public async Task<IActionResult> OnGetAsync(string? id)
    {
        id = id?.Trim() ?? "";
        var record = id.Length == 0 ? null : await search.GetAsync(id);
        await Log.WriteAsync(Viewer, AccessLog.View, "/Record", record is null ? $"not found: {id}" : id, record is null ? 0 : 1);
        Record = record;
        if (record is null) { Response.StatusCode = StatusCodes.Status404NotFound; return Page(); }
        Json = SearchService.Pretty(record.AuditData);
        return Page();
    }
}
