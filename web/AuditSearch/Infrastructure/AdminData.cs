using System.Security.Principal;

namespace AuditSearch.Infrastructure;

public sealed class SourceRow
{
    public string SourceKey { get; set; } = "";
    public string DisplayName { get; set; } = "";
    public string? Services { get; set; }
    public string? RecordTypes { get; set; }
    public string? Operations { get; set; }
    public string? RequiredService { get; set; }
    /// <summary>The records of personal (OneDrive) sites are left out when a load is merged.</summary>
    public bool ExcludePersonalSites { get; set; }
    public bool Enabled { get; set; }
    public string? Note { get; set; }
    public DateTime? DataEndsUtc { get; set; }
    public DateTime? LastMergedUtc { get; set; }
    public long? LastAdded { get; set; }
    public long? LastAlreadyLoaded { get; set; }
    public long? LastExcluded { get; set; }
    public long? LastExpired { get; set; }
    public int? LastSearches { get; set; }
    public long Records { get; set; }
    public DateTime? OldestUtc { get; set; }
    public DateTime? NewestUtc { get; set; }
    /// <summary>The source's own retention in days as stored: null keeps its records as long as the database's setting says.</summary>
    public int? RetentionDays { get; set; }
    /// <summary>The source's next load starts no earlier than this.</summary>
    public DateTime? SkipToUtc { get; set; }
    /// <summary>Whether any load of the source has been merged: one never loaded starts a week back when it is switched on.</summary>
    public bool EverMerged { get; set; }

    /// <summary>The days the source's records are really kept: its own where that is shorter than the database's, else the database's.</summary>
    public int KeptDays(int databaseDays) => RetentionDays is { } own && own >= 1 && own < databaseDays ? own : databaseDays;
}

public sealed record RuleRow(int RuleId, string? SourceKey, string Field, string MatchValue, bool Enabled, string? Note, DateTime UpdatedUtc, string UpdatedBy);
public sealed record GrantRow(int GrantId, string PrincipalSid, string PrincipalName, string PrincipalType, string Role, string GrantedBy, DateTime GrantedUtc);
public sealed record RunRow(int RunId, DateTime StartedUtc, DateTime? EndedUtc, string Status, string? FailedStep, string? Detail, string? Host, DateTime? CertificateExpiresUtc);
public sealed record ShredFieldRow(string SourceKey, string TableName, string ListElement, string Element, string? ColumnName, string Status, string? Reason, DateTime FirstSeenUtc, DateTime LastSeenUtc, long TimesSeen);
public sealed record ShredTableRow(string SourceKey, string Element, string? TableName, string Status, DateTime FirstSeenUtc, long TimesSeen);
/// <summary>One purge. The values after RecordsDeleted are null in a row written before the purge kept its progress.</summary>
public sealed record PurgeRow(int PurgeId, DateTime StartedUtc, DateTime? EndedUtc, DateTime CutoffUtc, int RetentionDays, bool WhatIf, long? RecordsDeleted,
    string? Phase = null, string? FieldTable = null, int? FieldTablesDone = null, int? FieldTablesTotal = null, long? FieldRowsDeleted = null,
    DateTime? LastProgressUtc = null, string? Outcome = null, string? Detail = null, int? SessionId = null)
{
    /// <summary>Written before the purge kept its progress: every one of the newer values is empty.</summary>
    public bool BeforeProgress => Phase is null && Outcome is null && LastProgressUtc is null && SessionId is null && FieldRowsDeleted is null;
}

/// <summary>How a purge stands, for Health.</summary>
public enum PurgeState { Running, Completed, Stopped, Failed, Abandoned, Counting, EndedUnmarked, NotFinishedOld }

/// <summary>
/// The purges Health lists, whether one is running now, and whether it has been asked to stop. Converting: a field
/// table is being converted, which holds the purge's lock too, so no purge runs and a row with no end is a dead one.
/// </summary>
public sealed record PurgeBoard(List<PurgeRow> Rows, bool Running, bool StopRequested, bool Converting = false)
{
    public static PurgeBoard None { get; } = new([], false, false);

    /// <summary>The row of the purge that is running: the newest that deletes, when it has no end and a purge holds its lock.</summary>
    public PurgeRow? Current => Running && Rows.FirstOrDefault(r => !r.WhatIf) is { EndedUtc: null, Outcome: null } r ? r : null;

    /// <summary>
    /// How a row stands. A row with no end and no outcome is running only when it is the newest that deletes and a
    /// purge holds its lock; otherwise its session ended without a word, and the next purge marks it Abandoned.
    /// </summary>
    public PurgeState StateOf(PurgeRow row, DateTime nowUtc) => row.Outcome switch
    {
        "Completed" => PurgeState.Completed,
        "Stopped" => PurgeState.Stopped,
        "Failed" => PurgeState.Failed,
        "Abandoned" => PurgeState.Abandoned,
        _ when row.EndedUtc is not null => PurgeState.Completed,
        _ when ReferenceEquals(row, Current) => PurgeState.Running,
        _ when row.BeforeProgress => PurgeState.NotFinishedOld,
        _ when row.WhatIf && row.StartedUtc > nowUtc.AddDays(-1) => PurgeState.Counting,
        _ => PurgeState.EndedUnmarked,
    };

    /// <summary>What a purge is doing, in words.</summary>
    public static string Step(string? phase) => phase switch
    {
        "Days" => "emptying whole days past retention",
        "Records" => "deleting records past retention",
        "Fields" => "deleting the searchable fields of the records deleted",
        "Counts" => "tidying the daily counts and old run rows",
        null or "" => "starting",
        _ => phase,
    };
}
public sealed record ExclusionRow(string SourceKey, int LoadId, string Reason, long Records);
public sealed record LogRow(long LogId, DateTime AtUtc, string UserName, string Action, string Path, string? Detail, int? Records, string? ClientIp);
public sealed record SavedSearchRow(int SavedSearchId, string Name, string Query, DateTime CreatedUtc);
public sealed record OperationHeld(string SourceKey, string Operation, long Records, DateTime FirstDay, DateTime LastDay);
public sealed record FilterAdminRow(int FilterId, string SourceKey, string Category, string Label, string Element, string Match, int SortOrder, bool Confirmed, bool Edited, bool Hidden);
public sealed record PendingLoad(int LoadId, string SourceKey, DateTime RangeStartUtc, DateTime RangeEndUtc, DateTime StartedUtc, DateTime? DownloadedUtc,
    DateTime? MergeStartedUtc = null, string? MergeStep = null, DateTime? MergeStepUtc = null);

/// <summary>
/// The load in progress, from its windows: how many searches Purview is still running and since when, what the
/// finished ones found, and what has been written. Read under row versioning, so a running load never holds it up.
/// </summary>
/// <summary>One merged load, for the pace table on Health: what it brought, over how many hours of data, in how long.</summary>
public sealed record LoadPaceRow(int LoadId, string SourceKey, DateTime MergedUtc, long Records, decimal DataHours, long ElapsedMinutes, long Searches)
{
    /// <summary>Records for each hour of the time range the load covered: how busy the source was.</summary>
    public long RecordsPerDataHour => DataHours > 0 ? (long)Math.Round(Records / DataHours) : 0;
    /// <summary>Records for each hour from the load's start to its merge: download, merge and any time it stood stopped.</summary>
    public long RecordsPerRunHour => ElapsedMinutes > 0 ? (long)Math.Round(Records * 60m / ElapsedMinutes) : Records;
    /// <summary>A big load that went out as one search: Purview answers one search slowly, so it should have been several.</summary>
    public bool OneSearch => Records > 1_000_000 && Searches == 1;
}

/// <summary>One file of the database: its size, what is used of it, and the step it grows by.</summary>
public sealed record DatabaseFileRow(string Name, string Type, long SizeMB, long UsedMB, long GrowthMB, long GrowthPercent)
{
    /// <summary>
    /// What is wrong with the growth step, or null. The same rule as the installer's: a file of 10 GB or more that
    /// grows by percent or by under 256 MB stops the load to grow many times in one merge.
    /// </summary>
    public string? GrowthWarning =>
        GrowthMB == 0 && GrowthPercent == 0 ? "does not grow by itself: a load fails when it is full"
        : SizeMB < 10 * 1024 ? null
        : GrowthPercent > 0 ? $"grows {GrowthPercent}% at a time: set a fixed step ({(Type == "LOG" ? 512 : 1024)} MB)"
        : GrowthMB < 256 ? $"grows {GrowthMB} MB at a time, small for its size: set {(Type == "LOG" ? 512 : 1024)} MB"
        : null;
}

public sealed record LoadProgress(int Windows, int Searching, int Done, long RecordsFound, long RowsWritten, decimal HoursLoaded, decimal HoursTotal, DateTime? OldestSearchUtc, DateTime? LastChangeUtc,
    int Waiting = 0, int Loaded = 0, int Failed = 0, int Merged = 0, long RowsMerged = 0, long Reported = 0, long RecentRows = 0, DateTime? FirstLoadedUtc = null, int Submissions = 0)
{
    public double Covered => HoursTotal > 0 ? Math.Min(1, (double)(HoursLoaded / HoursTotal)) : 0;

    /// <summary>Every search has said how many records it found: none is still to be sent or still running.</summary>
    public bool AllCounted => Windows > 0 && Waiting == 0 && Searching == 0 && Failed == 0;

    /// <summary>Every search's records are written: what is left is the merge.</summary>
    public bool Downloaded => Windows > 0 && Loaded == Windows;

    /// <summary>
    /// The download's time left at the pace of the last hour, or null where the figures do not say: a search still
    /// to be sent or still running (its count is not known), nothing written in the last hour (stopped, or waiting
    /// for Purview), or under ten minutes of writing to go by. The merge that follows is not in it.
    /// </summary>
    public TimeSpan? DownloadLeft(DateTime nowUtc)
    {
        if (!AllCounted || Downloaded || RecentRows <= 0 || FirstLoadedUtc is not { } first || RecordsFound <= RowsWritten) return null;
        var writing = (nowUtc - first).TotalMinutes;
        if (writing < 10) return null;
        var perMinute = RecentRows / Math.Min(60.0, writing);
        var minutes = (RecordsFound - RowsWritten) / perMinute;
        return minutes is > 0 and < 60 * 24 * 30 ? TimeSpan.FromMinutes(Math.Ceiling(minutes)) : null;
    }
}

/// <summary>A row of audit.PipelineSetting.</summary>
public sealed record SettingRow(string Name, string? Value, DateTime UpdatedUtc, string UpdatedBy);

/// <summary>The pipeline run that is under way, if one is: for the time its load may still take.</summary>
public sealed record RunningRun(int RunId, DateTime StartedUtc, string? Host);

/// <summary>A source kept shorter than the database's retention, for the pages that say how long records are kept.</summary>
public sealed record OwnRetention(string SourceKey, string DisplayName, int Days);

/// <summary>About how many of a source's records are older than a boundary.</summary>
public sealed record RecordsPast(string SourceKey, long Records);

/// <summary>What the Admin pages read and change. Every change is written to the access log by the page that makes it.</summary>
public sealed class AdminData(Db db, CatalogCache catalogCache)
{
    public async Task<string> SettingAsync(string name, string fallback) =>
        await db.ScalarAsync<string?>("SELECT Value FROM audit.PipelineSetting WHERE Name = @name", new { name }) ?? fallback;

    public Task SetSettingAsync(string name, string value, string by) => db.ExecuteAsync("""
        MERGE audit.PipelineSetting WITH (HOLDLOCK) AS t
        USING (SELECT @name AS Name, @value AS Value) AS s ON t.Name = s.Name
        WHEN MATCHED THEN UPDATE SET Value = s.Value, UpdatedUtc = SYSUTCDATETIME(), UpdatedBy = @by
        WHEN NOT MATCHED THEN INSERT (Name, Value, UpdatedBy) VALUES (s.Name, s.Value, @by);
        """, new { name, value, by });

    /// <summary>The rows of audit.PipelineSetting with these names; a setting never set has none.</summary>
    public Task<List<SettingRow>> SettingsAsync(IEnumerable<string> names) =>
        db.QueryAsync<SettingRow>("SELECT Name, Value, UpdatedUtc, UpdatedBy FROM audit.PipelineSetting WHERE Name IN @names", new { names = names.ToArray() });

    public async Task<ReportingZone> ZoneAsync() => ReportingZone.From(await db.ScalarAsync<string?>("SELECT audit.ReportingTimeZone()"));

    /// <summary>Whether reads see the last committed records while a merge writes (read-committed snapshot): null when not known.</summary>
    public async Task<bool?> SnapshotReadsAsync() =>
        await db.ScalarAsync<int?>("SELECT CAST(is_read_committed_snapshot_on AS INT) FROM sys.databases WHERE database_id = DB_ID()", timeout: 5) is { } on ? on == 1 : null;

    public Task<int> RetentionDaysAsync() => db.ScalarAsync<int>("SELECT DATEDIFF(DAY, audit.RetentionCutoffUtc(), SYSUTCDATETIME())");

    /// <summary>
    /// The first and last record held for each service, for the search page: a load that is days behind holds
    /// nothing for "the last 24 hours", and the page has to say so. Two index seeks a service; kept a minute, and an
    /// empty list when the database does not answer in time (the page then says nothing rather than fail).
    /// </summary>
    public async Task<List<(string SourceKey, DateTime OldestUtc, DateTime NewestUtc)>> HeldAsync()
    {
        var kept = _held;
        if (kept.At > DateTime.UtcNow.AddSeconds(-60)) return kept.Rows;
        try
        {
            var rows = await db.QueryAsync<(string SourceKey, long Records, DateTime? OldestUtc, DateTime? NewestUtc)>("EXEC app.usp_RecordCounts", timeout: 10);
            var held = rows.Where(r => r.OldestUtc is not null && r.NewestUtc is not null).Select(r => (r.SourceKey, r.OldestUtc!.Value, r.NewestUtc!.Value)).ToList();
            _held = (DateTime.UtcNow, held);
            return held;
        }
        catch (Microsoft.Data.SqlClient.SqlException)
        {
            _held = (DateTime.UtcNow, kept.Rows);     // not asked again for a minute: each page would wait the ten seconds
            return kept.Rows;
        }
    }
    static (DateTime At, List<(string SourceKey, DateTime OldestUtc, DateTime NewestUtc)> Rows) _held = (DateTime.MinValue, []);

    /// <summary>Records held in a time range, for one service or all, from the daily counts. 0 when it cannot be read: the search then runs as asked.</summary>
    public async Task<long> RecordsInRangeAsync(DateTime fromUtc, DateTime toUtc, string? source)
    {
        try { return await db.ScalarAsync<long>("EXEC app.usp_RecordsInRange @fromUtc, @toUtc, @source", new { fromUtc, toUtc, source }, timeout: 5); }
        catch (Microsoft.Data.SqlClient.SqlException) { return 0; }
    }

    /// <summary>
    /// The sources the search form offers: those switched on, and those switched off that still hold records. A
    /// source shipped off and never loaded is not offered; Admin > Sources lists every one (AllSourceNamesAsync).
    /// </summary>
    public Task<List<(string SourceKey, string DisplayName)>> SourceNamesAsync() =>
        db.QueryAsync<(string, string)>("""
            SELECT s.SourceKey, s.DisplayName FROM audit.Source AS s
            WHERE s.Enabled = 1 OR EXISTS (SELECT 1 FROM audit.OperationDaily AS d WHERE d.SourceKey = s.SourceKey)
            ORDER BY s.SortOrder, s.SourceKey
            """);

    /// <summary>Every source, on or off, with records or without: for the Admin pages.</summary>
    public Task<List<(string SourceKey, string DisplayName)>> AllSourceNamesAsync() =>
        db.QueryAsync<(string, string)>("SELECT SourceKey, DisplayName FROM audit.Source ORDER BY SortOrder, SourceKey");

    /// <summary>
    /// The sources the search offers that are kept shorter than the database's retention, so the pages can say so.
    /// Empty when none is, and when the database is from before a source could have its own retention.
    /// </summary>
    public async Task<List<OwnRetention>> OwnRetentionsAsync()
    {
        try
        {
            return await db.QueryAsync<OwnRetention>("""
                SELECT s.SourceKey, s.DisplayName, s.RetentionDays AS Days
                FROM audit.Source AS s
                WHERE s.RetentionDays >= 1 AND s.RetentionDays < DATEDIFF(DAY, audit.RetentionCutoffUtc(), SYSUTCDATETIME())
                  AND (s.Enabled = 1 OR EXISTS (SELECT 1 FROM audit.OperationDaily AS d WHERE d.SourceKey = s.SourceKey))
                ORDER BY s.SortOrder, s.SourceKey
                """, timeout: 10);
        }
        catch (Microsoft.Data.SqlClient.SqlException) { return []; }
    }

    /// <summary>"Records are kept 180 days (Exchange Online 30, Microsoft Entra ID 90)": the sentence Search and Health show.</summary>
    public static string KeptSentence(int days, IReadOnlyCollection<OwnRetention> own) =>
        own.Count == 0 ? $"Records are kept {days} days."
        : $"Records are kept {days} days ({string.Join(", ", own.Select(o => $"{o.DisplayName} {o.Days}"))}).";

    /// <summary>The sentence itself, read from the database: for a page that has no model of its own to ask.</summary>
    public async Task<string> KeptSentenceAsync(int days) => KeptSentence(days, await OwnRetentionsAsync());

    /// <summary>Every value seen in each source's JSON, at any depth, with its table and column.</summary>
    public Task<List<ShredFieldRow>> ShredFieldsAsync() => db.QueryAsync<ShredFieldRow>("""
        SELECT f.SourceKey, t.TableName, t.Element AS ListElement, f.Element, f.ColumnName, f.Status, f.Reason,
               f.FirstSeenUtc, f.LastSeenUtc, f.TimesSeen
        FROM audit.ShredField AS f
        JOIN audit.ShredTable AS t ON t.TableId = f.TableId
        ORDER BY f.SourceKey, t.TableId, f.Element
        """);

    /// <summary>The lists that got no table of their own (past MaxShredTables).</summary>
    public Task<List<ShredTableRow>> ShredTablesWithoutTableAsync() => db.QueryAsync<ShredTableRow>("""
        SELECT SourceKey, Element, TableName, Status, FirstSeenUtc, TimesSeen
        FROM audit.ShredTable WHERE Status <> 'Table' ORDER BY SourceKey, Element
        """);

    /// <summary>The values a search can name: those with a column, by source.</summary>
    public Task<List<(string SourceKey, string Element)>> SearchableFieldsAsync() =>
        db.QueryAsync<(string, string)>("SELECT SourceKey, Element FROM audit.ShredField WHERE Status = 'Column' ORDER BY SourceKey, Element");

    public async Task<List<SourceRow>> SourcesAsync(bool withCounts)
    {
        var rows = await db.QueryAsync<SourceRow>("""
            SELECT s.SourceKey, s.DisplayName, s.Services, s.RecordTypes, s.Operations, s.RequiredService, s.ExcludePersonalSites, s.Enabled, s.Note,
                   s.RetentionDays, s.SkipToUtc, CAST(CASE WHEN l.LoadId IS NULL THEN 0 ELSE 1 END AS BIT) AS EverMerged,
                   l.RangeEndUtc AS DataEndsUtc, l.MergedUtc AS LastMergedUtc, l.RowsAdded AS LastAdded,
                   l.RowsAlreadyLoaded AS LastAlreadyLoaded, l.RowsExcluded AS LastExcluded, l.RowsExpired AS LastExpired, l.Searches AS LastSearches
            FROM audit.Source AS s
            OUTER APPLY (SELECT TOP (1) * FROM audit.Load AS x WHERE x.SourceKey = s.SourceKey AND x.MergedUtc IS NOT NULL ORDER BY x.LoadId DESC) AS l
            ORDER BY s.SortOrder, s.SourceKey
            """);
        if (withCounts) await AddCountsAsync(rows, timeout: 120);
        return rows;
    }

    /// <summary>Fills in each source's records held, oldest and newest. Throws when the database does not answer in time.</summary>
    public async Task AddCountsAsync(List<SourceRow> rows, int timeout)
    {
        var counts = await db.QueryAsync<(string SourceKey, long Records, DateTime? OldestUtc, DateTime? NewestUtc)>("EXEC app.usp_RecordCounts", timeout: timeout);
        foreach (var r in rows)
        {
            var c = counts.FirstOrDefault(x => x.SourceKey == r.SourceKey);
            (r.Records, r.OldestUtc, r.NewestUtc) = (c.Records, c.OldestUtc, c.NewestUtc);
        }
    }

    /// <summary>The days back a source that has never been loaded starts when it is switched on: the intake rule for a first load.</summary>
    public const int FirstLoadIntakeDays = 7;
    /// <summary>The most days of retention a change may set without an override: the intake rule.</summary>
    public const int RetentionIntakeDays = 30;

    /// <summary>
    /// Switches a source on or off. One switched on that has never merged a load starts a week back, on the hour
    /// (or FirstLoadDays back where that is less, or later where it is already set to): Exchange or Entra ID from the retention boundary would be months
    /// of a large service. One that has been loaded carries on from where its data ends.
    /// </summary>
    public Task SetSourceEnabledAsync(string key, bool enabled, string by) => enabled
        ? db.ExecuteAsync($"""
            DECLARE @first INT = audit.SettingInt(N'FirstLoadDays', 0);
            DECLARE @to DATETIME2(0) = DATEADD(DAY, -CASE WHEN @first BETWEEN 1 AND {FirstLoadIntakeDays} THEN @first ELSE {FirstLoadIntakeDays} END, DATEADD(HOUR, DATEDIFF(HOUR, 0, SYSUTCDATETIME()), 0));
            UPDATE s
            SET Enabled = 1,
                SkipToUtc = CASE WHEN NOT EXISTS (SELECT 1 FROM audit.Load AS l WHERE l.SourceKey = s.SourceKey AND l.MergedUtc IS NOT NULL)
                                      AND (s.SkipToUtc IS NULL OR s.SkipToUtc < @to) THEN @to ELSE s.SkipToUtc END,
                UpdatedUtc = SYSUTCDATETIME(), UpdatedBy = @by
            FROM audit.Source AS s
            WHERE s.SourceKey = @key AND s.Enabled = 0;
            """, new { key, by })
        : db.ExecuteAsync("UPDATE audit.Source SET Enabled = 0, UpdatedUtc = SYSUTCDATETIME(), UpdatedBy = @by WHERE SourceKey = @key", new { key, by });

    /// <summary>A source's own retention in days; null: as long as the database's setting.</summary>
    public Task SetSourceRetentionAsync(string key, int? days, string by) =>
        db.ExecuteAsync("UPDATE audit.Source SET RetentionDays = @days, UpdatedUtc = SYSUTCDATETIME(), UpdatedBy = @by WHERE SourceKey = @key", new { key, days, by });

    /// <summary>
    /// About how many records a shorter retention would delete, by source, most first: those of one source, or for the
    /// database's own setting those of every source not kept as short already. From the daily counts, a small table,
    /// never the records: the days before the boundary's day whole, and that day by the share of it that is past.
    /// NOLOCK, because a merge holds rows of the counts until it commits and the page must not wait for it; a count
    /// said as "about" may be off by what that merge adds. Null when it cannot be read in time.
    /// </summary>
    public async Task<List<RecordsPast>?> RecordsPastAsync(DateTime cutoffUtc, int days, string? source)
    {
        try
        {
            return await db.QueryAsync<RecordsPast>("""
                SELECT d.SourceKey, CAST(CEILING(SUM(CASE WHEN d.Day < @day THEN CAST(d.Records AS FLOAT) ELSE d.Records * @share END)) AS BIGINT) AS Records
                FROM audit.OperationDaily AS d WITH (NOLOCK)
                LEFT JOIN audit.Source AS s WITH (NOLOCK) ON s.SourceKey = d.SourceKey
                WHERE d.Day <= @day AND (d.SourceKey = @source OR (@source IS NULL AND (s.RetentionDays IS NULL OR s.RetentionDays > @days)))
                GROUP BY d.SourceKey
                HAVING SUM(d.Records) > 0
                ORDER BY Records DESC, d.SourceKey
                """, new { day = cutoffUtc.Date, share = cutoffUtc.TimeOfDay.TotalDays, days, source }, timeout: 5);
        }
        catch (Microsoft.Data.SqlClient.SqlException) { return null; }
        catch (InvalidOperationException) { return null; }   // the connection pool, when every connection waits
    }

    public Task SetSourcePersonalSitesAsync(string key, bool exclude, string by) =>
        db.ExecuteAsync("UPDATE audit.Source SET ExcludePersonalSites = @exclude, UpdatedUtc = SYSUTCDATETIME(), UpdatedBy = @by WHERE SourceKey = @key", new { key, exclude, by });

    public Task<List<RuleRow>> RulesAsync() =>
        db.QueryAsync<RuleRow>("SELECT RuleId, SourceKey, Field, MatchValue, Enabled, Note, UpdatedUtc, UpdatedBy FROM audit.ExclusionRule ORDER BY RuleId");

    public Task AddRuleAsync(string? source, string field, string value, string? note, string by) => db.ExecuteAsync(
        "INSERT INTO audit.ExclusionRule (SourceKey, Field, MatchValue, Note, UpdatedBy) VALUES (@source, @field, @value, @note, @by)", new { source, field, value, note, by });

    public Task SetRuleEnabledAsync(int id, bool enabled, string by) =>
        db.ExecuteAsync("UPDATE audit.ExclusionRule SET Enabled = @enabled, UpdatedUtc = SYSUTCDATETIME(), UpdatedBy = @by WHERE RuleId = @id", new { id, enabled, by });

    public Task DeleteRuleAsync(int id) => db.ExecuteAsync("DELETE FROM audit.ExclusionRule WHERE RuleId = @id", new { id });

    public Task<List<GrantRow>> GrantsAsync() =>
        db.QueryAsync<GrantRow>("SELECT GrantId, PrincipalSid, PrincipalName, PrincipalType, Role, GrantedBy, GrantedUtc FROM app.RoleGrant ORDER BY Role, PrincipalName");

    /// <summary>Adds the grant unless that SID holds the role already; a leader's own grant and one to their organization are two things. Returns whether a row was added.</summary>
    public async Task<bool> AddGrantAsync(string sid, string name, string type, string role, string by) => await db.ExecuteAsync("""
        INSERT INTO app.RoleGrant (PrincipalSid, PrincipalName, PrincipalType, Role, GrantedBy)
        SELECT @sid, @name, @type, @role, @by
        WHERE NOT EXISTS (SELECT 1 FROM app.RoleGrant WITH (UPDLOCK, HOLDLOCK) WHERE PrincipalSid = @sid AND Role = @role
                          AND (PrincipalType = @type OR (PrincipalType <> 'Org' AND @type <> 'Org')))
        """, new { sid, name, type, role, by }) > 0;

    public Task<GrantRow?> GrantAsync(int id) => Single<GrantRow>("SELECT GrantId, PrincipalSid, PrincipalName, PrincipalType, Role, GrantedBy, GrantedUtc FROM app.RoleGrant WHERE GrantId = @id", new { id });

    public Task DeleteGrantAsync(int id) => db.ExecuteAsync("DELETE FROM app.RoleGrant WHERE GrantId = @id", new { id });

    public Task<List<RunRow>> RunsAsync() =>
        db.QueryAsync<RunRow>("SELECT TOP (15) RunId, StartedUtc, EndedUtc, Status, FailedStep, Detail, Host, CertificateExpiresUtc FROM audit.PipelineRun ORDER BY RunId DESC");

    public const string PurgeStopSetting = "PurgeStopRequested";

    /// <summary>
    /// The last purges, whether one is running, and whether it has been asked to stop. Running is asked of the
    /// purge's own lock, which SQL Server frees when the purge's session ends however it ends: a row with no end
    /// cannot say, as the purge that wrote it may have died. A database from before the purge kept its progress
    /// gives the rows as they were.
    /// </summary>
    public async Task<PurgeBoard> PurgeBoardAsync()
    {
        List<PurgeRow> rows;
        try
        {
            rows = await db.QueryAsync<PurgeRow>("""
                SELECT TOP (10) PurgeId, StartedUtc, EndedUtc, CutoffUtc, RetentionDays, WhatIf, RecordsDeleted,
                       Phase, FieldTable, FieldTablesDone, FieldTablesTotal, FieldRowsDeleted, LastProgressUtc, Outcome, Detail, SessionId
                FROM audit.PurgeRun ORDER BY PurgeId DESC
                """, timeout: 10);
        }
        catch (Microsoft.Data.SqlClient.SqlException ex) when (ex.Number == 207)   // no such column: the database installer has not run yet
        {
            return new(await db.QueryAsync<PurgeRow>("SELECT TOP (10) PurgeId, StartedUtc, EndedUtc, CutoffUtc, RetentionDays, WhatIf, RecordsDeleted FROM audit.PurgeRun ORDER BY PurgeId DESC", timeout: 10), false, false);
        }
        var held = await PurgeLockAsync();
        var asked = held == "Purge" && await PurgeStopRequestedAsync();
        return new(rows, held == "Purge", asked, held == "Conversion");
    }

    /// <summary>
    /// What holds the purge's lock now: Purge, Conversion or None. The conversion of a field table holds that lock so
    /// that no purge starts, and a lock of its own (AuditSearch.Convert) that tells the two apart. Any user of the
    /// database may ask.
    /// </summary>
    async Task<string> PurgeLockAsync() => await db.ScalarAsync<string?>("""
        SELECT CASE WHEN APPLOCK_TEST(N'public', N'AuditSearch.Convert', N'Exclusive', N'Session') = 0 THEN 'Conversion'
                    WHEN APPLOCK_TEST(N'public', N'AuditSearch.Purge', N'Exclusive', N'Session') = 0 THEN 'Purge' ELSE 'None' END
        """, timeout: 5) ?? "None";

    /// <summary>Whether a purge is running now: a field table's conversion, which holds the same lock, is not one.</summary>
    public async Task<bool> PurgeRunningAsync() => await PurgeLockAsync() == "Purge";

    public async Task<bool> PurgeStopRequestedAsync() =>
        await db.ScalarAsync<int?>("SELECT 1 FROM audit.PipelineSetting WHERE Name = N'PurgeStopRequested' AND TRY_CONVERT(BIT, Value) = 1", timeout: 5) == 1;

    /// <summary>What each source's last merged load left out, by reason.</summary>
    public Task<List<ExclusionRow>> LastExclusionsAsync() => db.QueryAsync<ExclusionRow>("""
        SELECT l.SourceKey, l.LoadId, x.Reason, x.Records
        FROM audit.LoadExclusion AS x
        JOIN audit.Load AS l ON l.LoadId = x.LoadId
        WHERE l.LoadId IN (SELECT MAX(LoadId) FROM audit.Load WHERE MergedUtc IS NOT NULL GROUP BY SourceKey)
        ORDER BY l.SourceKey, x.Records DESC
        """);

    /// <summary>The last merged loads, newest first, with what the pace table needs.</summary>
    public Task<List<LoadPaceRow>> LoadPaceAsync() => db.QueryAsync<LoadPaceRow>("""
        SELECT TOP (12) LoadId, SourceKey, MergedUtc, CAST(ISNULL(RowsStaged, 0) AS BIGINT) AS Records,
               CAST(DATEDIFF(MINUTE, RangeStartUtc, RangeEndUtc) / 60.0 AS DECIMAL(18, 2)) AS DataHours,
               CAST(DATEDIFF(MINUTE, StartedUtc, MergedUtc) AS BIGINT) AS ElapsedMinutes,
               CAST(ISNULL(Searches, 0) AS BIGINT) AS Searches
        FROM audit.Load WHERE MergedUtc IS NOT NULL ORDER BY LoadId DESC
        """, timeout: 10);

    /// <summary>The database's own files. Read from the database itself, so it needs no right on the server.</summary>
    public Task<List<DatabaseFileRow>> DatabaseFilesAsync() => db.QueryAsync<DatabaseFileRow>("""
        SELECT name AS Name, CAST(type_desc AS NVARCHAR(16)) AS Type, CAST(size AS BIGINT) / 128 AS SizeMB,
               CAST(ISNULL(FILEPROPERTY(name, 'SpaceUsed'), 0) AS BIGINT) / 128 AS UsedMB,
               CASE WHEN is_percent_growth = 0 THEN CAST(CEILING(growth / 128.0) AS BIGINT) ELSE 0 END AS GrowthMB,
               CASE WHEN is_percent_growth = 1 THEN CAST(growth AS BIGINT) ELSE 0 END AS GrowthPercent
        FROM sys.database_files WHERE type_desc IN (N'ROWS', N'LOG') ORDER BY type_desc DESC, file_id
        """, timeout: 10);

    public Task<PendingLoad?> PendingLoadAsync() =>
        Single<PendingLoad>("SELECT TOP (1) LoadId, SourceKey, RangeStartUtc, RangeEndUtc, StartedUtc, DownloadedUtc, MergeStartedUtc, MergeStep, MergeStepUtc FROM audit.Load WHERE MergedUtc IS NULL ORDER BY LoadId", null, timeout: 10);

    /// <summary>The pipeline run recorded as under way, when it started in the last week: an older one died without saying so.</summary>
    public Task<RunningRun?> RunningRunAsync() =>
        Single<RunningRun>("SELECT TOP (1) RunId, StartedUtc, Host FROM audit.PipelineRun WHERE Status = 'Running' AND StartedUtc > DATEADD(DAY, -7, SYSUTCDATETIME()) ORDER BY RunId DESC", null, timeout: 10);

    public Task<LoadProgress?> LoadProgressAsync(DateTime rangeStartUtc, DateTime rangeEndUtc) => Single<LoadProgress>("""
        SELECT COUNT(CASE WHEN Status <> 'Split' THEN 1 END) AS Windows,
               COUNT(CASE WHEN Status = 'Submitted' THEN 1 END) AS Searching,
               COUNT(CASE WHEN Status IN ('Ready', 'Downloading', 'Loaded') THEN 1 END) AS Done,
               /* What a search brought once it is loaded; until then Microsoft's count, brought down to the share of its
                  counts this source's downloads come to (the load keeps it), so "found" and "written" meet at the end. */
               ISNULL(SUM(CASE WHEN Status = 'Loaded' THEN ISNULL(RowsLoaded, ApproxRecords)
                               WHEN Status IN ('Ready', 'Downloading') THEN CAST(ROUND(ApproxRecords * r.Ratio, 0) AS BIGINT) END), 0) AS RecordsFound,
               ISNULL(SUM(CASE WHEN Status = 'Loaded' THEN RowsLoaded END), 0) AS RowsWritten,
               CAST(ISNULL(SUM(CASE WHEN Status = 'Loaded' THEN DATEDIFF(MINUTE, StartUtc, EndUtc) END), 0) / 60.0 AS DECIMAL(18, 2)) AS HoursLoaded,
               CAST(DATEDIFF(MINUTE, @s, @e) / 60.0 * (SELECT CASE WHEN COUNT(DISTINCT ISNULL(Lane, '')) > 0 THEN COUNT(DISTINCT ISNULL(Lane, '')) ELSE 1 END FROM audit.LoadWindow) AS DECIMAL(18, 2)) AS HoursTotal,   -- once for each record type searched on its own
               MIN(CASE WHEN Status = 'Submitted' THEN SubmittedUtc END) AS OldestSearchUtc,
               MAX(UpdatedUtc) AS LastChangeUtc,
               COUNT(CASE WHEN Status = 'Pending' THEN 1 END) AS Waiting,
               COUNT(CASE WHEN Status = 'Loaded' THEN 1 END) AS Loaded,
               COUNT(CASE WHEN Status = 'Failed' THEN 1 END) AS Failed,
               COUNT(CASE WHEN Status = 'Loaded' AND MergedAttempt = Attempts THEN 1 END) AS Merged,   -- merged while the load still downloads
               ISNULL(SUM(CASE WHEN Status = 'Loaded' AND MergedAttempt = Attempts THEN RowsLoaded END), 0) AS RowsMerged,
               ISNULL(SUM(CASE WHEN Status IN ('Ready', 'Downloading', 'Loaded') THEN ApproxRecords END), 0) AS Reported,   -- Microsoft's own counts, as given
               ISNULL(SUM(CASE WHEN Status = 'Loaded' AND CompletedUtc >= DATEADD(MINUTE, -60, SYSUTCDATETIME()) THEN RowsLoaded END), 0) AS RecentRows,
               MIN(CASE WHEN Status = 'Loaded' THEN CompletedUtc END) AS FirstLoadedUtc,
               ISNULL(SUM(Submissions), 0) AS Submissions
        FROM audit.LoadWindow
        CROSS JOIN (SELECT ISNULL((SELECT TOP (1) CASE WHEN TRY_CAST(s.Value AS FLOAT) BETWEEN 0.4 AND 1 THEN TRY_CAST(s.Value AS FLOAT) END
                                   FROM audit.PipelineSetting AS s
                                   WHERE s.Name = N'ReportedCountRatio.' + (SELECT TOP (1) l.SourceKey FROM audit.Load AS l WHERE l.MergedUtc IS NULL ORDER BY l.LoadId)), 1.0) AS Ratio) AS r
        """, new { s = rangeStartUtc, e = rangeEndUtc }, timeout: 10);

    public Task<int> SearchesLast24hAsync() =>
        db.ScalarAsync<int>("SELECT (SELECT COUNT(*) FROM audit.SearchSubmission WHERE SubmittedUtc >= DATEADD(HOUR, -24, SYSUTCDATETIME())) + (SELECT ISNULL(SUM(Submissions), 0) FROM audit.LoadWindow WHERE SubmittedUtc >= DATEADD(HOUR, -24, SYSUTCDATETIME()))");

    public Task<List<LogRow>> LogAsync(string? user, string? action, int page, int size) => db.QueryAsync<LogRow>("""
        SELECT LogId, AtUtc, UserName, Action, Path, Detail, Records, ClientIp
        FROM app.AccessLog
        WHERE (@user IS NULL OR UserName LIKE @user + N'%') AND (@action IS NULL OR Action = @action)
        ORDER BY LogId DESC
        OFFSET @skip ROWS FETCH NEXT @size ROWS ONLY
        OPTION (RECOMPILE)
        """, new { user, action, skip = (Math.Clamp(page, 1, 100000) - 1) * size, size });

    public async Task<(int MaxColumns, int MaxTables)> ShredLimitsAsync() =>
        (await db.QueryAsync<(int, int)>("SELECT MaxColumns, MaxTables FROM audit.ShredLimits()")).FirstOrDefault((400, 50));

    /* ---- Saved searches: each person's own, by SID ------------------------- */

    public Task<List<SavedSearchRow>> SavedSearchesAsync(string sid) => db.QueryAsync<SavedSearchRow>(
        "SELECT SavedSearchId, Name, Query, CreatedUtc FROM app.SavedSearch WHERE OwnerSid = @sid ORDER BY Name", new { sid });

    /// <summary>Saves under the name, replacing a search of this person's with the same name.</summary>
    public Task SaveSearchAsync(string sid, string name, string query) => db.ExecuteAsync("""
        MERGE app.SavedSearch WITH (HOLDLOCK) AS t
        USING (SELECT @sid AS OwnerSid, @name AS Name) AS s ON t.OwnerSid = s.OwnerSid AND t.Name = s.Name
        WHEN MATCHED THEN UPDATE SET Query = @query, CreatedUtc = SYSUTCDATETIME()
        WHEN NOT MATCHED THEN INSERT (OwnerSid, Name, Query) VALUES (@sid, @name, @query);
        """, new { sid, name, query });

    /// <summary>Deletes one of this person's saved searches; another person's id deletes nothing.</summary>
    public Task DeleteSavedSearchAsync(string sid, int id) =>
        db.ExecuteAsync("DELETE FROM app.SavedSearch WHERE SavedSearchId = @id AND OwnerSid = @sid", new { id, sid });

    /* ---- The catalog: an admin's change is marked Edited, so a re-run of the installer keeps it ---- */

    public Task<List<OperationHeld>> OperationsHeldAsync() =>
        db.QueryAsync<OperationHeld>("EXEC app.usp_ListOperations");

    public Task<List<FilterAdminRow>> FiltersAdminAsync() => db.QueryAsync<FilterAdminRow>(
        "SELECT FilterId, SourceKey, Category, Label, Element, Match, SortOrder, Confirmed, Edited, Hidden FROM app.InteractionFilter ORDER BY SourceKey, Category, SortOrder, Label");

    /// <summary>Names an operation, or renames it: its kind, its name, its sentence.</summary>
    public Task SetInteractionAsync(string source, string operation, string category, string name, string? sentence, string by) => CatalogChange(db.ExecuteAsync("""
        MERGE app.Interaction WITH (HOLDLOCK) AS t
        USING (SELECT @source AS SourceKey, @operation AS Operation) AS s ON t.SourceKey = s.SourceKey AND t.Operation = s.Operation
        WHEN MATCHED THEN UPDATE SET Category = @category, Name = @name, Sentence = @sentence, Confirmed = 1, Edited = 1,
                                     UpdatedUtc = SYSUTCDATETIME(), UpdatedBy = @by
        WHEN NOT MATCHED THEN INSERT (SourceKey, Operation, Category, Name, Sentence, Confirmed, Edited, UpdatedBy)
                              VALUES (@source, @operation, @category, @name, @sentence, 1, 1, @by);
        """, new { source, operation, category, name, sentence, by }));

    /// <summary>
    /// Leaves an activity out of the site's lists, or offers it again. Its records are found and named as before.
    /// Marked Edited, so a re-run of the installer keeps it. Returns whether the catalog names that activity.
    /// </summary>
    public async Task<bool> SetInteractionHiddenAsync(string source, string operation, bool hidden, string by)
    {
        try
        {
            return await db.ExecuteAsync(
                "UPDATE app.Interaction SET Hidden = @hidden, Edited = 1, UpdatedUtc = SYSUTCDATETIME(), UpdatedBy = @by WHERE SourceKey = @source AND Operation = @operation",
                new { source, operation, hidden, by }) > 0;
        }
        finally { catalogCache.Invalidate(); }
    }

    /// <summary>Adds a filter to a kind's list, or changes the one with that label.</summary>
    public Task AddFilterAsync(string source, string category, string label, string element, string match, int sortOrder) => CatalogChange(db.ExecuteAsync("""
        IF NOT EXISTS (SELECT 1 FROM app.InteractionFilter WITH (UPDLOCK, HOLDLOCK) WHERE SourceKey = @source AND Category = @category AND Label = @label)
            INSERT INTO app.InteractionFilter (SourceKey, Category, Label, Element, Match, SortOrder, Confirmed, Edited)
            VALUES (@source, @category, @label, @element, @match, @sortOrder, 1, 1);
        ELSE
            UPDATE app.InteractionFilter SET Element = @element, Match = @match, SortOrder = @sortOrder, Edited = 1, Hidden = 0, Confirmed = 1
            WHERE SourceKey = @source AND Category = @category AND Label = @label;
        """, new { source, category, label, element, match, sortOrder }));

    /// <summary>Takes a filter off the form, or puts it back. Kept as a row, so a re-run of the installer does not restore it.</summary>
    public Task SetFilterHiddenAsync(int id, bool hidden) =>
        CatalogChange(db.ExecuteAsync("UPDATE app.InteractionFilter SET Hidden = @hidden, Edited = 1 WHERE FilterId = @id", new { id, hidden }));

    public Task SetLabelAsync(string source, string element, string label) => CatalogChange(db.ExecuteAsync("""
        MERGE app.FieldLabel WITH (HOLDLOCK) AS t
        USING (SELECT @source AS SourceKey, CAST(HASHBYTES('SHA2_256', CAST(@element AS NVARCHAR(1200)) COLLATE Latin1_General_100_BIN2) AS BINARY(32)) AS ElementHash) AS s
            ON t.SourceKey = s.SourceKey AND t.ElementHash = s.ElementHash
        WHEN MATCHED THEN UPDATE SET Label = @label, Edited = 1
        WHEN NOT MATCHED THEN INSERT (SourceKey, Element, Label, Edited) VALUES (@source, @element, @label, 1);
        """, new { source, element, label }));

    public Task SetValueLabelAsync(string source, string element, string value, string label) => CatalogChange(db.ExecuteAsync("""
        MERGE app.ValueLabel WITH (HOLDLOCK) AS t
        USING (SELECT @source AS SourceKey, CAST(HASHBYTES('SHA2_256', CAST(@element AS NVARCHAR(1200)) COLLATE Latin1_General_100_BIN2) AS BINARY(32)) AS ElementHash, @value AS Value) AS s
            ON t.SourceKey = s.SourceKey AND t.ElementHash = s.ElementHash AND t.Value = s.Value COLLATE Latin1_General_100_BIN2
        WHEN MATCHED THEN UPDATE SET Label = @label, Edited = 1
        WHEN NOT MATCHED THEN INSERT (SourceKey, Element, Value, Label, Edited) VALUES (@source, @element, @value, @label, 1);
        """, new { source, element, value, label }));

    /// <summary>A change to the catalog: the kept copy is dropped once it is made, so the next page reads it again.</summary>
    async Task CatalogChange(Task change)
    {
        try { await change; }
        finally { catalogCache.Invalidate(); }
    }

    async Task<T?> Single<T>(string sql, object? args, int timeout = 60) => (await db.QueryAsync<T>(sql, args, timeout)).FirstOrDefault();

    /// <summary>
    /// The SID behind a name typed on the Access page (DOMAIN\name of a user or a group), or the value itself when it
    /// is a SID already. Null when Windows knows no such account. A grant is stored against the SID.
    /// </summary>
    public static (string Sid, string Name)? Resolve(string input)
    {
        input = input.Trim();
        if (input.StartsWith("S-1-", StringComparison.OrdinalIgnoreCase))
        {
            if (!System.Text.RegularExpressions.Regex.IsMatch(input, @"^S-1-\d+(-\d+){1,14}$", System.Text.RegularExpressions.RegexOptions.IgnoreCase)) return null;
            var name = input;
            if (OperatingSystem.IsWindows())
            {
                try { name = new SecurityIdentifier(input).Translate(typeof(NTAccount)).Value; }
                catch (Exception ex) when (ex is IdentityNotMappedException or ArgumentException or SystemException) { }
            }
            return (input.ToUpperInvariant(), name);
        }
        if (!OperatingSystem.IsWindows()) return null;
        try
        {
            var account = new NTAccount(input);
            var sid = (SecurityIdentifier)account.Translate(typeof(SecurityIdentifier));
            return (sid.Value, sid.Translate(typeof(NTAccount)).Value);
        }
        catch (Exception ex) when (ex is IdentityNotMappedException or ArgumentException or SystemException) { return null; }
    }
}
