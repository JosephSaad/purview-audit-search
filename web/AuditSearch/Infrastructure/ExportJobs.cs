using System.Data;
using System.IO.Compression;
using System.Text;
using System.Text.Json;
using Dapper;
using Microsoft.Data.SqlClient;
using Microsoft.Extensions.Options;

namespace AuditSearch.Infrastructure;

public sealed class ExportJobRow
{
    public int JobId { get; set; }
    public string OwnerSid { get; set; } = "";
    public string OwnerName { get; set; } = "";
    public string Criteria { get; set; } = "";
    public string Summary { get; set; } = "";
    public DateTime FromUtc { get; set; }
    public DateTime ToUtc { get; set; }
    public bool IncludeRaw { get; set; }
    public int MaxRows { get; set; }
    public string Status { get; set; } = "";
    public DateTime RequestedUtc { get; set; }
    public DateTime? StartedUtc { get; set; }
    public DateTime? FinishedUtc { get; set; }
    public int Attempts { get; set; }
    public int? RowsWritten { get; set; }
    public int? Matches { get; set; }
    public string? Note { get; set; }
    public string? FileName { get; set; }
    public long? FileBytes { get; set; }
    public Guid? ClaimToken { get; set; }
}

/// <summary>
/// The background exports in app.ExportJob: asked for by a person, run by <see cref="ExportWorker"/>, downloaded by
/// that person only. Whose a job is, is checked in every statement that reads or changes one for a person.
/// </summary>
public class ExportJobs(Db db)
{
    /// <summary>Exports one person may have waiting or running at once.</summary>
    public const int MaxOpenPerPerson = 3;
    /// <summary>A running job whose worker has not said it is alive for this long is taken to have died, and run again.</summary>
    public static readonly TimeSpan Stale = TimeSpan.FromMinutes(10);
    public const int MaxAttempts = 3;

    const string Columns = "JobId, OwnerSid, OwnerName, Criteria, Summary, FromUtc, ToUtc, IncludeRaw, MaxRows, Status, RequestedUtc, StartedUtc, FinishedUtc, Attempts, RowsWritten, Matches, Note, FileName, FileBytes";

    public static readonly JsonSerializerOptions Json = new() { WriteIndented = false };

    public Task<int> QueueAsync(Viewer owner, SearchCriteria criteria, string summary, DateTime fromUtc, DateTime toUtc, bool raw, int max) =>
        db.ScalarAsync<int>("""
            INSERT INTO app.ExportJob (OwnerSid, OwnerName, Criteria, Summary, FromUtc, ToUtc, IncludeRaw, MaxRows)
            OUTPUT INSERTED.JobId
            VALUES (@sid, @name, @criteria, @summary, @fromUtc, @toUtc, @raw, @max);
            """, new { sid = owner.Sid, name = AccessLog.Cut(owner.Name, 256), criteria = JsonSerializer.Serialize(criteria, Json),
                       summary = AccessLog.Cut(summary, 2000), fromUtc, toUtc, raw, max });

    public Task<int> OpenCountAsync(string sid) =>
        db.ScalarAsync<int>("SELECT COUNT(*) FROM app.ExportJob WHERE OwnerSid = @sid AND Status IN ('Queued', 'Running')", new { sid });

    /// <summary>This person's jobs of the last 7 days, newest first.</summary>
    public Task<List<ExportJobRow>> MineAsync(string sid) => db.QueryAsync<ExportJobRow>(
        $"SELECT TOP (50) {Columns} FROM app.ExportJob WHERE OwnerSid = @sid AND RequestedUtc >= DATEADD(DAY, -7, SYSUTCDATETIME()) ORDER BY JobId DESC", new { sid });

    public async Task<ExportJobRow?> MineAsync(string sid, int id) =>
        (await db.QueryAsync<ExportJobRow>($"SELECT {Columns} FROM app.ExportJob WHERE JobId = @id AND OwnerSid = @sid", new { id, sid })).FirstOrDefault();

    /// <summary>Cancels a job of this person that has not finished; a running one stops at its next row.</summary>
    public async Task<bool> CancelAsync(string sid, int id) => await db.ExecuteAsync("""
        UPDATE app.ExportJob SET Status = 'Cancelled', FinishedUtc = SYSUTCDATETIME(), FileGz = NULL
        WHERE JobId = @id AND OwnerSid = @sid AND Status IN ('Queued', 'Running', 'Ready');
        """, new { id, sid }) > 0;

    /// <summary>
    /// The file of a ready job of this person, read as SQL Server sends it and unzipped on the way: a file of a
    /// million rows is never held in memory. The connection closes when the returned stream is disposed.
    /// </summary>
    public virtual async Task<Stream?> OpenFileAsync(string sid, int id)
    {
        var conn = db.Connection();
        try
        {
            await conn.OpenAsync();
            var cmd = new SqlCommand("SELECT FileGz FROM app.ExportJob WHERE JobId = @id AND OwnerSid = @sid AND Status = 'Ready' AND FileGz IS NOT NULL", conn);
            cmd.Parameters.Add("@id", SqlDbType.Int).Value = id;
            cmd.Parameters.Add("@sid", SqlDbType.VarChar, 184).Value = sid;
            var reader = await cmd.ExecuteReaderAsync(CommandBehavior.SequentialAccess | CommandBehavior.SingleRow | CommandBehavior.CloseConnection);
            if (!await reader.ReadAsync()) { await reader.DisposeAsync(); return null; }
            return new OwnedStream(new GZipStream(reader.GetStream(0), CompressionMode.Decompress), reader);
        }
        catch
        {
            await conn.DisposeAsync();
            throw;
        }
    }

    // ---- for the worker ------------------------------------------------------

    /// <summary>
    /// The oldest queued job, now marked Running under a new claim token; null when none waits. Two web servers never
    /// take the same one, and a run that lost its claim (taken to have died, and queued again) can no longer say it
    /// is alive, finish or fail it: every later statement names the token.
    /// </summary>
    public async Task<ExportJobRow?> ClaimAsync() => (await db.QueryAsync<ExportJobRow>($"""
        WITH next AS (SELECT TOP (1) * FROM app.ExportJob WITH (READPAST, UPDLOCK, ROWLOCK) WHERE Status = 'Queued' ORDER BY JobId)
        UPDATE next SET Status = 'Running', StartedUtc = SYSUTCDATETIME(), HeartbeatUtc = SYSUTCDATETIME(), Attempts = Attempts + 1, Note = NULL, ClaimToken = NEWID()
        OUTPUT {string.Join(", ", (Columns + ", ClaimToken").Split(", ").Select(c => "INSERTED." + c))};
        """)).FirstOrDefault();

    /// <summary>Says the run is alive; false when the job was cancelled or its claim lost meanwhile, so the run stops.</summary>
    public async Task<bool> HeartbeatAsync(int id, Guid token) =>
        await db.ExecuteAsync("UPDATE app.ExportJob SET HeartbeatUtc = SYSUTCDATETIME() WHERE JobId = @id AND Status = 'Running' AND ClaimToken = @token", new { id, token }) > 0;

    public Task FailAsync(int id, Guid token, string note) =>
        db.ExecuteAsync("UPDATE app.ExportJob SET Status = 'Failed', FinishedUtc = SYSUTCDATETIME(), Note = @note WHERE JobId = @id AND Status = 'Running' AND ClaimToken = @token",
                        new { id, token, note = AccessLog.Cut(note, 400) });

    /// <summary>Stores the finished file (gzip) and marks the job Ready, unless it was cancelled or its claim lost meanwhile.</summary>
    public async Task<bool> CompleteAsync(int id, Guid token, Stream gz, long bytes, ExportResult result, string fileName, string? note)
    {
        await using var conn = db.Connection();
        await conn.OpenAsync();
        await using var cmd = new SqlCommand("""
            UPDATE app.ExportJob
            SET Status = 'Ready', FinishedUtc = SYSUTCDATETIME(), FileGz = @file, FileBytes = @bytes, FileName = @name,
                RowsWritten = @rows, Matches = @matches, Note = @note
            WHERE JobId = @id AND Status = 'Running' AND ClaimToken = @token;
            """, conn) { CommandTimeout = 600 };
        cmd.Parameters.Add("@token", SqlDbType.UniqueIdentifier).Value = token;
        cmd.Parameters.Add("@file", SqlDbType.VarBinary, -1).Value = gz;   // streamed from the file, not read into memory
        cmd.Parameters.Add("@bytes", SqlDbType.BigInt).Value = bytes;
        cmd.Parameters.Add("@name", SqlDbType.NVarChar, 200).Value = fileName;
        cmd.Parameters.Add("@rows", SqlDbType.Int).Value = result.Written;
        cmd.Parameters.Add("@matches", SqlDbType.Int).Value = result.Matches;
        cmd.Parameters.Add("@note", SqlDbType.NVarChar, 400).Value = (object?)note ?? DBNull.Value;
        cmd.Parameters.Add("@id", SqlDbType.Int).Value = id;
        return await cmd.ExecuteNonQueryAsync() > 0;
    }

    /// <summary>
    /// Housekeeping: a running job whose worker died goes back in the queue (or fails after MaxAttempts); a file
    /// past its hours is emptied; a row older than 30 days is deleted.
    /// </summary>
    public Task TidyAsync(int keepHours) => db.ExecuteAsync("""
        UPDATE app.ExportJob
        SET Status = CASE WHEN Attempts >= @maxAttempts THEN 'Failed' ELSE 'Queued' END,
            Note = CASE WHEN Attempts >= @maxAttempts THEN N'The export stopped without finishing, more than once. Narrow the search and try again.' END,
            FinishedUtc = CASE WHEN Attempts >= @maxAttempts THEN SYSUTCDATETIME() END
        WHERE Status = 'Running' AND HeartbeatUtc < DATEADD(SECOND, -@staleSeconds, SYSUTCDATETIME());
        UPDATE app.ExportJob SET Status = 'Expired', FileGz = NULL
        WHERE Status = 'Ready' AND FinishedUtc < DATEADD(HOUR, -@keepHours, SYSUTCDATETIME());
        DELETE FROM app.ExportJob WHERE RequestedUtc < DATEADD(DAY, -30, SYSUTCDATETIME());
        """, new { maxAttempts = MaxAttempts, staleSeconds = (int)Stale.TotalSeconds, keepHours = Math.Clamp(keepHours, 1, 24 * 7) });

    /// <summary>A stream that disposes what it reads from (the reader, so the connection) with it.</summary>
    sealed class OwnedStream(Stream inner, IAsyncDisposable owner) : Stream
    {
        public override bool CanRead => true;
        public override bool CanSeek => false;
        public override bool CanWrite => false;
        public override long Length => throw new NotSupportedException();
        public override long Position { get => throw new NotSupportedException(); set => throw new NotSupportedException(); }
        public override void Flush() { }
        public override int Read(byte[] buffer, int offset, int count) => inner.Read(buffer, offset, count);
        public override Task<int> ReadAsync(byte[] buffer, int offset, int count, CancellationToken ct) => inner.ReadAsync(buffer, offset, count, ct);
        public override ValueTask<int> ReadAsync(Memory<byte> buffer, CancellationToken ct = default) => inner.ReadAsync(buffer, ct);
        public override long Seek(long offset, SeekOrigin origin) => throw new NotSupportedException();
        public override void SetLength(long value) => throw new NotSupportedException();
        public override void Write(byte[] buffer, int offset, int count) => throw new NotSupportedException();
        public override async ValueTask DisposeAsync()
        {
            await inner.DisposeAsync();
            await owner.DisposeAsync();
            await base.DisposeAsync();
        }
        protected override void Dispose(bool disposing)
        {
            if (disposing) { inner.Dispose(); owner.DisposeAsync().AsTask().GetAwaiter().GetResult(); }
            base.Dispose(disposing);
        }
    }
}

/// <summary>
/// Runs the background exports, one at a time on each web server: the same search procedure and the same CSV as the
/// results page, without the page's time limit, written to a temporary file as the rows arrive, gzip-compressed,
/// then stored with the job. Nothing is logged here: the asking and the download are, by the pages, under the
/// person's name.
/// </summary>
public sealed class ExportWorker(IServiceScopeFactory scopes, IOptions<AppOptions> options, ILogger<ExportWorker> logger) : BackgroundService
{
    protected override async Task ExecuteAsync(CancellationToken stop)
    {
        var lastTidy = DateTime.MinValue;
        while (!stop.IsCancellationRequested)
        {
            var worked = false;
            try
            {
                await using var scope = scopes.CreateAsyncScope();
                var jobs = scope.ServiceProvider.GetRequiredService<ExportJobs>();
                if (DateTime.UtcNow - lastTidy > TimeSpan.FromMinutes(1))
                {
                    await jobs.TidyAsync(options.Value.ExportKeepHours);
                    lastTidy = DateTime.UtcNow;
                }
                if (await jobs.ClaimAsync() is { } job)
                {
                    worked = true;
                    await RunAsync(scope.ServiceProvider, jobs, job, stop);
                }
            }
            catch (OperationCanceledException) when (stop.IsCancellationRequested) { return; }
            catch (Exception ex)
            {
                /* The database unreachable, most likely: tried again shortly. */
                logger.LogWarning(ex, "Background exports: the queue could not be read.");
            }
            if (!worked)
            {
                try { await Task.Delay(TimeSpan.FromSeconds(5), stop); }
                catch (OperationCanceledException) { return; }
            }
        }
    }

    async Task RunAsync(IServiceProvider sp, ExportJobs jobs, ExportJobRow job, CancellationToken stop)
    {
        var token = job.ClaimToken ?? throw new InvalidOperationException("A claimed job has no claim token.");
        using var cancel = CancellationTokenSource.CreateLinkedTokenSource(stop);
        /* Alive every minute for the whole run, the slow start of a search and the upload of the file included:
           a run that says nothing for ExportJobs.Stale is taken to have died and queued again. A run whose job was
           cancelled, or whose claim was lost, stops. */
        var beat = Task.Run(async () =>
        {
            while (!cancel.IsCancellationRequested)
            {
                try
                {
                    await Task.Delay(TimeSpan.FromSeconds(60), cancel.Token);
                    await using var s = scopes.CreateAsyncScope();
                    if (!await s.ServiceProvider.GetRequiredService<ExportJobs>().HeartbeatAsync(job.JobId, token)) { cancel.Cancel(); return; }
                }
                catch (OperationCanceledException) { return; }
                catch (Exception ex) { logger.LogWarning(ex, "Background export {JobId}: could not say it is alive.", job.JobId); }
            }
        });
        try { await RunCoreAsync(sp, jobs, job, token, cancel, stop); }
        finally
        {
            cancel.Cancel();
            await beat;
        }
    }

    async Task RunCoreAsync(IServiceProvider sp, ExportJobs jobs, ExportJobRow job, Guid token, CancellationTokenSource cancel, CancellationToken stop)
    {
        var search = sp.GetRequiredService<SearchService>();
        var cat = await sp.GetRequiredService<CatalogService>().GetAsync();
        var zone = await sp.GetRequiredService<AdminData>().ZoneAsync();
        var criteria = (JsonSerializer.Deserialize<SearchCriteria>(job.Criteria, ExportJobs.Json) ?? new SearchCriteria()).Normalized();
        var path = Path.Combine(Path.GetTempPath(), $"auditsearch-job-{job.JobId}-{Guid.NewGuid():N}.csv.gz");
        await using var file = new FileStream(path, FileMode.CreateNew, FileAccess.ReadWrite, FileShare.None, 1 << 16, FileOptions.DeleteOnClose | FileOptions.Asynchronous);
        try
        {
            ExportResult? result;
            await using (var gz = new GZipStream(file, CompressionLevel.Fastest, leaveOpen: true))
            await using (var w = new StreamWriter(gz, new UTF8Encoding(encoderShouldEmitUTF8Identifier: true), 1 << 16))
            {
                result = await CsvExport.WriteAsync(w, cat, zone, job.IncludeRaw, job.MaxRows, async write =>
                    await search.ExportAsync(criteria, job.FromUtc, job.ToUtc, job.MaxRows, job.IncludeRaw, async row =>
                    {
                        cancel.Token.ThrowIfCancellationRequested();   // cancelled by its owner, its claim lost, or the site stopping
                        await write(row);
                    }, options.Value.BackgroundExportTimeoutSeconds));
            }
            if (result is null) { await jobs.FailAsync(job.JobId, token, "The search could not be run."); return; }
            var bytes = file.Length;
            file.Position = 0;
            var note = CsvExport.StoppedAtLimit(result, job.MaxRows) ? $"Stopped at {job.MaxRows:N0} rows: more records match." : null;
            await jobs.CompleteAsync(job.JobId, token, file, bytes, result, $"audit-search-export-{job.JobId}-{job.RequestedUtc:yyyyMMdd-HHmmss}Z.csv", note);
        }
        catch (OperationCanceledException) when (cancel.IsCancellationRequested && !stop.IsCancellationRequested)
        {
            /* Cancelled by its owner: the row says so already. */
        }
        catch (SearchTimeoutException ex)
        {
            await jobs.FailAsync(job.JobId, token, $"The search ran longer than {ex.Seconds / 60} minutes, the background limit. Narrow it: a shorter time range, or a filter that matches exactly.");
        }
        catch (SearchRefusedException ex)
        {
            await jobs.FailAsync(job.JobId, token, $"The search was refused: {ex.Message}");
        }
        catch (Exception ex) when (!stop.IsCancellationRequested)
        {
            logger.LogError(ex, "Background export {JobId} failed.", job.JobId);
            await jobs.FailAsync(job.JobId, token, "The export could not be finished: the database did not answer. Ask for it again; the administrator can see why in the site's log.");
        }
    }
}
