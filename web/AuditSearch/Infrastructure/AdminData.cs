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
}

public sealed record RuleRow(int RuleId, string? SourceKey, string Field, string MatchValue, bool Enabled, string? Note, DateTime UpdatedUtc, string UpdatedBy);
public sealed record GrantRow(int GrantId, string PrincipalSid, string PrincipalName, string PrincipalType, string Role, string GrantedBy, DateTime GrantedUtc);
public sealed record RunRow(int RunId, DateTime StartedUtc, DateTime? EndedUtc, string Status, string? FailedStep, string? Detail, string? Host, DateTime? CertificateExpiresUtc);
public sealed record ShredFieldRow(string SourceKey, string TableName, string ListElement, string Element, string? ColumnName, string Status, string? Reason, DateTime FirstSeenUtc, DateTime LastSeenUtc, long TimesSeen);
public sealed record ShredTableRow(string SourceKey, string Element, string? TableName, string Status, DateTime FirstSeenUtc, long TimesSeen);
public sealed record PurgeRow(int PurgeId, DateTime StartedUtc, DateTime? EndedUtc, DateTime CutoffUtc, int RetentionDays, bool WhatIf, long? RecordsDeleted);
public sealed record ExclusionRow(string SourceKey, int LoadId, string Reason, long Records);
public sealed record LogRow(long LogId, DateTime AtUtc, string UserName, string Action, string Path, string? Detail, int? Records, string? ClientIp);
public sealed record PendingLoad(int LoadId, string SourceKey, DateTime RangeStartUtc, DateTime RangeEndUtc, DateTime StartedUtc, DateTime? DownloadedUtc);

/// <summary>What the Admin pages read and change. Every change is written to the access log by the page that makes it.</summary>
public sealed class AdminData(Db db)
{
    public async Task<string> SettingAsync(string name, string fallback) =>
        await db.ScalarAsync<string?>("SELECT Value FROM audit.PipelineSetting WHERE Name = @name", new { name }) ?? fallback;

    public Task SetSettingAsync(string name, string value, string by) => db.ExecuteAsync("""
        MERGE audit.PipelineSetting WITH (HOLDLOCK) AS t
        USING (SELECT @name AS Name, @value AS Value) AS s ON t.Name = s.Name
        WHEN MATCHED THEN UPDATE SET Value = s.Value, UpdatedUtc = SYSUTCDATETIME(), UpdatedBy = @by
        WHEN NOT MATCHED THEN INSERT (Name, Value, UpdatedBy) VALUES (s.Name, s.Value, @by);
        """, new { name, value, by });

    public async Task<ReportingZone> ZoneAsync() => ReportingZone.From(await db.ScalarAsync<string?>("SELECT audit.ReportingTimeZone()"));

    public Task<int> RetentionDaysAsync() => db.ScalarAsync<int>("SELECT DATEDIFF(DAY, audit.RetentionCutoffUtc(), SYSUTCDATETIME())");

    public Task<List<(string SourceKey, string DisplayName)>> SourceNamesAsync() =>
        db.QueryAsync<(string, string)>("SELECT SourceKey, DisplayName FROM audit.Source ORDER BY SortOrder, SourceKey");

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
            SELECT s.SourceKey, s.DisplayName, s.Services, s.RecordTypes, s.Operations, s.RequiredService, s.Enabled, s.Note,
                   l.RangeEndUtc AS DataEndsUtc, l.MergedUtc AS LastMergedUtc, l.RowsAdded AS LastAdded,
                   l.RowsAlreadyLoaded AS LastAlreadyLoaded, l.RowsExcluded AS LastExcluded, l.RowsExpired AS LastExpired, l.Searches AS LastSearches
            FROM audit.Source AS s
            OUTER APPLY (SELECT TOP (1) * FROM audit.Load AS x WHERE x.SourceKey = s.SourceKey AND x.MergedUtc IS NOT NULL ORDER BY x.LoadId DESC) AS l
            ORDER BY s.SortOrder, s.SourceKey
            """);
        if (withCounts)
        {
            var counts = await db.QueryAsync<(string SourceKey, long Records, DateTime? OldestUtc, DateTime? NewestUtc)>("EXEC app.usp_RecordCounts", timeout: 120);
            foreach (var r in rows)
            {
                var c = counts.FirstOrDefault(x => x.SourceKey == r.SourceKey);
                (r.Records, r.OldestUtc, r.NewestUtc) = (c.Records, c.OldestUtc, c.NewestUtc);
            }
        }
        return rows;
    }

    public Task SetSourceEnabledAsync(string key, bool enabled, string by) =>
        db.ExecuteAsync("UPDATE audit.Source SET Enabled = @enabled, UpdatedUtc = SYSUTCDATETIME(), UpdatedBy = @by WHERE SourceKey = @key", new { key, enabled, by });

    public Task<List<RuleRow>> RulesAsync() =>
        db.QueryAsync<RuleRow>("SELECT RuleId, SourceKey, Field, MatchValue, Enabled, Note, UpdatedUtc, UpdatedBy FROM audit.ExclusionRule ORDER BY RuleId");

    public Task AddRuleAsync(string? source, string field, string value, string? note, string by) => db.ExecuteAsync(
        "INSERT INTO audit.ExclusionRule (SourceKey, Field, MatchValue, Note, UpdatedBy) VALUES (@source, @field, @value, @note, @by)", new { source, field, value, note, by });

    public Task SetRuleEnabledAsync(int id, bool enabled, string by) =>
        db.ExecuteAsync("UPDATE audit.ExclusionRule SET Enabled = @enabled, UpdatedUtc = SYSUTCDATETIME(), UpdatedBy = @by WHERE RuleId = @id", new { id, enabled, by });

    public Task DeleteRuleAsync(int id) => db.ExecuteAsync("DELETE FROM audit.ExclusionRule WHERE RuleId = @id", new { id });

    public Task<List<GrantRow>> GrantsAsync() =>
        db.QueryAsync<GrantRow>("SELECT GrantId, PrincipalSid, PrincipalName, PrincipalType, Role, GrantedBy, GrantedUtc FROM app.RoleGrant ORDER BY Role, PrincipalName");

    /// <summary>Adds the grant unless that SID holds the role already. Returns whether a row was added.</summary>
    public async Task<bool> AddGrantAsync(string sid, string name, string type, string role, string by) => await db.ExecuteAsync("""
        INSERT INTO app.RoleGrant (PrincipalSid, PrincipalName, PrincipalType, Role, GrantedBy)
        SELECT @sid, @name, @type, @role, @by
        WHERE NOT EXISTS (SELECT 1 FROM app.RoleGrant WITH (UPDLOCK, HOLDLOCK) WHERE PrincipalSid = @sid AND Role = @role)
        """, new { sid, name, type, role, by }) > 0;

    public Task<GrantRow?> GrantAsync(int id) => Single<GrantRow>("SELECT GrantId, PrincipalSid, PrincipalName, PrincipalType, Role, GrantedBy, GrantedUtc FROM app.RoleGrant WHERE GrantId = @id", new { id });

    public Task DeleteGrantAsync(int id) => db.ExecuteAsync("DELETE FROM app.RoleGrant WHERE GrantId = @id", new { id });

    public Task<List<RunRow>> RunsAsync() =>
        db.QueryAsync<RunRow>("SELECT TOP (15) RunId, StartedUtc, EndedUtc, Status, FailedStep, Detail, Host, CertificateExpiresUtc FROM audit.PipelineRun ORDER BY RunId DESC");

    public Task<List<PurgeRow>> PurgesAsync() =>
        db.QueryAsync<PurgeRow>("SELECT TOP (10) PurgeId, StartedUtc, EndedUtc, CutoffUtc, RetentionDays, WhatIf, RecordsDeleted FROM audit.PurgeRun ORDER BY PurgeId DESC");

    /// <summary>What each source's last merged load left out, by reason.</summary>
    public Task<List<ExclusionRow>> LastExclusionsAsync() => db.QueryAsync<ExclusionRow>("""
        SELECT l.SourceKey, l.LoadId, x.Reason, x.Records
        FROM audit.LoadExclusion AS x
        JOIN audit.Load AS l ON l.LoadId = x.LoadId
        WHERE l.LoadId IN (SELECT MAX(LoadId) FROM audit.Load WHERE MergedUtc IS NOT NULL GROUP BY SourceKey)
        ORDER BY l.SourceKey, x.Records DESC
        """);

    public Task<PendingLoad?> PendingLoadAsync() =>
        Single<PendingLoad>("SELECT TOP (1) LoadId, SourceKey, RangeStartUtc, RangeEndUtc, StartedUtc, DownloadedUtc FROM audit.Load WHERE MergedUtc IS NULL ORDER BY LoadId", null);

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

    async Task<T?> Single<T>(string sql, object? args) => (await db.QueryAsync<T>(sql, args)).FirstOrDefault();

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
