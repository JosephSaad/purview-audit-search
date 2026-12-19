using AuditSearch.Infrastructure;
using Microsoft.AspNetCore.Mvc;

namespace AuditSearch.Pages;

/// <summary>
/// The viewer's background exports: waiting, running, ready to download, or why not. Each is the viewer's own: no one
/// else's is listed, and a download of someone else's is refused as not found. A download is logged before it is sent.
/// </summary>
public sealed class ExportsModel(ExportJobs jobs) : AppPage
{
    public List<ExportJobRow> Jobs { get; private set; } = [];
    [TempData] public string? Message { get; set; }

    public async Task OnGetAsync()
    {
        Jobs = await jobs.MineAsync(Viewer.Sid);
    }

    public async Task<IActionResult> OnGetDownloadAsync(int id)
    {
        var job = await jobs.MineAsync(Viewer.Sid, id);
        if (job is not { Status: "Ready" })
        {
            Message = job is null ? "That export is not one of yours." : $"Export {id} is not ready to download ({StatusText(job)}).";
            return RedirectToPage();
        }
        /* Copied to a temporary file first, so a slow download holds a file, not one of the database connections the
           searches share. Deleted when it has been sent. */
        var path = Path.Combine(Path.GetTempPath(), $"auditsearch-download-{id}-{Guid.NewGuid():N}.csv");
        var file = new FileStream(path, FileMode.CreateNew, FileAccess.ReadWrite, FileShare.None, 1 << 16, FileOptions.DeleteOnClose | FileOptions.Asynchronous);
        try
        {
            await using (var stream = await jobs.OpenFileAsync(Viewer.Sid, id))
            {
                if (stream is null) { await file.DisposeAsync(); Message = $"Export {id} has no file any more."; return RedirectToPage(); }
                await stream.CopyToAsync(file);
            }
            file.Position = 0;
            /* Logged before it is sent, as every export is: what was searched for and the rows in the file. */
            await Log.WriteAsync(Viewer, AccessLog.Export, "/Exports?handler=Download", $"background export {id}: {job.Summary}" + (job.IncludeRaw ? " +raw" : ""), job.RowsWritten);
        }
        catch
        {
            await file.DisposeAsync();
            throw;
        }
        return File(file, "text/csv", job.FileName ?? $"audit-search-export-{id}.csv");   // disposed, and so deleted, once sent
    }

    public async Task<IActionResult> OnPostCancelAsync(int id)
    {
        await Log.WriteAsync(Viewer, AccessLog.Export, "/Exports?handler=Cancel", $"cancelled background export {id}");
        Message = await jobs.CancelAsync(Viewer.Sid, id) ? $"Export {id} cancelled; its file, if it had one, is deleted." : $"Export {id} had already finished or is not yours.";
        return RedirectToPage();
    }

    /// <summary>The job's state in words.</summary>
    public static string StatusText(ExportJobRow j) => j.Status switch
    {
        "Queued" => j.Attempts > 0 ? "waiting to run again: the server restarted while it ran" : "waiting to run",
        "Running" => "running",
        "Ready" => "ready",
        "Failed" => "did not finish",
        "Cancelled" => "cancelled",
        "Expired" => "file deleted after its time",
        _ => j.Status,
    };
}
