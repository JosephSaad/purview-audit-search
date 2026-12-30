// ============================================================================
// AuditSearchEngine.cs
//
// Pipelined load of Microsoft Purview audit records into SQL Server. Taken from
// copilot-audit-backfill 3.9.16 (CopilotAuditEngine.cs); what differs is the search
// filter (a service as well as record types and operations) and the names.
//
//   planner ──(succeeded queries)──► N download streams ──(row batches)──► M SqlBulkCopy writers
//      │                                   │                                      │
//      └─ submits audit searches ahead,    └─ adaptive concurrency (AIMD),        └─ parallel bulk load
//         sized to stay under the            Retry-After honored, global            into a heap (TABLOCK /
//         per-query record cap and the       pause on 429                            BU locks)
//         daily submission budget
//
// Every window's state lives in a SQL control table, so a crash or Ctrl+C
// loses nothing: re-run and it resumes. Rows are tagged (WindowId, Attempt);
// the finalize step keeps only each window's last successful attempt.
//
// Compiled at runtime by Invoke-AuditSearchLoad.ps1 via Add-Type.
// Requires PowerShell 7.2+ (.NET 6+). Uses only in-box assemblies plus the
// System.Data.SqlClient that ships with PowerShell 7.
// ============================================================================

using System;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.Data;
using System.Data.SqlClient;
using System.Globalization;
using System.IO;
using System.IO.Compression;
using System.Linq;
using System.Net;
using System.Net.Http;
using System.Net.Http.Headers;
using System.Text;
using System.Text.Json;
using System.Threading;
using System.Threading.Channels;
using System.Threading.Tasks;

namespace AuditSearch
{
    // ------------------------------------------------------------------------
    // Options
    // ------------------------------------------------------------------------

    public sealed class EngineOptions
    {
        public string   GraphBaseUrl            { get; set; } = "https://graph.microsoft.com";
        // What one search asks for: a source's services (the record's Workload), record types and operations.
        // Any may be empty; all empty asks for every record in the tenant, which the loader refuses.
        public string[] Operations              { get; set; }
        public string[] RecordTypes             { get; set; }
        // One lane per record type: each searched on its own, with windows sized for its own volume and its own place
        // in the range. A busy type (SharePoint list operations: hundreds of thousands an hour) then gets short windows
        // while a quiet one is covered by a single search, instead of every window being sized for the busy one.
        // Null or empty: one lane, filtered by RecordTypes as set above.
        public string[] LaneRecordTypes         { get; set; }
        public string[] Services                { get; set; }
        public string   SearchNamePrefix        { get; set; } = "AuditSearch";

        // Searches already submitted in the last 24 hours by loads whose windows are gone (merged loads of this and
        // the other sources). The engine counts its budget from its window table, which a merge empties: without
        // these, five sources one after another would each start the day's count at zero.
        public DateTime[] PriorSubmissionsUtc   { get; set; }
        public DateTime RangeStartUtc           { get; set; }
        public DateTime RangeEndUtc             { get; set; }

        // Window planning. Microsoft documents a per-query cap of at least
        // 1,000,000 records; past it the query still "succeeds" but stops
        // generating records.
        public double   InitialWindowHours      { get; set; } = 24;
        // Records an hour the source's last load held, when the caller knows it (-1: not known). Known, the first
        // searches are planned from it at once; unknown, one search measures the source before any other is sent.
        public double   SeedRecordsPerHour      { get; set; } = -1;
        public double   MinWindowHours          { get; set; } = 0.25;
        public double   MaxWindowHours          { get; set; } = 168;
        // A window's pages can only be read one after another, so one big window is one stream however many are free:
        // smaller windows download side by side. Each window is also one search of the day's budget, and the budget is
        // what a big first load waits for: a search is sized to hold a million records, not half of it.
        public long     TargetRecordsPerWindow  { get; set; } = 1000000;
        public long     AssumedRecordCap        { get; set; } = 1000000;
        // The share of a search's reported count that this source's downloads usually come to, when the caller knows
        // it from the source's earlier loads (0: not known; the count is taken as it is, and each lane loads one
        // search before it sends the rest). Microsoft's count is approximate and for some sources runs high by a
        // steady share: a download is held against that share of the count, not the count itself, before its hours
        // are searched again.
        public double   ReportedCountRatio      { get; set; }
        // The same share kept by hour of the day (UTC), when the caller has it from the source's earlier loads: for
        // each of the 24 hours, what the searches of that hour reported and what was downloaded of it. Quiet hours can
        // come to nearly all of their count where busy hours of the same source come to two thirds, so a download is
        // held against the share of its own hours. Null, or an hour with little counted: the source's share stands.
        public long[]   HourCountReported       { get; set; }
        public long[]   HourCountRows           { get; set; }
        // Searches to send first, newest hours first, before the rest of the range is planned (0: none first). Their
        // counts then size the rest: for a long load whose volume the source's recent loads may not show, as on the
        // first working day after a holiday. Used only for a single lane whose volume the caller gave.
        public int      ProbeSearches           { get; set; }
        // How long the rest of the range waits for the counts of the searches sent first. A search can hang for hours
        // (QueryTimeoutMinutes, and again at each new try): after this many minutes the rest is planned from the
        // counts in hand, and the search still running is waited for like any other. 0: no limit.
        public double   ProbeWaitMinutes        { get; set; } = 60;
        // With more searches downloading than there are streams, the streams go first to the searches furthest along
        // and the others take what is left over, so searches land one after another and can be merged while the rest
        // download, where sharing the streams evenly made every search land at the end together. The same streams
        // are in use either way. False: evenly, in the order asked.
        public bool     FavorFurthestDownloads  { get; set; } = true;

        // Service limits (documented floors: 200 submissions per rolling 24h and
        // 50 queued/running queries, both tenant-wide; the portal allows 10 per user).
        public int      MaxQueriesInFlight      { get; set; } = 12;
        public int      MaxSubmissionsPer24h    { get; set; } = 150;
        public int      StatusPollSeconds       { get; set; } = 15;
        public int      QueryTimeoutMinutes     { get; set; } = 240;
        public bool     UseBetaForStatus        { get; set; } = true;
        public int      MaxWindowAttempts       { get; set; } = 4;
        public double   TokenWaitMinutes        { get; set; } = 15;   // after a 401, how long to wait for a new sign-in

        // Download streams (adaptive).
        public int      PageSize                { get; set; } = 1000;
        public int      InitialDownloadStreams  { get; set; } = 8;
        public int      MaxDownloadStreams      { get; set; } = 16;
        public int      IncreaseAfterCleanPages { get; set; } = 40;
        public double   PageTimeoutMinutes      { get; set; } = 5;    // one page, its body read through

        // SQL load.
        public int      BatchRows               { get; set; } = 2000;
        public int      SqlWriters              { get; set; } = 4;
        public int      BatchQueueCapacity      { get; set; } = 12;
    }

    // ------------------------------------------------------------------------
    // Window model
    // ------------------------------------------------------------------------

    public static class WindowStatus
    {
        public const string Pending     = "Pending";
        public const string Submitted   = "Submitted";
        public const string Ready       = "Ready";
        public const string Downloading = "Downloading";
        public const string Loaded      = "Loaded";
        public const string Split       = "Split";
        public const string Failed      = "Failed";
    }

    public sealed class AuditWindow
    {
        public long      WindowId       { get; set; }
        public long?     ParentWindowId { get; set; }
        public DateTime  StartUtc       { get; set; }
        public DateTime  EndUtc         { get; set; }
        public string    Status         { get; set; } = WindowStatus.Pending;
        public string    QueryId        { get; set; }
        public int       Attempts       { get; set; }   // download attempts; the row tag
        public int       Submissions    { get; set; }   // audit searches submitted for this window
        public long?     ApproxRecords  { get; set; }
        public long?     RowsLoaded     { get; set; }
        public DateTime? SubmittedUtc   { get; set; }
        public DateTime? CompletedUtc   { get; set; }
        public string    LastError      { get; set; }
        public string    Lane           { get; set; }   // the record type this window searches; null when the load has one lane

        // runtime only
        internal bool?   CapExceeded;
        internal long    RecordCap = -1;
        internal bool    FromFailedSearch;   // loaded from a search Microsoft marked failed that found records

        public double Hours => (EndUtc - StartUtc).TotalHours;

        public override string ToString() =>
            string.Format(CultureInfo.InvariantCulture, "#{0} {1:yyyy-MM-dd HH:mm}->{2:yyyy-MM-dd HH:mm}{3}",
                          WindowId, StartUtc, EndUtc, Lane == null ? "" : " " + Lane);

        // A half of this window, of the same lane.
        internal AuditWindow Part(DateTime start, DateTime end) =>
            new AuditWindow { ParentWindowId = WindowId, StartUtc = start, EndUtc = end, Lane = Lane };
    }

    // One download attempt of one window. Batches point at this, not at the
    // window, so late batches from an abandoned attempt can never complete a
    // newer attempt.
    public sealed class AttemptState
    {
        public readonly AuditWindow Window;
        public readonly int Attempt;
        internal int  Outstanding;   // batches queued but not yet committed
        internal int  DownloadDone;  // 1 when the last page has been queued
        internal int  Finished;      // 1 once marked Loaded (exactly once)
        internal long Rows;
        internal readonly FieldWalk Walk = new FieldWalk();   // the fields of this attempt's records, counted as they arrive

        public AttemptState(AuditWindow w, int attempt) { Window = w; Attempt = attempt; }
    }

    /// <summary>One counted path of audit.usp_DiscoverShredField's walk: the columns of its #seen.</summary>
    public sealed class FieldPath
    {
        public string TList, TEl, Path, El;
        public char Kind;
        public long Times;
    }

    /// <summary>
    /// The walk audit.usp_DiscoverShredField makes over every record's JSON, to find fields and lists it has no
    /// column or table for, made here while each record is in hand. It must count exactly what the procedure
    /// counts, so it follows the procedure's rules line for line (the names are the procedure's), and where SQL
    /// Server's answer could depend on its collation or on a length limit it stops (Declined), which leaves the
    /// window to the procedure's own walk.
    /// </summary>
    public sealed class FieldWalk
    {
        public const int MaxDepth = 16;   // audit.ShredLimits().MaxDepth: the procedure uses these counts only when they match

        sealed class Node
        {
            public string TList, TEl, Path, El;
            public int Depth;
            public bool Bad;                     // a name a JSON path cannot hold: counted, not followed
            public Dictionary<string, Node> Members;
            public Node Item;
            public long K, D, A, O, V;
        }

        readonly Node _root = new Node { TList = "", TEl = "", Path = "$", El = "", Depth = 0 };
        readonly List<Node> _all = new List<Node>();

        public bool Declined { get; private set; }

        public void Add(JsonElement auditData)
        {
            if (Declined || auditData.ValueKind != JsonValueKind.Object) return;
            try { Walk(_root, auditData); }
            catch (InvalidOperationException) { Declined = true; }   // a name that is not valid UTF-16
        }

        void Walk(Node n, JsonElement e)
        {
            if (e.ValueKind == JsonValueKind.Array)
            {
                if (n.Item == null) n.Item = NewItem(n);
                var c = n.Item;
                if (c == null) return;
                foreach (var v in e.EnumerateArray()) Count(c, v);
            }
            else
            {
                if (n.Members == null) n.Members = new Dictionary<string, Node>(StringComparer.Ordinal);
                foreach (var p in e.EnumerateObject())
                {
                    string key = p.Name;
                    if (!n.Members.TryGetValue(key, out var c)) { c = NewMember(n, key); n.Members[key] = c; }
                    if (c == null) return;
                    Count(c, p.Value);
                    if (Declined) return;
                }
            }
        }

        void Count(Node c, JsonElement v)
        {
            bool container = v.ValueKind == JsonValueKind.Array || v.ValueKind == JsonValueKind.Object;
            if (c.Bad) { c.K++; return; }
            // A list's table is named by TList + Path + "[*]": past 2000 the procedure calls it too long.
            if (v.ValueKind == JsonValueKind.Array && c.TList.Length + c.Path.Length + 3 > 2000) { Declined = true; return; }
            if (container && c.Depth >= MaxDepth) { c.D++; return; }
            if (v.ValueKind == JsonValueKind.Array) c.A++;
            else if (v.ValueKind == JsonValueKind.Object) c.O++;
            else { c.V++; return; }
            Walk(c, v);
        }

        // An item of the list at n: a table of its own, each item at path $ of its row.
        Node NewItem(Node n)
        {
            string tlist = n.TList + n.Path + "[*]";
            string tel = n.TEl + (n.TEl.Length > 0 && n.El.Length > 0 ? "." : "") + n.El + "[]";
            if (tlist.Length > 2000 || tel.Length > 1000) { Declined = true; return null; }
            var c = new Node { TList = tlist, TEl = tel, Path = "$", El = "", Depth = n.Depth + 1 };
            _all.Add(c);
            return c;
        }

        // A member of the object at n: the same table, the path one name longer.
        Node NewMember(Node n, string key)
        {
            bool spaces = true, plain = false, bad = false;
            foreach (char ch in key)
            {
                if (ch == '\0') { Declined = true; return null; }
                if (ch != ' ') spaces = false;
                if (ch > ' ' && ch < '\u007f') plain = true;
                if (ch == '"' || ch == '\\' || (ch >= '\u0001' && ch <= '\u001f')) bad = true;
            }
            if (spaces) bad = true;                                  // '' and spaces only: equal to '' in SQL Server
            else if (!plain) { Declined = true; return null; }       // a name a collation might take for ''
            string path = n.Path + ".\"" + key + "\"";
            string el = n.El.Length == 0 ? key : n.El + "." + key;
            if (path.Length > 1000 || el.Length > 1000) { Declined = true; return null; }
            var c = new Node { TList = n.TList, TEl = n.TEl, Path = path, El = el, Depth = n.Depth + 1, Bad = bad };
            _all.Add(c);
            return c;
        }

        /// <summary>The counted paths, or null when the walk stopped and the procedure must make its own.</summary>
        public List<FieldPath> Paths()
        {
            if (Declined) return null;
            var list = new List<FieldPath>();
            foreach (var c in _all)
            {
                if (c.K > 0) list.Add(Row(c, 'K', c.K));
                if (c.D > 0) list.Add(Row(c, 'D', c.D));
                if (c.A > 0) list.Add(Row(c, 'A', c.A));
                if (c.O > 0) list.Add(Row(c, 'O', c.O));
                if (c.V > 0) list.Add(Row(c, 'V', c.V));
            }
            return list;
        }

        static FieldPath Row(Node c, char kind, long times) =>
            new FieldPath { TList = c.TList, TEl = c.TEl, Path = c.Path, El = c.El, Kind = kind, Times = times };
    }

    public sealed class RowBatch
    {
        public AttemptState State;
        public List<object[]> Rows;
    }

    // ------------------------------------------------------------------------
    // Storage abstractions (SQL in production, in-memory in tests)
    // ------------------------------------------------------------------------

    public interface IWindowStore
    {
        Task<List<AuditWindow>> LoadAllAsync(CancellationToken ct);
        Task InsertAsync(AuditWindow w, CancellationToken ct);   // must set WindowId
        Task UpdateAsync(AuditWindow w, CancellationToken ct);

        // The parent marked Split and both halves inserted, all or none (must set both WindowIds). Three
        // separate writes left the parent Split with a half missing when a run stopped between them: a hole nothing
        // planned again, which merge and finalize then refused for good.
        Task SplitAsync(AuditWindow parent, AuditWindow older, AuditWindow newer, CancellationToken ct);

        // The window table for this run alone until disposed, or WindowTableInUseException when another run holds it
        // Nothing claimed a window, so two runs on one table planned the same windows from the same cursor
        // and wrote over each other's rows.
        Task<IDisposable> ClaimAsync(CancellationToken ct);
    }

    /// <summary>A window store that also keeps the fields the engine counted in a window's records.</summary>
    public interface IFieldPathStore
    {
        // The window's update and its counted paths, all or none: the procedure trusts the paths of a window
        // marked with the attempt they were counted from.
        Task FinishAsync(AuditWindow w, int attempt, List<FieldPath> paths, CancellationToken ct);
    }

    /// <summary>Another run is loading the same window table; this one stops before touching it.</summary>
    public sealed class WindowTableInUseException : Exception
    {
        public WindowTableInUseException(string message) : base(message) { }
    }

    public interface IBatchSink
    {
        Task WriteAsync(RowBatch batch, CancellationToken ct);
    }

    /// <summary>Thrown by a sink for failures worth retrying (timeouts, deadlocks, dropped connections).</summary>
    public class TransientException : Exception
    {
        public TransientException(string message, Exception inner = null) : base(message, inner) { }
    }

    /// <summary>A Graph error that retrying cannot fix; stops the pipeline.</summary>
    public sealed class FatalGraphException : Exception
    {
        public FatalGraphException(Exception inner) : base(inner.Message, inner) { }
    }

    public sealed class GraphRequestException : Exception
    {
        public int StatusCode { get; }
        public GraphRequestException(int status, string body, string url)
            : base(string.Format(CultureInfo.InvariantCulture, "Graph returned {0} for {1}: {2}",
                                 status, url, Truncate(body, 600)))
        { StatusCode = status; }

        static string Truncate(string s, int n) => s == null ? "" : (s.Length <= n ? s : s.Substring(0, n) + "...");
    }

    // ------------------------------------------------------------------------
    // Staging table row layout
    // ------------------------------------------------------------------------

    public static class RowSchema
    {
        public static readonly string[] Columns =
        {
            "WindowId", "Attempt", "RecordId", "CreatedDateTime", "RecordType", "Operation",
            "OrganizationId", "UserType", "UserId", "UserPrincipalName", "Service", "ObjectId",
            "ClientIp", "AdministrativeUnits", "AuditDataGz",
            "JsonService", "JsonUserId", "JsonClientIp", "JsonObjectId", "ItemName", "Location", "ResultStatus", "Extracted"
        };

        public static readonly Type[] Types =
        {
            typeof(long), typeof(int), typeof(string), typeof(DateTime), typeof(string), typeof(string),
            typeof(string), typeof(string), typeof(string), typeof(string), typeof(string), typeof(string),
            typeof(string), typeof(string), typeof(byte[]),
            typeof(string), typeof(string), typeof(string), typeof(string), typeof(string), typeof(string), typeof(string), typeof(bool)
        };

        // Must match the DDL. -1 = MAX, 0 = not a string. AuditDataGz is gzip bytes (VARBINARY(MAX)).
        public static readonly int[] MaxLength =
        {
            0, 0, 64, 0, 128, 128,
            64, 64, 512, 512, 128, 4000,
            128, 4000, -1,
            128, 512, 128, 4000, 400, 1000, 64, 0
        };

        // JSON property on the Graph auditLogRecord for each scalar column.
        internal static readonly (int col, string prop)[] Scalars =
        {
            (4, "auditLogRecordType"), (5, "operation"), (6, "organizationId"), (7, "userType"),
            (8, "userId"), (9, "userPrincipalName"), (10, "service"), (11, "objectId"), (12, "clientIp")
        };
    }

    /// <summary>
    /// What audit.fnShredAuditRecord reads from a record's JSON, read here while the record is in hand, so the
    /// merge does not decompress and parse every record for it. It must give the function's values exactly, so it
    /// answers only where that is certain and otherwise returns null, which leaves the record to the function:
    /// a document that is not an object, a wanted key written twice, a value that is not text, text longer than
    /// the function's column, a PropertyCollection (Power Platform names its app there), and text whose emptiness
    /// or length SQL Server's collation could judge differently.
    /// </summary>
    public static class FieldExtractor
    {
        public sealed class Fields
        {
            public string Service, UserId, ClientIp, ObjectId, ItemName, Location, ResultStatus;
        }

        sealed class Decline : Exception { }

        // The function's OPENJSON ... WITH columns: the key, and the column's length (-1: MAX).
        static readonly Dictionary<string, int> Index = new Dictionary<string, int>(StringComparer.Ordinal);
        static readonly int[] Size;
        const int Workload = 0, UserId = 1, ClientIP = 2, ObjectId = 3, ResultStatus = 4, SiteUrl = 5, SourceFileName = 6,
                  ListTitle = 7, ItemName = 8, ReportName = 9, DatasetName = 10, DashboardName = 11, WorkSpaceName = 12,
                  AppName = 13, FlowDisplayName = 14, EnvironmentName = 15, BotSchemaName = 16, EntityName = 17,
                  CrmOrganizationUniqueName = 18, InstanceUrl = 19;

        static FieldExtractor()
        {
            var cols = new (string name, int size)[]
            {
                ("Workload", 200), ("UserId", 600), ("ClientIP", 200), ("ObjectId", -1), ("ResultStatus", 200), ("SiteUrl", 2000),
                ("SourceFileName", 1000), ("ListTitle", 1000), ("ItemName", 1000), ("ReportName", 1000), ("DatasetName", 1000),
                ("DashboardName", 1000), ("WorkSpaceName", 1000), ("AppName", 1000), ("FlowDisplayName", 1000),
                ("EnvironmentName", 1000), ("BotSchemaName", 1000), ("EntityName", 1000), ("CrmOrganizationUniqueName", 1000),
                ("InstanceUrl", 2000)
            };
            Size = new int[cols.Length];
            for (int i = 0; i < cols.Length; i++) { Index[cols[i].name] = i; Size[i] = cols[i].size; }
        }

        public static Fields Extract(JsonElement auditData)
        {
            if (auditData.ValueKind != JsonValueKind.Object) return null;
            try
            {
                var v = new string[Size.Length];
                var seen = new bool[Size.Length];
                foreach (var p in auditData.EnumerateObject())
                {
                    string name = p.Name;
                    if (name == "PropertyCollection")
                    {
                        if (p.Value.ValueKind != JsonValueKind.Null) return null;
                        continue;
                    }
                    if (!Index.TryGetValue(name, out int i)) continue;
                    if (seen[i]) return null;
                    seen[i] = true;
                    if (p.Value.ValueKind == JsonValueKind.Null) continue;
                    if (p.Value.ValueKind != JsonValueKind.String) return null;
                    string s = p.Value.GetString();
                    if (s == null || s.IndexOf('\0') >= 0) return null;
                    if (Size[i] > 0 && s.Length > Size[i]) return null;
                    v[i] = s;
                }
                return new Fields
                {
                    Service = Left(v[Workload], 128),
                    UserId = Left(v[UserId], 512),
                    ClientIp = Left(v[ClientIP], 128),
                    ObjectId = Left(v[ObjectId], 4000),
                    ResultStatus = Left(v[ResultStatus], 64),
                    ItemName = Left(First(v, SourceFileName, ItemName, ReportName, DatasetName, DashboardName, AppName,
                                          FlowDisplayName, BotSchemaName, ListTitle, EntityName), 400),
                    Location = Left(First(v, SiteUrl, WorkSpaceName, EnvironmentName, CrmOrganizationUniqueName, InstanceUrl), 1000)
                };
            }
            catch (Decline) { return null; }
            catch (InvalidOperationException) { return null; }   // text that is not valid UTF-16
        }

        // COALESCE(NULLIF(a, N''), NULLIF(b, N''), ...): the first that SQL Server does not find equal to ''.
        static string First(string[] v, params int[] order)
        {
            foreach (int i in order)
            {
                string s = v[i];
                if (s == null) continue;
                bool spaces = true, plain = false;
                foreach (char c in s)
                {
                    if (c != ' ') spaces = false;
                    if (c > ' ' && c < '\u007f') plain = true;
                }
                if (spaces) continue;          // '' and spaces only: equal to '' in SQL Server
                if (!plain) throw new Decline(); // nothing a collation could not ignore: left to SQL Server
                return s;
            }
            return null;
        }

        // LEFT(s, n). A cut through text with surrogate pairs depends on the collation: left to SQL Server.
        static string Left(string s, int n)
        {
            if (s == null || s.Length <= n) return s;
            foreach (char c in s) if (char.IsSurrogate(c)) throw new Decline();
            return s.Substring(0, n);
        }
    }

    /// <summary>IDataReader over an in-memory batch - the SqlBulkCopy source.</summary>
    public sealed class RowBatchReader : IDataReader
    {
        static readonly DataTable Schema = BuildSchema();
        readonly List<object[]> _rows;
        int _i = -1;

        public RowBatchReader(List<object[]> rows) { _rows = rows; }

        static DataTable BuildSchema()
        {
            var t = new DataTable("SchemaTable");
            t.Columns.Add("ColumnName", typeof(string));
            t.Columns.Add("ColumnOrdinal", typeof(int));
            t.Columns.Add("ColumnSize", typeof(int));
            t.Columns.Add("DataType", typeof(Type));
            t.Columns.Add("AllowDBNull", typeof(bool));
            for (int i = 0; i < RowSchema.Columns.Length; i++)
            {
                t.Rows.Add(RowSchema.Columns[i], i, RowSchema.MaxLength[i] > 0 ? RowSchema.MaxLength[i] : -1,
                           RowSchema.Types[i], i > 3);
            }
            return t;
        }

        public int FieldCount => RowSchema.Columns.Length;
        public bool Read() => ++_i < _rows.Count;
        public object GetValue(int i) => _rows[_i][i] ?? DBNull.Value;
        public bool IsDBNull(int i) => _rows[_i][i] == null || _rows[_i][i] is DBNull;
        public string GetName(int i) => RowSchema.Columns[i];
        public Type GetFieldType(int i) => RowSchema.Types[i];
        public string GetDataTypeName(int i) => RowSchema.Types[i].Name;
        public int GetOrdinal(string name)
        {
            for (int i = 0; i < RowSchema.Columns.Length; i++)
                if (string.Equals(RowSchema.Columns[i], name, StringComparison.OrdinalIgnoreCase)) return i;
            throw new IndexOutOfRangeException(name);
        }
        public int GetValues(object[] values)
        {
            int n = Math.Min(values.Length, FieldCount);
            for (int i = 0; i < n; i++) values[i] = GetValue(i);
            return n;
        }
        public object this[int i] => GetValue(i);
        public object this[string name] => GetValue(GetOrdinal(name));
        public DataTable GetSchemaTable() => Schema.Copy();
        public int Depth => 0;
        public bool IsClosed => false;
        public int RecordsAffected => -1;
        public bool NextResult() => false;
        public void Close() { }
        public void Dispose() { }

        public string GetString(int i) => (string)GetValue(i);
        public DateTime GetDateTime(int i) => (DateTime)GetValue(i);
        public int GetInt32(int i) => Convert.ToInt32(GetValue(i), CultureInfo.InvariantCulture);
        public long GetInt64(int i) => Convert.ToInt64(GetValue(i), CultureInfo.InvariantCulture);
        public bool GetBoolean(int i) => Convert.ToBoolean(GetValue(i), CultureInfo.InvariantCulture);
        public byte GetByte(int i) => Convert.ToByte(GetValue(i), CultureInfo.InvariantCulture);
        public char GetChar(int i) => Convert.ToChar(GetValue(i), CultureInfo.InvariantCulture);
        public short GetInt16(int i) => Convert.ToInt16(GetValue(i), CultureInfo.InvariantCulture);
        public float GetFloat(int i) => Convert.ToSingle(GetValue(i), CultureInfo.InvariantCulture);
        public double GetDouble(int i) => Convert.ToDouble(GetValue(i), CultureInfo.InvariantCulture);
        public decimal GetDecimal(int i) => Convert.ToDecimal(GetValue(i), CultureInfo.InvariantCulture);
        public Guid GetGuid(int i) => Guid.Parse(GetString(i));
        public long GetBytes(int i, long o, byte[] b, int bo, int l) => throw new NotSupportedException();
        public long GetChars(int i, long o, char[] b, int bo, int l) => throw new NotSupportedException();
        public IDataReader GetData(int i) => throw new NotSupportedException();
    }

    // ------------------------------------------------------------------------
    // SQL implementations
    // ------------------------------------------------------------------------

    /// <summary>
    /// A long statement (the merge) run on its own thread, its PRINT and RAISERROR messages kept as they arrive, so
    /// the caller can show each step and how long it has run instead of going quiet for the whole merge. PowerShell
    /// cannot take the messages itself: they arrive on a thread with no runspace.
    /// </summary>
    public sealed class SqlProgressRun
    {
        public readonly ConcurrentQueue<string> Messages = new ConcurrentQueue<string>();
        public Task Task { get; private set; }
        public DataTable Result { get; private set; }
        public DateTime StartedUtc { get; } = DateTime.UtcNow;

        public static SqlProgressRun Start(string connectionString, string sql, int timeoutSeconds)
        {
            var run = new SqlProgressRun();
            run.Task = Task.Run(() =>
            {
                using (var conn = new SqlConnection(connectionString))
                {
                    conn.InfoMessage += (s, e) => { foreach (SqlError m in e.Errors) run.Messages.Enqueue(m.Message); };
                    conn.Open();
                    using (var cmd = new SqlCommand(sql, conn) { CommandTimeout = timeoutSeconds })
                    using (var reader = cmd.ExecuteReader())
                    {
                        var dt = new DataTable();
                        dt.Load(reader);
                        run.Result = dt;
                    }
                }
            });
            return run;
        }

        public string[] Drain()
        {
            var list = new List<string>();
            while (Messages.TryDequeue(out var m)) list.Add(m);
            return list.ToArray();
        }
    }

    public static class SqlTransient
    {
        static readonly HashSet<int> Numbers = new HashSet<int>
        {
            -2, 20, 64, 121, 233, 1205, 1222, 10053, 10054, 10060, 10928, 10929,
            40143, 40197, 40501, 40613, 49918, 49919, 49920
        };

        public static bool IsTransient(Exception ex)
        {
            if (ex is SqlException s)
            {
                foreach (SqlError e in s.Errors) if (Numbers.Contains(e.Number)) return true;
                return Numbers.Contains(s.Number);
            }
            return ex is TimeoutException || ex is System.IO.IOException;
        }
    }

    public sealed class SqlBatchSink : IBatchSink
    {
        readonly string _cs;
        readonly string _table;

        public SqlBatchSink(string connectionString, string stageTable)
        {
            _cs = connectionString;
            _table = stageTable;
        }

        public async Task WriteAsync(RowBatch batch, CancellationToken ct)
        {
            try
            {
                using (var conn = new SqlConnection(_cs))
                {
                    await conn.OpenAsync(ct).ConfigureAwait(false);
                    // TableLock on a heap takes a bulk-update (BU) lock, which lets
                    // several writers load the same table concurrently with minimal logging.
                    using (var bcp = new SqlBulkCopy(conn, SqlBulkCopyOptions.TableLock, null))
                    {
                        bcp.DestinationTableName = _table;
                        bcp.BatchSize = 0;
                        bcp.BulkCopyTimeout = 600;
                        bcp.EnableStreaming = true;
                        foreach (var c in RowSchema.Columns) bcp.ColumnMappings.Add(c, c);
                        using (var reader = new RowBatchReader(batch.Rows))
                        {
                            await bcp.WriteToServerAsync(reader, ct).ConfigureAwait(false);
                        }
                    }
                }
            }
            catch (Exception ex) when (!(ex is OperationCanceledException) && SqlTransient.IsTransient(ex))
            {
                throw new TransientException("SQL bulk copy: " + ex.Message, ex);
            }
        }
    }

    public sealed class SqlWindowStore : IWindowStore, IFieldPathStore
    {
        /// <summary>The table the engine's counted fields go to (audit.LoadFieldPath); null keeps none.</summary>
        public string FieldPathTable { get; set; }

        public Task FinishAsync(AuditWindow w, int attempt, List<FieldPath> paths, CancellationToken ct)
        {
            if (string.IsNullOrEmpty(FieldPathTable)) return UpdateAsync(w, ct);
            return WithRetry(async conn =>
            {
                using (var tx = conn.BeginTransaction())
                {
                    using (var cmd = UpdateCommand(conn, tx, w))
                        await cmd.ExecuteNonQueryAsync(ct).ConfigureAwait(false);
                    using (var cmd = conn.CreateCommand())
                    {
                        cmd.Transaction = tx;
                        cmd.CommandText = "DELETE FROM " + FieldPathTable + " WHERE WindowId = @w; UPDATE " + _table +
                                          " SET FieldsAttempt = @a, FieldsDepth = @d WHERE WindowId = @w;";
                        cmd.Parameters.Add("@w", SqlDbType.BigInt).Value = w.WindowId;
                        cmd.Parameters.Add("@a", SqlDbType.Int).Value = attempt;
                        cmd.Parameters.Add("@d", SqlDbType.Int).Value = FieldWalk.MaxDepth;
                        await cmd.ExecuteNonQueryAsync(ct).ConfigureAwait(false);
                    }
                    if (paths.Count > 0)
                    {
                        // One statement, the paths as a JSON document: a few hundred rows a window.
                        string json;
                        using (var ms = new MemoryStream())
                        {
                            using (var jw = new Utf8JsonWriter(ms))
                            {
                                jw.WriteStartArray();
                                foreach (var fp in paths)
                                {
                                    jw.WriteStartObject();
                                    jw.WriteString("l", fp.TList); jw.WriteString("t", fp.TEl); jw.WriteString("p", fp.Path);
                                    jw.WriteString("e", fp.El); jw.WriteString("k", fp.Kind.ToString()); jw.WriteNumber("n", fp.Times);
                                    jw.WriteEndObject();
                                }
                                jw.WriteEndArray();
                            }
                            json = Encoding.UTF8.GetString(ms.ToArray());
                        }
                        using (var cmd = conn.CreateCommand())
                        {
                            cmd.Transaction = tx;
                            cmd.CommandTimeout = 600;
                            cmd.CommandText = "INSERT INTO " + FieldPathTable + " (WindowId, Attempt, TList, TEl, Path, El, Kind, Times) " +
                                              "SELECT @w, @a, j.l, j.t, j.p, j.e, j.k, j.n FROM OPENJSON(@j) WITH (l NVARCHAR(2000), t NVARCHAR(1000), " +
                                              "p NVARCHAR(1000), e NVARCHAR(1000), k CHAR(1), n BIGINT) AS j;";
                            cmd.Parameters.Add("@w", SqlDbType.BigInt).Value = w.WindowId;
                            cmd.Parameters.Add("@a", SqlDbType.Int).Value = attempt;
                            cmd.Parameters.Add("@j", SqlDbType.NVarChar, -1).Value = json;
                            await cmd.ExecuteNonQueryAsync(ct).ConfigureAwait(false);
                        }
                    }
                    tx.Commit();
                }
                return true;
            }, ct);
        }

        readonly string _cs;
        readonly string _table;
        readonly SemaphoreSlim _gate = new SemaphoreSlim(1, 1);

        public SqlWindowStore(string connectionString, string windowTable)
        {
            _cs = connectionString;
            _table = windowTable;
        }

        async Task<T> WithRetry<T>(Func<SqlConnection, Task<T>> op, CancellationToken ct)
        {
            await _gate.WaitAsync(ct).ConfigureAwait(false);
            try
            {
                for (int attempt = 1; ; attempt++)
                {
                    try
                    {
                        using (var conn = new SqlConnection(_cs))
                        {
                            await conn.OpenAsync(ct).ConfigureAwait(false);
                            return await op(conn).ConfigureAwait(false);
                        }
                    }
                    catch (Exception ex) when (attempt < 5 && SqlTransient.IsTransient(ex) && !ct.IsCancellationRequested)
                    {
                        await Task.Delay(TimeSpan.FromSeconds(2 * attempt), ct).ConfigureAwait(false);
                    }
                }
            }
            finally { _gate.Release(); }
        }

        static object Db(object v) => v ?? DBNull.Value;

        static void AddParams(SqlCommand cmd, AuditWindow w)
        {
            cmd.Parameters.Add("@ParentWindowId", SqlDbType.BigInt).Value = Db(w.ParentWindowId);
            cmd.Parameters.Add("@StartUtc", SqlDbType.DateTime2).Value = w.StartUtc;
            cmd.Parameters.Add("@EndUtc", SqlDbType.DateTime2).Value = w.EndUtc;
            cmd.Parameters.Add("@Status", SqlDbType.VarChar, 16).Value = w.Status;
            cmd.Parameters.Add("@QueryId", SqlDbType.VarChar, 64).Value = Db(w.QueryId);
            cmd.Parameters.Add("@Attempts", SqlDbType.Int).Value = w.Attempts;
            cmd.Parameters.Add("@Submissions", SqlDbType.Int).Value = w.Submissions;
            cmd.Parameters.Add("@ApproxRecords", SqlDbType.BigInt).Value = Db(w.ApproxRecords);
            cmd.Parameters.Add("@RowsLoaded", SqlDbType.BigInt).Value = Db(w.RowsLoaded);
            cmd.Parameters.Add("@SubmittedUtc", SqlDbType.DateTime2).Value = Db(w.SubmittedUtc);
            cmd.Parameters.Add("@CompletedUtc", SqlDbType.DateTime2).Value = Db(w.CompletedUtc);
            var err = w.LastError;
            if (err != null && err.Length > 2000) err = err.Substring(0, 2000);
            cmd.Parameters.Add("@LastError", SqlDbType.NVarChar, 2000).Value = Db(err);
            cmd.Parameters.Add("@Lane", SqlDbType.VarChar, 128).Value = Db(w.Lane);
        }

        public Task<List<AuditWindow>> LoadAllAsync(CancellationToken ct) => WithRetry(async conn =>
        {
            var list = new List<AuditWindow>();
            using (var cmd = new SqlCommand(
                "SELECT WindowId, ParentWindowId, StartUtc, EndUtc, Status, QueryId, Attempts, Submissions, " +
                "ApproxRecords, RowsLoaded, SubmittedUtc, CompletedUtc, LastError, Lane FROM " + _table, conn))
            using (var r = await cmd.ExecuteReaderAsync(ct).ConfigureAwait(false))
            {
                while (await r.ReadAsync(ct).ConfigureAwait(false))
                {
                    list.Add(new AuditWindow
                    {
                        WindowId       = r.GetInt64(0),
                        ParentWindowId = r.IsDBNull(1) ? (long?)null : r.GetInt64(1),
                        StartUtc       = DateTime.SpecifyKind(r.GetDateTime(2), DateTimeKind.Utc),
                        EndUtc         = DateTime.SpecifyKind(r.GetDateTime(3), DateTimeKind.Utc),
                        Status         = r.GetString(4),
                        QueryId        = r.IsDBNull(5) ? null : r.GetString(5),
                        Attempts       = r.GetInt32(6),
                        Submissions    = r.GetInt32(7),
                        ApproxRecords  = r.IsDBNull(8) ? (long?)null : r.GetInt64(8),
                        RowsLoaded     = r.IsDBNull(9) ? (long?)null : r.GetInt64(9),
                        SubmittedUtc   = r.IsDBNull(10) ? (DateTime?)null : DateTime.SpecifyKind(r.GetDateTime(10), DateTimeKind.Utc),
                        CompletedUtc   = r.IsDBNull(11) ? (DateTime?)null : DateTime.SpecifyKind(r.GetDateTime(11), DateTimeKind.Utc),
                        LastError      = r.IsDBNull(12) ? null : r.GetString(12),
                        Lane           = r.IsDBNull(13) ? null : r.GetString(13),
                    });
                }
            }
            return list;
        }, ct);

        SqlCommand InsertCommand(SqlConnection conn, SqlTransaction tx, AuditWindow w)
        {
            var cmd = new SqlCommand(
                "INSERT INTO " + _table + " (ParentWindowId, StartUtc, EndUtc, Status, QueryId, Attempts, Submissions, " +
                "ApproxRecords, RowsLoaded, SubmittedUtc, CompletedUtc, LastError, Lane) OUTPUT INSERTED.WindowId VALUES " +
                "(@ParentWindowId, @StartUtc, @EndUtc, @Status, @QueryId, @Attempts, @Submissions, @ApproxRecords, " +
                "@RowsLoaded, @SubmittedUtc, @CompletedUtc, @LastError, @Lane)", conn, tx);
            AddParams(cmd, w);
            return cmd;
        }

        SqlCommand UpdateCommand(SqlConnection conn, SqlTransaction tx, AuditWindow w)
        {
            var cmd = new SqlCommand(
                "UPDATE " + _table + " SET Status=@Status, QueryId=@QueryId, Attempts=@Attempts, Submissions=@Submissions, " +
                "ApproxRecords=@ApproxRecords, RowsLoaded=@RowsLoaded, SubmittedUtc=@SubmittedUtc, " +
                "CompletedUtc=@CompletedUtc, LastError=@LastError, UpdatedUtc=SYSUTCDATETIME() WHERE WindowId=@WindowId", conn, tx);
            AddParams(cmd, w);
            cmd.Parameters.Add("@WindowId", SqlDbType.BigInt).Value = w.WindowId;
            return cmd;
        }

        public Task InsertAsync(AuditWindow w, CancellationToken ct) => WithRetry(async conn =>
        {
            using (var cmd = InsertCommand(conn, null, w))
            {
                w.WindowId = (long)await cmd.ExecuteScalarAsync(ct).ConfigureAwait(false);
            }
            return true;
        }, ct);

        public Task UpdateAsync(AuditWindow w, CancellationToken ct) => WithRetry(async conn =>
        {
            using (var cmd = UpdateCommand(conn, null, w))
            {
                await cmd.ExecuteNonQueryAsync(ct).ConfigureAwait(false);
            }
            return true;
        }, ct);

        public Task SplitAsync(AuditWindow parent, AuditWindow older, AuditWindow newer, CancellationToken ct) => WithRetry(async conn =>
        {
            // Disposed without the commit (a stop, an error), the transaction rolls back: the parent stays as it was,
            // and the next run splits it again.
            using (var tx = conn.BeginTransaction())
            {
                using (var cmd = UpdateCommand(conn, tx, parent))
                    await cmd.ExecuteNonQueryAsync(ct).ConfigureAwait(false);
                using (var cmd = InsertCommand(conn, tx, older))
                    older.WindowId = (long)await cmd.ExecuteScalarAsync(ct).ConfigureAwait(false);
                using (var cmd = InsertCommand(conn, tx, newer))
                    newer.WindowId = (long)await cmd.ExecuteScalarAsync(ct).ConfigureAwait(false);
                tx.Commit();
            }
            return true;
        }, ct);

        public async Task<IDisposable> ClaimAsync(CancellationToken ct)
        {
            // An application lock held by a connection of its own, not pooled: the lock belongs to the session, and
            // closing a pooled connection keeps the session, lock and all. A run that dies drops the connection, and
            // the lock goes with it.
            var b = new SqlConnectionStringBuilder(_cs) { Pooling = false };
            var conn = new SqlConnection(b.ConnectionString);
            try
            {
                await conn.OpenAsync(ct).ConfigureAwait(false);
                using (var cmd = new SqlCommand(
                    "DECLARE @r INT; EXEC @r = sp_getapplock @Resource = @res, @LockMode = 'Exclusive', @LockOwner = 'Session', @LockTimeout = 0; SELECT @r;", conn))
                {
                    cmd.Parameters.Add("@res", SqlDbType.NVarChar, 255).Value = "AuditSearch.Windows:" + _table;
                    var r = Convert.ToInt32(await cmd.ExecuteScalarAsync(ct).ConfigureAwait(false), CultureInfo.InvariantCulture);
                    if (r < 0)
                        throw new WindowTableInUseException("Another run is loading " + _table + " in this database now: two at once " +
                            "would plan the same windows twice. Let it finish, or stop it, then run this again.");
                }
                return conn;
            }
            catch
            {
                conn.Dispose();
                throw;
            }
        }
    }

    // ------------------------------------------------------------------------
    // Adaptive concurrency limiter (AIMD)
    // ------------------------------------------------------------------------

    /// <summary>
    /// Caps concurrent page requests. Additive increase after a run of clean
    /// pages; multiplicative decrease plus a global pause on any 429. Permits
    /// are withdrawn by parking waiters on the semaphore, so no request is
    /// ever cut off mid-flight.
    /// </summary>
    public sealed class AdaptiveLimiter
    {
        readonly SemaphoreSlim _sem;
        readonly int _max;
        readonly object _lock = new object();
        int _limit;
        int _clean;
        int _consecutiveThrottles;
        long _pauseUntilTicks;

        public AdaptiveLimiter(int initial, int max)
        {
            _max = Math.Max(1, max);
            _limit = Math.Max(1, Math.Min(initial, _max));
            _sem = new SemaphoreSlim(_limit, _max);
        }

        public int Limit { get { lock (_lock) return _limit; } }

        public DateTime PausedUntilUtc => new DateTime(Interlocked.Read(ref _pauseUntilTicks), DateTimeKind.Utc);

        int _favoredWaiting;
        public const int YieldPollMs = 5;
        public const int YieldMaxSeconds = 60;

        /// <summary>
        /// Waits for a stream. With mustYield given and true, the caller takes a stream only when one is free and no
        /// caller that need not yield is waiting for it; it asks again every YieldPollMs, and after YieldMaxSeconds
        /// waits in line like any other, so a download that has begun is never left without a page for long.
        /// </summary>
        public async Task WaitAsync(CancellationToken ct, Func<bool> mustYield = null)
        {
            bool have = false;
            if (mustYield != null)
            {
                var until = DateTime.UtcNow.AddSeconds(YieldMaxSeconds);
                while (mustYield() && DateTime.UtcNow < until)
                {
                    if (Volatile.Read(ref _favoredWaiting) == 0 && _sem.Wait(0)) { have = true; break; }
                    await Task.Delay(YieldPollMs, ct).ConfigureAwait(false);
                }
            }
            if (!have)
            {
                Interlocked.Increment(ref _favoredWaiting);
                try { await _sem.WaitAsync(ct).ConfigureAwait(false); }
                finally { Interlocked.Decrement(ref _favoredWaiting); }
            }
            var wait = PausedUntilUtc - DateTime.UtcNow;
            if (wait > TimeSpan.Zero)
            {
                try { await Task.Delay(wait, ct).ConfigureAwait(false); }
                catch { _sem.Release(); throw; }
            }
        }

        public void Release() => _sem.Release();

        public void OnSuccess(int increaseAfter)
        {
            lock (_lock)
            {
                _consecutiveThrottles = 0;
                if (++_clean < increaseAfter) return;
                _clean = 0;
                if (_limit < _max) { _limit++; _sem.Release(); }
            }
        }

        /// <returns>The pause actually applied.</returns>
        public TimeSpan OnThrottled(TimeSpan? retryAfter)
        {
            TimeSpan pause;
            int reduceBy;
            lock (_lock)
            {
                _clean = 0;
                _consecutiveThrottles++;
                // Honor Retry-After as Microsoft asks; escalate gently only if 429s
                // keep coming. Without the header, exponential backoff.
                pause = retryAfter.HasValue
                    ? retryAfter.Value + TimeSpan.FromSeconds(Math.Min(60, 5 * (_consecutiveThrottles - 1)))
                    : TimeSpan.FromSeconds(Math.Min(300, 15 * Math.Pow(2, _consecutiveThrottles - 1)));

                int target = Math.Max(1, _limit / 2);
                reduceBy = _limit - target;
                _limit = target;
            }

            long until = (DateTime.UtcNow + pause).Ticks;
            long current;
            do { current = Interlocked.Read(ref _pauseUntilTicks); }
            while (until > current && Interlocked.CompareExchange(ref _pauseUntilTicks, until, current) != current);

            // Park permits permanently (until OnSuccess releases new ones).
            for (int i = 0; i < reduceBy; i++) _ = _sem.WaitAsync();
            return pause;
        }
    }

    // ------------------------------------------------------------------------
    // Status snapshot for the orchestrator
    // ------------------------------------------------------------------------

    public sealed class EngineStatus
    {
        public string   Phase { get; set; }
        public int      WindowsKnown { get; set; }
        public int      WindowsLoaded { get; set; }
        public int      WindowsSplit { get; set; }
        public int      WindowsFailed { get; set; }
        public int      QueriesInFlight { get; set; }
        public int      ReadyToDownload { get; set; }
        public int      Downloading { get; set; }
        public int      BatchesQueued { get; set; }
        public int      DownloadStreams { get; set; }
        public long     RowsDownloaded { get; set; }
        public long     RowsWritten { get; set; }
        public long     Pages { get; set; }
        public long     PageThrottles { get; set; }
        public long     SubmitThrottles { get; set; }
        public long     Submissions { get; set; }
        public int      SubmissionsLast24h { get; set; }
        public long     TruncatedValues { get; set; }
        public long     SkippedRecords { get; set; }
        public double   HoursLoaded { get; set; }
        public double   HoursTotal { get; set; }
        public DateTime? OldestRecordUtc { get; set; }
        public DateTime? NewestRecordUtc { get; set; }
        public DateTime  PausedUntilUtc { get; set; }
        public DateTime  SubmitBlockedUntilUtc { get; set; }
        public long      AuditBytesRaw { get; set; }        // UTF-16 JSON before compression
        public long      AuditBytesCompressed { get; set; } // what actually went to SQL
        // What the searches finished so far said they found (their approximate counts), for progress and an estimate
        // of the time left; and when the longest-running search still in flight was submitted.
        public long      RowsExpected { get; set; }
        // Records of the searches this load had already downloaded when this run started: a load that is resumed
        // counts RowsWritten from nothing again, and RowsExpected counts every search of the load.
        public long      RowsLoadedBefore { get; set; }
        public int       SearchesDone { get; set; }
        public DateTime? OldestSearchSubmittedUtc { get; set; }
        public DateTime? CursorUtc { get; set; }
        public int Lanes { get; set; } = 1;   // record types searched each on its own; HoursTotal counts the range once for each
        // The share of the searches' reported counts that was downloaded, over the searches loaded so far (0: none
        // large enough to tell yet). The caller keeps it for the source's next load.
        public double ReportedCountRatio { get; set; }
        // What this load's own searches reported and brought, by hour of the day (UTC), 24 values each: the caller
        // adds them to what it keeps for the source. Searches longer than HourTeachMaxHours are not counted here.
        public long[] HourCountReported { get; set; }
        public long[] HourCountRows { get; set; }
        // Searches that were sent first to measure the range before the rest was planned.
        public int ProbeSearches { get; set; }
        public DateTime  RangeStartUtc { get; set; }
        public DateTime  RangeEndUtc { get; set; }
    }

    // ------------------------------------------------------------------------
    // The engine
    // ------------------------------------------------------------------------

    public sealed class BackfillEngine : IDisposable
    {
        readonly EngineOptions _o;
        readonly IWindowStore _store;
        readonly IBatchSink _sink;
        readonly HttpClient _http;
        readonly bool _ownsHttp;
        readonly AdaptiveLimiter _limiter;
        readonly Channel<AuditWindow> _ready;
        readonly Channel<RowBatch> _batches;
        readonly ConcurrentQueue<string> _log = new ConcurrentQueue<string>();
        readonly ConcurrentQueue<AuditWindow> _resplit = new ConcurrentQueue<AuditWindow>();
        readonly ConcurrentQueue<AuditWindow> _resplitShort = new ConcurrentQueue<AuditWindow>();
        // Windows split because they came back short: their halves are not split again for that, so a count that
        // always runs high costs one more search per window, not a cascade down to the smallest size.
        readonly ConcurrentDictionary<long, bool> _shortSplit = new ConcurrentDictionary<long, bool>();
        // Windows handed back by downloaders to be searched again: a search Microsoft marked failed whose records it
        // then refused to serve.
        readonly ConcurrentQueue<AuditWindow> _resubmit = new ConcurrentQueue<AuditWindow>();
        readonly ConcurrentDictionary<long, AuditWindow> _windows = new ConcurrentDictionary<long, AuditWindow>();
        readonly object _submitLock = new object();
        readonly Queue<DateTime> _submitTimes = new Queue<DateTime>();

        CancellationTokenSource _cts;
        Exception _fault;

        // token
        volatile string _token;
        long _tokenVersion;
        long _rejectedSinceTicks;   // when Graph began rejecting every token; 0 once a request gets through
        int _tokenRefreshRequested;
        long _tokenExpiresTicks;

        // planner state: one lane per record type searched on its own, or one lane for the whole source
        sealed class LaneState
        {
            public string Name;            // the record type; null for the single lane
            public string[] RecordTypes;   // what its searches filter on
            public DateTime Cursor;        // planning goes backwards from the range's end; below this nothing is planned yet
            public double Density = -1;    // records/hour, most recent observation; -1 not known yet
            public double LastPlannedHours;
            public int InFlight;           // its searches Purview is running
            // What the lane's loaded searches reported and what was downloaded of it, and the share that makes: the
            // caller's until the lane has loaded a search of its own.
            public long CountedReported, CountedRows;
            public double CountRatio = 1.0;
            // A search of the lane came back short and is being searched again as two halves: nothing more is planned
            // for the lane until what it has in hand is loaded, so the halves say what the lane's share is before a
            // dozen more searches are judged by the wrong one and searched twice.
            public volatile bool VerifyingShort;
            public volatile bool LoadedAny;   // a search of the lane has been downloaded and kept
            // What the lane's loaded searches reported and brought in this load, by hour of the day (UTC). Read and
            // written under a lock on the lane.
            public readonly double[] HourReported = new double[24];
            public readonly double[] HourRows = new double[24];
            // The newest searches sent first to measure the range: how many are still to plan, and whether the lane
            // is waiting for their counts before it plans the rest.
            public int ProbeLeft;
            public bool ProbeWait;
            public DateTime? ProbeWaitFrom;   // when that wait began
            public readonly List<AuditWindow> Probes = new List<AuditWindow>();
        }
        readonly List<LaneState> _lanes = new List<LaneState>();
        LaneState LaneOf(AuditWindow w) => _lanes.FirstOrDefault(l => l.Name == w.Lane) ?? _lanes[0];
        long _rowsBefore;
        int _probesSent;
        readonly ConcurrentDictionary<long, AttemptState> _downloading = new ConcurrentDictionary<long, AttemptState>();

        /// <summary>
        /// What a search is expected to bring, for the progress line: what it brought once it is loaded, and until then
        /// the count Microsoft reported, brought down to the share of its counts the source's downloads come to.
        /// </summary>
        internal static long ExpectedRows(AuditWindow w, double usualRatio)
        {
            if (w.Status == WindowStatus.Loaded) return w.RowsLoaded ?? w.ApproxRecords ?? 0;
            if (w.Status != WindowStatus.Ready && w.Status != WindowStatus.Downloading) return 0;
            return (long)Math.Round((w.ApproxRecords ?? 0) * ClampRatio(usualRatio));
        }
        bool _useTop = true;
        bool _useBeta;
        int _queriesInFlight;
        int _windowsInDownload;
        int _downloadingNow;
        long _submitBlockedUntilTicks;
        volatile string _phase = "Starting";

        // counters
        long _rowsDownloaded, _rowsWritten, _pages, _pageThrottles, _submitThrottles, _submissions;
        long _truncated, _skipped, _oldestTicks = long.MaxValue, _newestTicks = long.MinValue;
        long _auditBytesRaw, _auditBytesPacked;

        public BackfillEngine(EngineOptions options, IWindowStore store, IBatchSink sink, HttpMessageHandler handler = null)
        {
            _o = options ?? throw new ArgumentNullException(nameof(options));
            _store = store ?? throw new ArgumentNullException(nameof(store));
            _sink = sink ?? throw new ArgumentNullException(nameof(sink));
            if (_o.RangeEndUtc <= _o.RangeStartUtc) throw new ArgumentException("RangeEndUtc must be after RangeStartUtc.");

            _useBeta = _o.UseBetaForStatus;
            _limiter = new AdaptiveLimiter(_o.InitialDownloadStreams, _o.MaxDownloadStreams);
            _ready = Channel.CreateUnbounded<AuditWindow>(new UnboundedChannelOptions { SingleReader = false, SingleWriter = false });
            _batches = Channel.CreateBounded<RowBatch>(new BoundedChannelOptions(Math.Max(1, _o.BatchQueueCapacity))
            {
                FullMode = BoundedChannelFullMode.Wait,
                SingleReader = false,
                SingleWriter = false
            });

            if (handler == null)
            {
                var h = new SocketsHttpHandler
                {
                    AutomaticDecompression = DecompressionMethods.GZip | DecompressionMethods.Deflate | DecompressionMethods.Brotli,
                    MaxConnectionsPerServer = _o.MaxDownloadStreams + 4,
                    PooledConnectionLifetime = TimeSpan.FromMinutes(10),
                    UseProxy = true,
                    DefaultProxyCredentials = CredentialCache.DefaultCredentials,
                };
                handler = h;
            }
            _http = new HttpClient(handler, disposeHandler: true) { Timeout = TimeSpan.FromMinutes(5) };
            _http.DefaultRequestHeaders.UserAgent.ParseAdd("AuditSearchLoad/1.0");
            _ownsHttp = true;
        }

        // ---------------- public surface ------------------------------------

        public DateTime TokenExpiresUtc => new DateTime(Interlocked.Read(ref _tokenExpiresTicks), DateTimeKind.Utc);
        public bool TokenRefreshRequested => Volatile.Read(ref _tokenRefreshRequested) == 1;
        public Exception Fault => _fault;

        public void SetAccessToken(string token)
        {
            if (string.IsNullOrWhiteSpace(token)) throw new ArgumentException("Empty access token.");
            _token = token;
            var exp = JwtExpiry(token) ?? DateTime.UtcNow.AddMinutes(50);
            Interlocked.Exchange(ref _tokenExpiresTicks, exp.Ticks);
            Interlocked.Increment(ref _tokenVersion);
            Interlocked.Exchange(ref _tokenRefreshRequested, 0);
        }

        public string[] DrainLog()
        {
            var list = new List<string>();
            while (_log.TryDequeue(out var s)) list.Add(s);
            return list.ToArray();
        }

        // Set when the caller asked the run to stop (RequestStop, Dispose), not when a stage's fault cancelled it.
        volatile bool _stopRequested;

        public void RequestStop() { _stopRequested = true; _cts?.Cancel(); }

        public Task Start()
        {
            if (_token == null) throw new InvalidOperationException("Call SetAccessToken before Start.");
            _cts = new CancellationTokenSource();
            return Task.Run(() => RunAsync(_cts.Token));
        }

        public EngineStatus GetStatus()
        {
            var all = _windows.Values.ToArray();
            long oldest = Interlocked.Read(ref _oldestTicks), newest = Interlocked.Read(ref _newestTicks);
            int last24;
            lock (_submitLock) { PruneSubmitTimes(); last24 = _submitTimes.Count; }
            return new EngineStatus
            {
                Phase            = _phase,
                WindowsKnown     = all.Count(w => w.Status != WindowStatus.Split),
                WindowsLoaded    = all.Count(w => w.Status == WindowStatus.Loaded),
                WindowsSplit     = all.Count(w => w.Status == WindowStatus.Split),
                WindowsFailed    = all.Count(w => w.Status == WindowStatus.Failed),
                QueriesInFlight  = Volatile.Read(ref _queriesInFlight),
                ReadyToDownload  = _ready.Reader.Count,
                Downloading      = Volatile.Read(ref _downloadingNow),
                BatchesQueued    = _batches.Reader.Count,
                DownloadStreams  = _limiter.Limit,
                RowsDownloaded   = Interlocked.Read(ref _rowsDownloaded),
                RowsWritten      = Interlocked.Read(ref _rowsWritten),
                Pages            = Interlocked.Read(ref _pages),
                PageThrottles    = Interlocked.Read(ref _pageThrottles),
                SubmitThrottles  = Interlocked.Read(ref _submitThrottles),
                Submissions      = Interlocked.Read(ref _submissions),
                SubmissionsLast24h = last24,
                TruncatedValues  = Interlocked.Read(ref _truncated),
                SkippedRecords   = Interlocked.Read(ref _skipped),
                HoursLoaded      = all.Where(w => w.Status == WindowStatus.Loaded).Sum(w => w.Hours),
                HoursTotal       = (_o.RangeEndUtc - _o.RangeStartUtc).TotalHours * Math.Max(1, _lanes.Count),
                OldestRecordUtc  = oldest == long.MaxValue ? (DateTime?)null : new DateTime(oldest, DateTimeKind.Utc),
                NewestRecordUtc  = newest == long.MinValue ? (DateTime?)null : new DateTime(newest, DateTimeKind.Utc),
                PausedUntilUtc   = _limiter.PausedUntilUtc,
                SubmitBlockedUntilUtc = new DateTime(Interlocked.Read(ref _submitBlockedUntilTicks), DateTimeKind.Utc),
                AuditBytesRaw    = Interlocked.Read(ref _auditBytesRaw),
                AuditBytesCompressed = Interlocked.Read(ref _auditBytesPacked),
                RowsExpected     = all.Sum(w => ExpectedRows(w, _lanes.Count == 0 ? 1.0 : UsualShare(w))),
                RowsLoadedBefore = Interlocked.Read(ref _rowsBefore),
                SearchesDone     = all.Count(w => w.Status == WindowStatus.Ready || w.Status == WindowStatus.Downloading || w.Status == WindowStatus.Loaded),
                OldestSearchSubmittedUtc = all.Where(w => w.Status == WindowStatus.Submitted && w.SubmittedUtc.HasValue)
                                              .Select(w => (DateTime?)DateTime.SpecifyKind(w.SubmittedUtc.Value, DateTimeKind.Utc)).Min(),
                CursorUtc        = _lanes.Count == 0 ? (DateTime?)null : _lanes.Max(l => l.Cursor),   // the lane furthest behind
                Lanes            = Math.Max(1, _lanes.Count),
                ReportedCountRatio = RatioOf(_lanes.Sum(l => Interlocked.Read(ref l.CountedRows)), _lanes.Sum(l => Interlocked.Read(ref l.CountedReported))),
                HourCountReported = HourTotals(l => l.HourReported),
                HourCountRows    = HourTotals(l => l.HourRows),
                ProbeSearches    = Volatile.Read(ref _probesSent),
                RangeStartUtc    = _o.RangeStartUtc,
                RangeEndUtc      = _o.RangeEndUtc,
            };
        }

        long[] HourTotals(Func<LaneState, double[]> pick)
        {
            var total = new long[24];
            foreach (var l in _lanes.ToArray())
                lock (l) { var a = pick(l); for (int h = 0; h < 24; h++) total[h] += (long)Math.Round(a[h]); }
            return total;
        }

        public void Dispose()
        {
            _stopRequested = true;
            _cts?.Cancel();
            if (_ownsHttp) _http.Dispose();
        }

        // ---------------- orchestration --------------------------------------

        async Task RunAsync(CancellationToken ct)
        {
            // One run at a time on a window table, held to the end. A second run beside this one (-History
            // started again from another console, a run by hand during the nightly) planned the same windows from the
            // same cursor and re-marked this run's windows as its own, leaving overlaps that finalize refuses for good,
            // or a load marked downloaded whose windows never all finished.
            using (await _store.ClaimAsync(ct).ConfigureAwait(false))
            {
                var planner = Guard("planner", () => PlannerLoopAsync(ct));
                var downloaders = Enumerable.Range(0, _o.MaxDownloadStreams)
                                            .Select(i => Guard("download-" + i, () => DownloadLoopAsync(ct))).ToArray();
                var writers = Enumerable.Range(0, Math.Max(1, _o.SqlWriters))
                                        .Select(i => Guard("writer-" + i, () => WriterLoopAsync(ct))).ToArray();

                await planner.ConfigureAwait(false);
                await Task.WhenAll(downloaders).ConfigureAwait(false);
                _batches.Writer.TryComplete();
                await Task.WhenAll(writers).ConfigureAwait(false);
            }

            if (_fault != null) throw new AggregateException("Backfill stopped: " + _fault.Message, _fault);
            ct.ThrowIfCancellationRequested();
            _phase = "Complete";
            Log("INFO", "Pipeline complete.");
        }

        Task Guard(string name, Func<Task> body) => Task.Run(async () =>
        {
            try { await body().ConfigureAwait(false); }
            catch (OperationCanceledException) when (_cts.IsCancellationRequested) { }
            // 3.1.3: once a stop was asked for, a stage that ends on any error is stopping, not failing. An HTTP read
            // the stop cut short can surface as an aborted connection (IOException, HttpRequestException) instead of
            // OperationCanceledException, and a transient SQL failure is no longer retried once the run is stopping.
            // Either was taken as the pipeline's fault: a Ctrl+C or a stopped run ended Faulted, with an ERROR line,
            // now and then. Windows it leaves part-done are resumed by the next run, as after any stop.
            catch (Exception ex) when (_stopRequested && _fault == null)
            {
                Log("INFO", name + " ended while stopping: " + ex.GetBaseException().Message);
            }
            catch (Exception ex)
            {
                if (Interlocked.CompareExchange(ref _fault, ex, null) == null)
                    Log("ERROR", name + " failed: " + ex.GetBaseException().Message + " - stopping the pipeline.");
                _cts.Cancel();
                _ready.Writer.TryComplete();
                _batches.Writer.TryComplete();
            }
        });

        void Log(string level, string message)
        {
            _log.Enqueue(string.Format(CultureInfo.InvariantCulture, "{0:yyyy-MM-dd HH:mm:ss}Z [{1,-5}] {2}",
                                       DateTime.UtcNow, level, message));
        }

        // ---------------- planner ---------------------------------------------

        async Task PlannerLoopAsync(CancellationToken ct)
        {
            _phase = "Planning";
            var pending = new LinkedList<AuditWindow>();
            var inFlight = new List<AuditWindow>();

            // Resume from the control table.
            var existing = await _store.LoadAllAsync(ct).ConfigureAwait(false);
            if (existing.Count > 0)
            {
                var originalEnd = existing.Max(x => x.EndUtc);
                if (originalEnd != _o.RangeEndUtc)
                {
                    Log("WARN", string.Format(CultureInfo.InvariantCulture,
                        "The control table was started with an end of {0:yyyy-MM-dd HH:mm}Z; keeping that (requested {1:yyyy-MM-dd HH:mm}Z). " +
                        "To cover a later period, use a separate table or run the ongoing feed.", originalEnd, _o.RangeEndUtc));
                    _o.RangeEndUtc = originalEnd;
                }
            }
            // A split that stopped part way before 2.4.12 left its parent Split with a half missing. Resuming skips Split
            // windows and plans only below the lowest window on record, so that hole was never planned again, and the
            // run ended "complete" for merge or finalize to refuse every time after. Its missing halves are planned now.
            foreach (var p in existing.Where(x => x.Status == WindowStatus.Split).ToList())
            {
                foreach (var half in MissingHalves(p, existing))
                {
                    await _store.InsertAsync(half, ct).ConfigureAwait(false);
                    existing.Add(half);
                    Log("WARN", string.Format(CultureInfo.InvariantCulture,
                        "{0}: its split stopped part way; {1} was never planned - planning it now.", p, half));
                }
            }
            if (_o.PriorSubmissionsUtc != null)
                lock (_submitLock) foreach (var t in _o.PriorSubmissionsUtc) _submitTimes.Enqueue(DateTime.SpecifyKind(t, DateTimeKind.Utc));
            if (_o.LaneRecordTypes != null && _o.LaneRecordTypes.Length > 0)
                foreach (var t in _o.LaneRecordTypes.Distinct(StringComparer.OrdinalIgnoreCase))
                    _lanes.Add(new LaneState { Name = t, RecordTypes = new[] { t }, Cursor = _o.RangeEndUtc, LastPlannedHours = _o.InitialWindowHours });
            else
                _lanes.Add(new LaneState { Name = null, RecordTypes = _o.RecordTypes, Cursor = _o.RangeEndUtc, LastPlannedHours = _o.InitialWindowHours });
            var strays = existing.Where(w => !_lanes.Any(l => l.Name == w.Lane)).ToList();
            if (strays.Count > 0)
                throw new InvalidOperationException(string.Format(CultureInfo.InvariantCulture,
                    "{0} window(s) on record belong to lane(s) this run does not have ({1}): the load was started with other record types. Run again with the load's own record types.",
                    strays.Count, string.Join(", ", strays.Select(w => w.Lane ?? "(one lane)").Distinct())));
            foreach (var w in existing.OrderByDescending(x => x.StartUtc))
            {
                _windows[w.WindowId] = w;
                var lane = LaneOf(w);
                if (w.StartUtc < lane.Cursor) lane.Cursor = w.StartUtc;
                if (w.SubmittedUtc.HasValue) lock (_submitLock) _submitTimes.Enqueue(w.SubmittedUtc.Value);

                switch (w.Status)
                {
                    case WindowStatus.Loaded:
                        _rowsBefore += w.RowsLoaded ?? 0;
                        break;
                    case WindowStatus.Split:
                        break;
                    case WindowStatus.Submitted:
                    case WindowStatus.Ready:
                    case WindowStatus.Downloading:
                        if (w.QueryId != null) { w.Status = WindowStatus.Submitted; inFlight.Add(w); }
                        else { w.Status = WindowStatus.Pending; pending.AddLast(w); }
                        break;
                    default:   // Pending, Failed: try again
                        w.Status = WindowStatus.Pending;
                        w.QueryId = null;
                        pending.AddLast(w);
                        break;
                }
            }
            lock (_submitLock)
            {
                var sorted = _submitTimes.OrderBy(t => t).ToList();
                _submitTimes.Clear();
                foreach (var t in sorted) _submitTimes.Enqueue(t);
            }

            // Seed each lane's density from its most recent completed window, if resuming; a single lane may be seeded
            // by the caller from the source's last load.
            foreach (var lane in _lanes)
            {
                var lastLoaded = existing.Where(w => w.Lane == lane.Name && w.Status == WindowStatus.Loaded && (w.ApproxRecords ?? w.RowsLoaded) != null)
                                         .OrderBy(w => w.StartUtc).FirstOrDefault();
                if (lastLoaded != null && lastLoaded.Hours > 0)
                    lane.Density = (double)(lastLoaded.ApproxRecords ?? lastLoaded.RowsLoaded ?? 0) / lastLoaded.Hours;
                if (lane.Density < 0 && lane.Name == null && _o.SeedRecordsPerHour >= 0) lane.Density = _o.SeedRecordsPerHour;
                lane.CountRatio = ClampRatio(_o.ReportedCountRatio);
                // The share the source's earlier loads found counts as PriorCount records already seen at that share, so
                // this load's first searches move it a little, not all the way: quiet hours can come to nearly all of
                // their count while the busy hours of the same source come to two thirds, and a first search of the one
                // kind must not make the next of the other kind look short.
                // Shared out among the lanes, so the share the load reports (all lanes summed) holds one prior, not one a lane.
                if (_o.ReportedCountRatio > 0)
                {
                    long prior = PriorCount / Math.Max(1, _lanes.Count);
                    lane.CountedReported = prior;
                    lane.CountedRows = (long)Math.Round(prior * ClampRatio(_o.ReportedCountRatio));
                }
                foreach (var w in existing.Where(w => w.Lane == lane.Name && w.Status == WindowStatus.Loaded && w.RowsLoaded.HasValue))
                {
                    // A search Microsoft marked failed may have brought a part of its records only. The run that loaded
                    // it learned nothing from it, and neither may this one: a third of an hour's records taken as that
                    // hour's usual share would let every later download of a third pass as whole. The flag is not kept
                    // in the control table; the note in the window's row is.
                    if (w.LastError != null && w.LastError.StartsWith(FailedSearchNote, StringComparison.Ordinal)) w.FromFailedSearch = true;
                    ObserveCount(lane, w, w.RowsLoaded.Value);
                    lane.LoadedAny = true;
                }
            }
            // The newest searches first, where the caller asked: a new load of one lane whose volume it gave, and whose
            // share of the counts is known (a lane with neither already sends one search before the rest).
            if (_o.ProbeSearches > 0 && existing.Count == 0 && _lanes.Count == 1 && _lanes[0].Density > 0 && _o.ReportedCountRatio > 0)
            {
                _lanes[0].ProbeLeft = _o.ProbeSearches;
                Log("INFO", string.Format(CultureInfo.InvariantCulture,
                    "The newest {0} search(es) are sent first; the rest of the range is planned from what they find.", _o.ProbeSearches));
            }
            if (_o.ReportedCountRatio > 0 && _o.ReportedCountRatio < 0.95)
                Log("INFO", string.Format(CultureInfo.InvariantCulture,
                    "Microsoft's record count runs high for this source: its downloads have come to about {0:N0}% of it. A search's hours are searched again only when its download is under {1:N0}% of its count.",
                    100 * ClampRatio(_o.ReportedCountRatio), 100 * ClampRatio(_o.ReportedCountRatio) * ShortShare));
            foreach (var w in inFlight) LaneOf(w).InFlight++;
            if (_lanes.Count > 1)
                Log("INFO", string.Format(CultureInfo.InvariantCulture, "Each record type is searched on its own, with windows sized for its own volume: {0}.",
                    string.Join(", ", _lanes.Select(l => l.Name))));
            Volatile.Write(ref _queriesInFlight, inFlight.Count);

            if (existing.Count > 0)
            {
                Log("INFO", string.Format(CultureInfo.InvariantCulture,
                    "Resuming: {0} windows on record ({1} loaded), {2} to re-poll, {3} to (re)submit; planning continues below {4:yyyy-MM-dd HH:mm}.",
                    existing.Count, existing.Count(w => w.Status == WindowStatus.Loaded), inFlight.Count, pending.Count, _lanes.Max(l => l.Cursor)));
            }

            _phase = "Running";
            bool announcedBudget = false;

            while (!ct.IsCancellationRequested)
            {
                // a) Windows handed back by downloaders (row count hit the cap
                //    and the service did not say whether it truncated).
                while (_resplit.TryDequeue(out var r))
                    await SplitAsync(r, pending, "download returned ~cap rows; re-querying as two halves", ct).ConfigureAwait(false);
                while (_resplitShort.TryDequeue(out var r))
                    { _shortSplit[r.WindowId] = true; await SplitAsync(r, pending, ShortSplitReason + "; searching again as two halves", ct).ConfigureAwait(false); }
                while (_resubmit.TryDequeue(out var r))
                    await RetryOrSplitAsync(r, pending, ct).ConfigureAwait(false);

                // b) Poll queries in flight.
                foreach (var w in inFlight.ToList())
                {
                    ct.ThrowIfCancellationRequested();
                    QueryState st;
                    try { st = await GetQueryStateAsync(w.QueryId, ct).ConfigureAwait(false); }
                    catch (Exception ex) when (!(ex is OperationCanceledException) && !(ex is FatalGraphException))
                    {
                        Log("WARN", "Status check failed for " + w + ": " + ex.GetBaseException().Message);
                        continue;
                    }

                    if (st.NotFound)
                    {
                        if (inFlight.Remove(w)) LaneOf(w).InFlight--;
                        Log("WARN", w + ": query " + w.QueryId + " no longer exists - resubmitting.");
                        w.QueryId = null; w.Status = WindowStatus.Pending;
                        await _store.UpdateAsync(w, ct).ConfigureAwait(false);
                        pending.AddFirst(w);
                        continue;
                    }

                    var status = (st.Status ?? "").ToLowerInvariant();
                    // Microsoft can mark a search failed although it found records, and they still download. Load them
                    // rather than retry a window that will fail the same way; one over the record cap is split as usual.
                    var fromFailed = false;
                    if (status == "failed" && (st.ApproxRecords ?? 0) > 0)
                    {
                        fromFailed = true;
                        Log("WARN", w + ": Microsoft marked the search failed but it found ~" + st.ApproxRecords + " records - " +
                            (st.CapExceeded == true ? "over the record cap, so handled as a capped search." : "loading them."));
                        status = "succeeded";
                    }
                    if (status == "succeeded")
                    {
                        if (inFlight.Remove(w)) LaneOf(w).InFlight--;
                        w.FromFailedSearch = fromFailed;
                        w.ApproxRecords = st.ApproxRecords;
                        w.CapExceeded = st.CapExceeded;
                        if (st.RecordCap.HasValue && st.RecordCap.Value > 0) w.RecordCap = st.RecordCap.Value;

                        if (st.CapExceeded == true)
                        {
                            long cap = w.RecordCap > 0 ? w.RecordCap : _o.AssumedRecordCap;
                            ObserveDensity(w, Math.Max(cap, st.ApproxRecords ?? 0));
                            if (w.Hours > _o.MinWindowHours * 2)
                            {
                                await SplitAsync(w, pending, string.Format(CultureInfo.InvariantCulture,
                                    "service reports the {0:N0}-record cap was exceeded", cap), ct).ConfigureAwait(false);
                                continue;
                            }
                            Log("WARN", w + ": over the record cap even at the minimum window size - loading what the service returned.");
                        }
                        else if (st.ApproxRecords.HasValue)
                        {
                            ObserveDensity(w, st.ApproxRecords.Value);
                        }

                        w.Status = WindowStatus.Ready;
                        await _store.UpdateAsync(w, ct).ConfigureAwait(false);
                        Interlocked.Increment(ref _windowsInDownload);
                        _ready.Writer.TryWrite(w);
                        Log("INFO", string.Format(CultureInfo.InvariantCulture, "{0}: search complete{1} - queued for download.",
                            w, st.ApproxRecords.HasValue ? string.Format(CultureInfo.InvariantCulture, ", ~{0:N0} records", st.ApproxRecords.Value) : ""));
                    }
                    else if (status == "failed" || status == "cancelled")
                    {
                        if (inFlight.Remove(w)) LaneOf(w).InFlight--;
                        var raw = st.Raw ?? "";
                        w.LastError = "audit search " + status + (raw.Length == 0 ? "" : ": " + raw.Substring(0, Math.Min(1500, raw.Length)));
                        Log("WARN", w + ": " + w.LastError);
                        await RetryOrSplitAsync(w, pending, ct).ConfigureAwait(false);
                    }
                    else if (w.SubmittedUtc.HasValue && DateTime.UtcNow - w.SubmittedUtc.Value > TimeSpan.FromMinutes(_o.QueryTimeoutMinutes))
                    {
                        if (inFlight.Remove(w)) LaneOf(w).InFlight--;
                        w.LastError = "audit search still '" + status + "' after " + _o.QueryTimeoutMinutes + " minutes";
                        await RetryOrSplitAsync(w, pending, ct).ConfigureAwait(false);
                    }
                }
                Volatile.Write(ref _queriesInFlight, inFlight.Count);

                // c) Submit more, within the in-flight cap and the rolling budget.
                while (inFlight.Count < _o.MaxQueriesInFlight && !ct.IsCancellationRequested)
                {
                    var blocked = new DateTime(Interlocked.Read(ref _submitBlockedUntilTicks), DateTimeKind.Utc);
                    if (DateTime.UtcNow < blocked) break;

                    int used;
                    DateTime oldest;
                    lock (_submitLock) { PruneSubmitTimes(); used = _submitTimes.Count; oldest = used > 0 ? _submitTimes.Peek() : DateTime.UtcNow; }
                    if (used >= _o.MaxSubmissionsPer24h)
                    {
                        var until = oldest.AddHours(24).AddMinutes(1);
                        Interlocked.Exchange(ref _submitBlockedUntilTicks, until.Ticks);
                        if (!announcedBudget)
                        {
                            Log("WARN", string.Format(CultureInfo.InvariantCulture,
                                "Submission budget reached ({0} in the last 24h). Next submission at {1:yyyy-MM-dd HH:mm}Z; downloads continue meanwhile.",
                                used, until));
                            announcedBudget = true;
                        }
                        break;
                    }
                    announcedBudget = false;

                    AuditWindow next = null;
                    if (pending.First != null) { next = pending.First.Value; pending.RemoveFirst(); }
                    // A lane with nothing known yet of how busy it is: one search first, and the rest sized from what
                    // it finds. Planned blind, a busy source (a SharePoint tenant of 300,000 records an hour) sent a
                    // dozen searches each over the record cap, every one split and searched again: hours and the
                    // day's budget.
                    else if (NextLane() is LaneState lane)
                    {
                        next = PlanNext(lane);
                        await _store.InsertAsync(next, ct).ConfigureAwait(false);
                        _windows[next.WindowId] = next;
                        if (lane.ProbeLeft > 0)
                        {
                            lane.Probes.Add(next);
                            Interlocked.Increment(ref _probesSent);
                            // The last of them is out, or the range is used up: wait for their counts.
                            if (--lane.ProbeLeft == 0 || lane.Cursor <= _o.RangeStartUtc) { lane.ProbeLeft = 0; lane.ProbeWait = true; }
                        }
                    }
                    else break;

                    SubmitOutcome outcome;
                    try { outcome = await SubmitAsync(next, ct).ConfigureAwait(false); }
                    catch (FatalGraphException) { pending.AddFirst(next); throw; }
                    if (outcome == SubmitOutcome.Submitted)
                    {
                        inFlight.Add(next);
                        LaneOf(next).InFlight++;
                    }
                    else if (outcome == SubmitOutcome.Throttled)
                    {
                        pending.AddFirst(next);
                        break;
                    }
                    else
                    {
                        await RetryOrSplitAsync(next, pending, ct).ConfigureAwait(false);
                        break;
                    }
                }
                Volatile.Write(ref _queriesInFlight, inFlight.Count);

                // d) Done when nothing is left anywhere upstream of the writers.
                if (pending.Count == 0 && inFlight.Count == 0 && _lanes.All(l => l.Cursor <= _o.RangeStartUtc) &&
                    Volatile.Read(ref _windowsInDownload) == 0 && _resplit.IsEmpty && _resplitShort.IsEmpty && _resubmit.IsEmpty)
                {
                    break;
                }

                await Task.Delay(TimeSpan.FromSeconds(inFlight.Count > 0 ? _o.StatusPollSeconds : 2), ct).ConfigureAwait(false);
            }

            _phase = "Draining";
            _ready.Writer.TryComplete();
        }

        void PruneSubmitTimes()
        {
            var cutoff = DateTime.UtcNow.AddHours(-24);
            while (_submitTimes.Count > 0 && _submitTimes.Peek() < cutoff) _submitTimes.Dequeue();
        }

        // Called from the planner and from the SQL writers (TryFinishAsync), so the
        // write is volatile and PlanNext reads it once.
        void ObserveDensity(AuditWindow w, long records)
        {
            if (w.Hours <= 0) return;
            var lane = LaneOf(w);
            Volatile.Write(ref lane.Density, records / w.Hours);
        }

        // The lane to plan a window for next, or null when none has anything left to plan or may plan now. A lane
        // never measured goes first, with one search at a time until it is; then the lane with the most records
        // still to search, so the busiest type is never left until last.
        LaneState NextLane()
        {
            LaneState best = null;
            double bestLeft = -1;
            foreach (var l in _lanes)
            {
                if (l.Cursor <= _o.RangeStartUtc) continue;
                if (l.ProbeWait)
                {
                    // The searches sent first are still being run (or a half of one over the record limit is): the
                    // rest is not planned until every one has said what it found.
                    if (l.InFlight > 0)
                    {
                        if (!l.ProbeWaitFrom.HasValue) l.ProbeWaitFrom = DateTime.UtcNow;
                        if (_o.ProbeWaitMinutes <= 0 || (DateTime.UtcNow - l.ProbeWaitFrom.Value).TotalMinutes < _o.ProbeWaitMinutes) continue;
                        Log("WARN", string.Format(CultureInfo.InvariantCulture,
                            "{0} of the searches sent first still running after {1:0.##} minutes: the rest of the range is not kept waiting for it.", l.InFlight, _o.ProbeWaitMinutes));
                    }
                    l.ProbeWait = false;
                    ProbesAnswered(l);
                }
                if (l.VerifyingShort)
                {
                    if (l.InFlight > 0 || Measuring(l) || !_resplitShort.IsEmpty) continue;
                    l.VerifyingShort = false;
                }
                // Nothing known of how the source's counts run: one search is downloaded before the rest are sent. Sent
                // a dozen at once, a source whose counts run high had every one of them searched again as two halves.
                if (!l.LoadedAny && _o.ReportedCountRatio <= 0 && (l.InFlight > 0 || Measuring(l))) continue;
                double density = Volatile.Read(ref l.Density);
                if (density < 0)
                {
                    // Still measuring while its first window is searched or downloaded: Graph does not always
                    // report a count, and then the window's rows, once written, are the measure.
                    if (l.InFlight > 0 || Measuring(l)) continue;
                    return l;
                }
                double left = (l.Cursor - _o.RangeStartUtc).TotalHours * Math.Max(density, 1);
                if (left > bestLeft) { best = l; bestLeft = left; }
            }
            return best;
        }

        // The searches sent first have all been answered: the rest of the range is sized from the busier of them, by
        // Microsoft's count, so a day busier than the source's recent loads is not planned in searches over the limit.
        // Never from less than the caller gave: the newest hours can be quiet ones, and say nothing of the day before.
        void ProbesAnswered(LaneState l)
        {
            double busiest = -1, hours = 0; long found = 0;
            foreach (var p in l.Probes)
            {
                // A search over the record limit was split: its halves say what its hours hold.
                var parts = p.Status == WindowStatus.Split ? _windows.Values.Where(w => w.ParentWindowId == p.WindowId).ToList() : new List<AuditWindow> { p };
                foreach (var w in parts)
                {
                    if (!w.ApproxRecords.HasValue || w.Hours <= 0) continue;
                    found += w.ApproxRecords.Value; hours += w.Hours;
                    busiest = Math.Max(busiest, w.ApproxRecords.Value / w.Hours);
                }
            }
            double given = Math.Max(0, _o.SeedRecordsPerHour);
            Volatile.Write(ref l.Density, Math.Max(given, busiest));
            if (busiest < 0)
            {
                Log("INFO", string.Format(CultureInfo.InvariantCulture,
                    "The searches sent first gave no count: the rest of the range is planned for the {0:N0} an hour the source's recent loads brought.", given));
                return;
            }
            Log("INFO", string.Format(CultureInfo.InvariantCulture,
                "The searches sent first found ~{0:N0} records in {1:N1} h ({2:N0} an hour at the busiest, {3:N0} expected from the source's recent loads): the rest of the range is planned for {4:N0} an hour.",
                found, hours, Math.Max(0, busiest), given, Math.Max(given, busiest)));
        }

        bool Measuring(LaneState l) =>
            _windows.Values.Any(w => w.Lane == l.Name && w.Status != WindowStatus.Loaded && w.Status != WindowStatus.Split && w.Status != WindowStatus.Failed);

        AuditWindow PlanNext(LaneState lane)
        {
            // density < 0: nothing observed yet. 0: the last window was empty, which
            // must widen the next one (sparse tenants, days past retention) rather
            // than fall back to the initial size and exhaust the submission budget.
            double density = Volatile.Read(ref lane.Density);
            double hours = density < 0 ? _o.InitialWindowHours
                         : density == 0 ? _o.MaxWindowHours
                         : _o.TargetRecordsPerWindow / density;
            // Grow cautiously: twofold a window, eightfold after an empty one (a quiet type then crosses 180 days in a
            // few searches, not a dozen, and one busy day after quiet ones is split, not missed).
            if (density >= 0) hours = Math.Min(hours, lane.LastPlannedHours * (density == 0 ? 8 : 2));
            hours = Math.Max(_o.MinWindowHours, Math.Min(_o.MaxWindowHours, hours));
            if (hours >= 1) hours = Math.Floor(hours);                           // whole hours when possible

            var start = lane.Cursor.AddMinutes(-Math.Round(hours * 60));
            if (start < _o.RangeStartUtc) start = _o.RangeStartUtc;

            var w = new AuditWindow { StartUtc = start, EndUtc = lane.Cursor, Status = WindowStatus.Pending, Lane = lane.Name };
            lane.Cursor = start;
            lane.LastPlannedHours = hours;
            return w;
        }

        async Task SplitAsync(AuditWindow w, LinkedList<AuditWindow> pending, string reason, CancellationToken ct)
        {
            var span = w.EndUtc - w.StartUtc;
            var mid = w.StartUtc.AddMinutes(Math.Floor(span.TotalMinutes / 2));
            if (mid <= w.StartUtc || mid >= w.EndUtc)
            {
                Log("ERROR", w + ": cannot split further (" + reason + ").");
                w.Status = WindowStatus.Failed;
                w.LastError = reason;
                await _store.UpdateAsync(w, ct).ConfigureAwait(false);
                return;
            }

            w.Status = WindowStatus.Split;
            w.LastError = reason;
            var older = w.Part(w.StartUtc, mid);
            var newer = w.Part(mid, w.EndUtc);
            await _store.SplitAsync(w, older, newer, ct).ConfigureAwait(false);
            _windows[older.WindowId] = older;
            _windows[newer.WindowId] = newer;
            pending.AddFirst(older);
            pending.AddFirst(newer);
            Log("INFO", string.Format(CultureInfo.InvariantCulture, "{0}: split ({1}) into {2} and {3}.", w, reason, newer, older));
        }

        // The parts of a Split window's range that none of its halves covers, as new windows: both halves, cut where
        // SplitAsync cuts, when neither was written.
        static List<AuditWindow> MissingHalves(AuditWindow parent, List<AuditWindow> all)
        {
            var missing = new List<AuditWindow>();
            var halves = all.Where(x => x.ParentWindowId == parent.WindowId).OrderBy(x => x.StartUtc).ToList();
            if (halves.Count == 0)
            {
                var mid = parent.StartUtc.AddMinutes(Math.Floor((parent.EndUtc - parent.StartUtc).TotalMinutes / 2));
                if (mid > parent.StartUtc && mid < parent.EndUtc)
                {
                    missing.Add(parent.Part(parent.StartUtc, mid));
                    missing.Add(parent.Part(mid, parent.EndUtc));
                }
                else missing.Add(parent.Part(parent.StartUtc, parent.EndUtc));
                return missing;
            }
            var at = parent.StartUtc;
            foreach (var h in halves)
            {
                if (h.StartUtc > at) missing.Add(parent.Part(at, h.StartUtc));
                if (h.EndUtc > at) at = h.EndUtc;
            }
            if (at < parent.EndUtc) missing.Add(parent.Part(at, parent.EndUtc));
            return missing;
        }

        async Task RetryOrSplitAsync(AuditWindow w, LinkedList<AuditWindow> pending, CancellationToken ct)
        {
            w.QueryId = null;
            if (w.Submissions < 2)
            {
                Log("WARN", w + ": " + (w.LastError ?? "submission failed") + " - retrying.");
                w.Status = WindowStatus.Pending;
                await _store.UpdateAsync(w, ct).ConfigureAwait(false);
                pending.AddLast(w);
            }
            else if (w.Hours > _o.MinWindowHours * 2)
            {
                await SplitAsync(w, pending, (w.LastError ?? "repeated failures"), ct).ConfigureAwait(false);
            }
            else if (w.Submissions < _o.MaxWindowAttempts)
            {
                w.Status = WindowStatus.Pending;
                await _store.UpdateAsync(w, ct).ConfigureAwait(false);
                pending.AddLast(w);
            }
            else
            {
                w.Status = WindowStatus.Failed;
                await _store.UpdateAsync(w, ct).ConfigureAwait(false);
                Log("ERROR", w + ": giving up after " + w.Submissions + " submissions (" + w.LastError + "). Re-run to retry it.");
            }
        }

        enum SubmitOutcome { Submitted, Throttled, Failed }

        async Task<SubmitOutcome> SubmitAsync(AuditWindow w, CancellationToken ct)
        {
            var body = new Dictionary<string, object>
            {
                ["@odata.type"] = "#microsoft.graph.security.auditLogQuery",
                ["displayName"] = string.Format(CultureInfo.InvariantCulture, "{2} {0:yyyyMMdd-HHmm}-{1:yyyyMMdd-HHmm}{3}", w.StartUtc, w.EndUtc, _o.SearchNamePrefix, w.Lane == null ? "" : " " + w.Lane),
                ["filterStartDateTime"] = w.StartUtc.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", CultureInfo.InvariantCulture),
                ["filterEndDateTime"] = w.EndUtc.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", CultureInfo.InvariantCulture),
            };
            if (_o.Operations != null && _o.Operations.Length > 0) body["operationFilters"] = _o.Operations;
            var recordTypes = LaneOf(w).RecordTypes;
            if (recordTypes != null && recordTypes.Length > 0) body["recordTypeFilters"] = recordTypes;

            /* A search by record type goes to beta: v1.0's list of record types lacks the newer ones and may refuse
               them. The service filter is named differently in each: v1.0 takes a list (serviceFilters), beta one
               service (serviceFilter). A source that names record types and more than one service is refused by the
               loader, so nothing is dropped here without a word. */
            bool byType = recordTypes != null && recordTypes.Length > 0;
            var submitVersion = byType ? "/beta" : "/v1.0";
            if (_o.Services != null && _o.Services.Length > 0)
            {
                if (byType) body["serviceFilter"] = _o.Services[0];
                else body["serviceFilters"] = _o.Services;
            }
            var json = JsonSerializer.Serialize(body);

            var resp = await SendControlAsync(HttpMethod.Post, _o.GraphBaseUrl + submitVersion + "/security/auditLog/queries", json, ct).ConfigureAwait(false);
            if (resp.Status == 429)
            {
                Interlocked.Increment(ref _submitThrottles);
                var wait = resp.RetryAfter ?? TimeSpan.FromMinutes(5);
                Interlocked.Exchange(ref _submitBlockedUntilTicks, (DateTime.UtcNow + wait).Ticks);
                Log("WARN", string.Format(CultureInfo.InvariantCulture,
                    "Audit search submission throttled (429). Waiting {0:N0} min before the next submission; downloads continue.", wait.TotalMinutes));
                return SubmitOutcome.Throttled;
            }
            if (resp.Status == 400 || resp.Status == 403)
            {
                // Not transient: a bad filter or a missing permission/role. Retrying or
                // splitting would only burn the tenant's submission budget.
                throw new GraphRequestException(resp.Status, resp.Body,
                    "audit search submission" + (resp.Status == 403
                        ? " (the signed-in account needs AuditLogsQuery.Read.All consented AND an Audit Reader/Manager role in Purview)"
                        : ""));
            }
            if (resp.Status < 200 || resp.Status > 299)
            {
                w.Submissions++;
                w.LastError = "submit failed: HTTP " + resp.Status + " " + resp.Body;
                Log("WARN", w + ": " + w.LastError);
                return SubmitOutcome.Failed;
            }

            using (var doc = JsonDocument.Parse(resp.Body))
            {
                w.QueryId = doc.RootElement.GetProperty("id").GetString();
            }
            w.Submissions++;
            w.Status = WindowStatus.Submitted;
            w.SubmittedUtc = DateTime.UtcNow;
            w.LastError = null;
            await _store.UpdateAsync(w, ct).ConfigureAwait(false);
            lock (_submitLock) _submitTimes.Enqueue(w.SubmittedUtc.Value);
            Interlocked.Increment(ref _submissions);
            Log("INFO", string.Format(CultureInfo.InvariantCulture, "{0}: submitted ({1:N1}h, query {2}).", w, w.Hours, w.QueryId));
            return SubmitOutcome.Submitted;
        }

        sealed class QueryState
        {
            public bool NotFound;
            public string Status;
            public bool? CapExceeded;
            public long? RecordCap;
            public long? ApproxRecords;
            public string Raw;   // Microsoft's whole answer, for the log when a search fails
        }

        async Task<QueryState> GetQueryStateAsync(string queryId, CancellationToken ct)
        {
            if (_useBeta)
            {
                var b = await SendControlAsync(HttpMethod.Get, _o.GraphBaseUrl + "/beta/security/auditLog/queries/" + queryId, null, ct).ConfigureAwait(false);
                if (b.Status >= 200 && b.Status < 300) return ParseQueryState(b.Body);
                if (b.Status != 429)
                {
                    _useBeta = false;
                    Log("WARN", "Beta status endpoint unavailable (HTTP " + b.Status + ") - using v1.0. Over-cap windows will be detected by row count instead.");
                }
                else
                {
                    return new QueryState { Status = "running" };   // treat as not-yet-known; poll again later
                }
            }

            var v = await SendControlAsync(HttpMethod.Get, _o.GraphBaseUrl + "/v1.0/security/auditLog/queries/" + queryId, null, ct).ConfigureAwait(false);
            if (v.Status == 404) return new QueryState { NotFound = true };
            if (v.Status == 429) return new QueryState { Status = "running" };
            if (v.Status == 403) throw new FatalGraphException(new GraphRequestException(v.Status, v.Body, "status " + queryId));
            if (v.Status < 200 || v.Status > 299) throw new GraphRequestException(v.Status, v.Body, "status " + queryId);
            return ParseQueryState(v.Body);
        }

        static QueryState ParseQueryState(string json)
        {
            using (var doc = JsonDocument.Parse(json))
            {
                var r = doc.RootElement;
                var s = new QueryState();
                if (r.TryGetProperty("status", out var st) && st.ValueKind == JsonValueKind.String) s.Status = st.GetString();
                if (r.TryGetProperty("isRecordCountLimitExceeded", out var ex) &&
                    (ex.ValueKind == JsonValueKind.True || ex.ValueKind == JsonValueKind.False)) s.CapExceeded = ex.GetBoolean();
                if (r.TryGetProperty("recordCountLimit", out var cap) && cap.ValueKind == JsonValueKind.Number) s.RecordCap = cap.GetInt64();
                if (r.TryGetProperty("approximateReturnedRecordCount", out var ap) && ap.ValueKind == JsonValueKind.Number) s.ApproxRecords = ap.GetInt64();
                s.Raw = json;
                return s;
            }
        }

        struct ControlResponse
        {
            public int Status;
            public string Body;
            public TimeSpan? RetryAfter;
        }

        /// <summary>Low-volume control-plane calls (submit / status). Not subject to the page limiter.</summary>
        async Task<ControlResponse> SendControlAsync(HttpMethod method, string url, string jsonBody, CancellationToken ct)
        {
            for (int attempt = 1; ; attempt++)
            {
                long tv = Interlocked.Read(ref _tokenVersion);
                try
                {
                    using (var req = new HttpRequestMessage(method, url))
                    {
                        req.Headers.Authorization = new AuthenticationHeaderValue("Bearer", _token);
                        req.Headers.Accept.Add(new MediaTypeWithQualityHeaderValue("application/json"));
                        req.Headers.Add("client-request-id", Guid.NewGuid().ToString());
                        if (jsonBody != null) req.Content = new StringContent(jsonBody, Encoding.UTF8, "application/json");

                        using (var resp = await _http.SendAsync(req, ct).ConfigureAwait(false))
                        {
                            int code = (int)resp.StatusCode;
                            if (code != 401) Interlocked.Exchange(ref _rejectedSinceTicks, 0);
                            if (code == 401)
                            {
                                await WaitForFreshTokenAsync(tv, ct).ConfigureAwait(false);
                                continue;
                            }
                            if ((code >= 500 || code == 408) && attempt < 5)
                            {
                                await Task.Delay(Backoff(attempt), ct).ConfigureAwait(false);
                                continue;
                            }
                            return new ControlResponse
                            {
                                Status = code,
                                Body = await resp.Content.ReadAsStringAsync(ct).ConfigureAwait(false),
                                RetryAfter = RetryAfterOf(resp)
                            };
                        }
                    }
                }
                catch (HttpRequestException) when (attempt < 5)
                {
                    await Task.Delay(Backoff(attempt), ct).ConfigureAwait(false);
                }
                catch (TaskCanceledException) when (!ct.IsCancellationRequested && attempt < 5)
                {
                    await Task.Delay(Backoff(attempt), ct).ConfigureAwait(false);   // HttpClient timeout
                }
                catch (System.IO.IOException) when (attempt < 5)
                {
                    await Task.Delay(Backoff(attempt), ct).ConfigureAwait(false);
                }
            }
        }

        // ---------------- downloads -------------------------------------------

        async Task DownloadLoopAsync(CancellationToken ct)
        {
            await foreach (var w in _ready.Reader.ReadAllAsync(ct).ConfigureAwait(false))
            {
                Interlocked.Increment(ref _downloadingNow);
                try
                {
                    await DownloadWindowAsync(w, ct).ConfigureAwait(false);
                }
                catch (FatalGraphException)
                {
                    throw;
                }
                catch (GraphRequestException gx) when ((gx.StatusCode == 400 || gx.StatusCode == 403) && w.FromFailedSearch)
                {
                    // A search Microsoft marked failed reported records but will not serve them: search the window
                    // again, as a failed search always was, rather than stop the whole load. Rows of this attempt are
                    // superseded by the next attempt's, as for any re-download.
                    w.FromFailedSearch = false;
                    w.LastError = "audit search failed and its records could not be downloaded: " + gx.Message;
                    Log("WARN", w + ": " + w.LastError + " - searching it again.");
                    _resubmit.Enqueue(w);                         // enqueue before decrement (planner termination check)
                    Interlocked.Decrement(ref _windowsInDownload);
                }
                catch (GraphRequestException gx) when (gx.StatusCode == 400 || gx.StatusCode == 403)
                {
                    throw new FatalGraphException(gx);
                }
                catch (Exception ex) when (!(ex is OperationCanceledException && ct.IsCancellationRequested))
                {
                    w.LastError = "download: " + ex.GetBaseException().Message;
                    if (w.Attempts < _o.MaxWindowAttempts)
                    {
                        Log("WARN", w + ": " + w.LastError + " - will re-download (attempt " + (w.Attempts + 1) + ").");
                        w.Status = WindowStatus.Ready;
                        await _store.UpdateAsync(w, ct).ConfigureAwait(false);
                        await Task.Delay(TimeSpan.FromSeconds(30), ct).ConfigureAwait(false);
                        _ready.Writer.TryWrite(w);      // still counted in _windowsInDownload
                    }
                    else
                    {
                        w.Status = WindowStatus.Failed;
                        await _store.UpdateAsync(w, ct).ConfigureAwait(false);
                        Log("ERROR", w + ": " + w.LastError + " - giving up after " + w.Attempts + " attempts. Re-run to retry it.");
                        Interlocked.Decrement(ref _windowsInDownload);
                    }
                }
                finally
                {
                    _downloading.TryRemove(w.WindowId, out _);
                    Interlocked.Decrement(ref _downloadingNow);
                }
            }
        }

        // Whether a download leaves the streams to others for now: more searches are downloading than there are
        // streams, and as many as there are streams are further along than this one (by records so far, the older
        // search first where they are level).
        bool MustYield(AttemptState st)
        {
            if (!_o.FavorFurthestDownloads) return false;
            int streams = _limiter.Limit;
            if (_downloading.Count <= streams) return false;
            long mine = Volatile.Read(ref st.Rows);
            int ahead = 0;
            foreach (var other in _downloading.Values)
            {
                if (ReferenceEquals(other, st)) continue;
                long rows = Volatile.Read(ref other.Rows);
                if (rows > mine || (rows == mine && other.Window.WindowId < st.Window.WindowId)) ahead++;
            }
            return ahead >= streams;
        }

        async Task DownloadWindowAsync(AuditWindow w, CancellationToken ct)
        {
            w.Attempts++;
            w.Status = WindowStatus.Downloading;
            await _store.UpdateAsync(w, ct).ConfigureAwait(false);

            var st = new AttemptState(w, w.Attempts);
            _downloading[w.WindowId] = st;
            string baseUrl = _o.GraphBaseUrl + "/v1.0/security/auditLog/queries/" + w.QueryId + "/records";
            string url = _useTop ? baseUrl + "?$top=" + _o.PageSize.ToString(CultureInfo.InvariantCulture) : baseUrl;
            bool firstPage = true;
            var batch = NewBatch(st);

            while (url != null)
            {
                JsonDocument doc;
                try
                {
                    doc = await GetPageAsync(url, ct, st).ConfigureAwait(false);
                }
                catch (GraphRequestException gx) when (firstPage && gx.StatusCode == 400 && _useTop)
                {
                    _useTop = false;
                    Log("WARN", "Service rejected $top=" + _o.PageSize + " - falling back to the default page size.");
                    url = baseUrl;
                    continue;
                }
                firstPage = false;

                using (doc)
                {
                    var root = doc.RootElement;
                    int n = 0;
                    if (root.TryGetProperty("value", out var values) && values.ValueKind == JsonValueKind.Array)
                    {
                        foreach (var rec in values.EnumerateArray())
                        {
                            var row = MapRow(rec, st);
                            if (row == null) continue;
                            batch.Rows.Add(row);
                            n++;
                            if (batch.Rows.Count >= _o.BatchRows)
                            {
                                await EnqueueAsync(batch, ct).ConfigureAwait(false);
                                batch = NewBatch(st);
                            }
                        }
                    }
                    Volatile.Write(ref st.Rows, st.Rows + n);
                    Interlocked.Add(ref _rowsDownloaded, n);
                    Interlocked.Increment(ref _pages);

                    url = root.TryGetProperty("@odata.nextLink", out var next) && next.ValueKind == JsonValueKind.String
                        ? next.GetString() : null;
                    // The access token goes with the next page's request: only to the host the first page came from.
                    if (url != null && !SameAuthority(url, baseUrl))
                        throw new FatalGraphException(new InvalidOperationException(
                            "Graph's next page link named another host; the access token was not sent there. Run again to resume."));
                }
            }

            if (batch.Rows.Count > 0) await EnqueueAsync(batch, ct).ConfigureAwait(false);

            // Fallback truncation check when the service did not report the cap flag.
            long cap = w.RecordCap > 0 ? w.RecordCap : _o.AssumedRecordCap;
            double usual = UsualShare(w);
            if (IsAtCapUnreported(w, st.Rows, cap, usual) && w.Hours > _o.MinWindowHours * 2)
            {
                Log("WARN", string.Format(CultureInfo.InvariantCulture,
                    "{0}: {1:N0} rows is at the ~{2:N0} record cap and the service did not report truncation - discarding this attempt and splitting.",
                    w, st.Rows, cap));
                _resplit.Enqueue(w);                          // enqueue before decrement (planner termination check)
                Interlocked.Decrement(ref _windowsInDownload);
                return;
            }

            // Far fewer records than the search reported (a live SharePoint search: about 1.5 million downloaded of 1.9
            // million reported): the search is run again as two halves, which come back smaller and are checked the
            // same way. Microsoft's count is approximate, so only a large gap does this, only above the minimum window,
            // and records already downloaded are not lost: the halves bring them back and the merge keeps one of each.
            if (IsShortDownload(w, st.Rows, usual) && w.Hours > _o.MinWindowHours * 2 && !HalfOfShortSplit(w))
            {
                Log("WARN", string.Format(CultureInfo.InvariantCulture,
                    "{0}: {1:N0} records downloaded of ~{2:N0} the search reported ({3:N0}%) - searching these hours again as two halves.",
                    w, st.Rows, w.ApproxRecords, 100.0 * st.Rows / w.ApproxRecords.Value));
                LaneOf(w).VerifyingShort = true;
                _resplitShort.Enqueue(w);                     // enqueue before decrement (planner termination check)
                Interlocked.Decrement(ref _windowsInDownload);
                return;
            }

            Interlocked.Exchange(ref st.DownloadDone, 1);
            if (Interlocked.CompareExchange(ref st.Outstanding, 0, 0) == 0)
                await TryFinishAsync(st, ct).ConfigureAwait(false);
            Interlocked.Decrement(ref _windowsInDownload);
        }

        // A half of a window split because it came back short, known from this run or, after a restart, from the
        // reason its parent's row keeps.
        bool HalfOfShortSplit(AuditWindow w) =>
            w.ParentWindowId.HasValue &&
            (_shortSplit.ContainsKey(w.ParentWindowId.Value) ||
             (_windows.TryGetValue(w.ParentWindowId.Value, out var p) && p.LastError != null && p.LastError.StartsWith(ShortSplitReason, StringComparison.Ordinal)));

        const string ShortSplitReason = "fewer records downloaded than the search reported";
        const string FailedSearchNote = "loaded from a search Microsoft marked failed";   // read back when a load is resumed

        /// <summary>
        /// A download that may have been cut off at the record cap with nothing from the service to say so: no cap flag,
        /// rows at the cap (98% of it or more), and no count from the search to hold the download against. A search
        /// that reported its count is judged by that count instead (IsShortDownload): one that found a million records
        /// and downloaded a million is whole, and is not thrown away to be searched again as two.
        /// </summary>
        internal static bool IsAtCapUnreported(AuditWindow w, long rows, long cap, double usualRatio = 1.0) =>
            w.CapExceeded == null && rows >= (long)(cap * 0.98) && !(w.ApproxRecords.HasValue && w.ApproxRecords.Value > 0 && rows >= w.ApproxRecords.Value * ShortShare * ClampRatio(usualRatio));

        /// <summary>
        /// Downloaded under 85% of what a reported count of at least 50,000 usually comes to for the source, from a
        /// search Microsoft did not mark failed. usualRatio is the share of the count the source's downloads have come
        /// to (1: the count itself): where the count runs 30% high, a download of 70% of it is whole.
        /// </summary>
        internal static bool IsShortDownload(AuditWindow w, long rows, double usualRatio = 1.0) =>
            !w.FromFailedSearch && w.ApproxRecords.HasValue && w.ApproxRecords.Value >= MinCountToJudge && rows < w.ApproxRecords.Value * ShortShare * ClampRatio(usualRatio);

        const double ShortShare = 0.85;
        const long MinCountToJudge = 50000;
        const long MinCountToLearn = 20000;   // the halves of the smallest search judged short are counted
        public const long PriorCount = 2000000;   // what the share kept from earlier loads weighs: as many records as two full searches

        /// <summary>A usual share is believed between 40% and 100%: under that, a download is taken as short whatever the source's history.</summary>
        internal static double ClampRatio(double r) => double.IsNaN(r) || r <= 0 ? 1.0 : Math.Max(0.4, Math.Min(1.0, r));

        /// <summary>Downloaded of reported, as a share; 0 when too little was reported to tell.</summary>
        internal static double RatioOf(long rows, long reported) => reported < MinCountToLearn ? 0 : ClampRatio((double)rows / reported);

        public const long HourPriorCount = 500000;   // what the source's share weighs in each hour of the day, beside that hour's own count
        public const double HourTeachMaxHours = 6;   // a longer search says nothing of one hour of the day, and is not counted by hour
        public const double HourJudgeMaxHours = 4;   // in a longer search the hours' shares, weighed by time, are no measure on their own

        /// <summary>
        /// The share of each hour of the day (UTC) in a search's range, 24 values that add up to 1: a search from
        /// 22:30 to 01:00 is 0.2 in hour 22 and 0.4 in each of hours 23 and 0.
        /// </summary>
        public static double[] HourShares(DateTime startUtc, DateTime endUtc)
        {
            var share = new double[24];
            double total = (endUtc - startUtc).TotalMinutes;
            if (total <= 0) return share;
            if (total >= 24 * 60 * 30) { for (int h = 0; h < 24; h++) share[h] = 1.0 / 24; return share; }   // a month or more: every hour alike
            var at = startUtc;
            while (at < endUtc)
            {
                var next = new DateTime(at.Year, at.Month, at.Day, at.Hour, 0, 0, at.Kind).AddHours(1);
                if (next > endUtc) next = endUtc;
                share[at.Hour] += (next - at).TotalMinutes / total;
                at = next;
            }
            return share;
        }

        /// <summary>
        /// The share of its count a search of these hours usually comes to: for each hour of the day it covers, that
        /// hour's own share (what earlier loads kept, priorReported and priorRows, plus what this load has counted),
        /// with the source's share (sourceRatio) weighing as HourPriorCount records beside it, so an hour with little
        /// counted stays at the source's share. Any array may be null. Between 40% and 100%, as every share is.
        /// The hours are weighed by time, as how many records each brought is not known. In a search of over
        /// HourJudgeMaxHours that crosses from quiet hours (nearly all of their count) into busy ones (two thirds of
        /// it), the few records of the quiet hours then weigh as much as the many of the busy ones: a whole download
        /// was judged short, and searched again at every load. There the share is the source's own where that is lower,
        /// but never under the lowest of its hours: weighed by records, it cannot be under that.
        /// </summary>
        public static double UsualShareOf(DateTime startUtc, DateTime endUtc, double sourceRatio, long[] priorReported, long[] priorRows, double[] seenReported, double[] seenRows)
        {
            double byTime = ShareByTime(startUtc, endUtc, sourceRatio, priorReported, priorRows, seenReported, seenRows, out double lowest);
            if ((endUtc - startUtc).TotalHours <= HourJudgeMaxHours) return byTime;
            return Math.Min(byTime, Math.Max(ClampRatio(sourceRatio), ClampRatio(lowest)));
        }

        // The shares of a search's hours weighed by time, and the lowest of them.
        static double ShareByTime(DateTime startUtc, DateTime endUtc, double sourceRatio, long[] priorReported, long[] priorRows, double[] seenReported, double[] seenRows, out double lowest)
        {
            double source = ClampRatio(sourceRatio);
            var hours = HourShares(startUtc, endUtc);
            double share = 0, weight = 0;
            lowest = 1;
            for (int h = 0; h < 24; h++)
            {
                if (hours[h] <= 0) continue;
                double reported = 0, rows = 0;
                if (priorReported != null && priorRows != null && priorReported.Length == 24 && priorRows.Length == 24 && priorReported[h] > 0)
                {
                    reported += priorReported[h];
                    rows += Math.Max(0, Math.Min(priorRows[h], priorReported[h]));
                }
                if (seenReported != null && seenRows != null) { reported += seenReported[h]; rows += seenRows[h]; }
                double ofHour = (rows + HourPriorCount * source) / (reported + HourPriorCount);
                lowest = Math.Min(lowest, ofHour);
                share += hours[h] * ofHour;
                weight += hours[h];
            }
            if (weight <= 0) lowest = source;
            return weight <= 0 ? source : ClampRatio(share / weight);
        }

        // What a search's download is held against: the usual share of the hours of the day it covers, in its lane.
        double UsualShare(AuditWindow w)
        {
            var lane = LaneOf(w);
            double source = Volatile.Read(ref lane.CountRatio);
            lock (lane) return UsualShareOf(w.StartUtc, w.EndUtc, source, _o.HourCountReported, _o.HourCountRows, lane.HourReported, lane.HourRows);
        }

        // The two other shares a search could be held to: the source's own, and its hours' weighed by time only. A
        // download kept although it is short by one of them is said in the log, with both numbers.
        (double Source, double ByTime) OtherShares(AuditWindow w)
        {
            var lane = LaneOf(w);
            double source = ClampRatio(Volatile.Read(ref lane.CountRatio));
            lock (lane) return (source, ShareByTime(w.StartUtc, w.EndUtc, source, _o.HourCountReported, _o.HourCountRows, lane.HourReported, lane.HourRows, out _));
        }

        // A loaded search teaches the lane what share of a count its downloads come to. Only searches that were kept
        // count: one whose download was short was searched again as two halves, and it is the halves, which bring the
        // same hours back, that say whether records were missing (their share is near 1) or the count ran high (it is
        // the same as the parent's).
        void ObserveCount(LaneState lane, AuditWindow w, long rows)
        {
            if (w.FromFailedSearch || !w.ApproxRecords.HasValue || w.ApproxRecords.Value < MinCountToLearn) return;
            long reported = Interlocked.Add(ref lane.CountedReported, w.ApproxRecords.Value);
            long got = Interlocked.Add(ref lane.CountedRows, Math.Min(rows, w.ApproxRecords.Value));
            Volatile.Write(ref lane.CountRatio, ClampRatio((double)got / reported));
            if (w.Hours > HourTeachMaxHours) return;
            var hours = HourShares(w.StartUtc, w.EndUtc);
            lock (lane)
                for (int h = 0; h < 24; h++)
                {
                    lane.HourReported[h] += hours[h] * w.ApproxRecords.Value;
                    lane.HourRows[h] += hours[h] * Math.Min(rows, w.ApproxRecords.Value);
                }
        }

        static RowBatch NewBatch(AttemptState st) => new RowBatch { State = st, Rows = new List<object[]>() };

        async Task EnqueueAsync(RowBatch batch, CancellationToken ct)
        {
            Interlocked.Increment(ref batch.State.Outstanding);
            try
            {
                await _batches.Writer.WriteAsync(batch, ct).ConfigureAwait(false);   // back-pressure when SQL lags
            }
            catch
            {
                Interlocked.Decrement(ref batch.State.Outstanding);
                throw;
            }
        }

        async Task<JsonDocument> GetPageAsync(string url, CancellationToken ct, AttemptState st)
        {
            int transient = 0;
            Func<bool> mustYield = () => MustYield(st);
            while (true)
            {
                await _limiter.WaitAsync(ct, mustYield).ConfigureAwait(false);
                long tv = Interlocked.Read(ref _tokenVersion);
                HttpResponseMessage resp = null;
                // Each page has a time limit of its own, body included. HttpClient's timeout ends once the
                // headers arrive (ResponseHeadersRead), so a connection that went silent mid-body - a proxy or firewall
                // dropping it without a reset - was awaited forever, and the whole run with it, until Task Scheduler
                // killed it 20 hours later.
                var page = CancellationTokenSource.CreateLinkedTokenSource(ct);
                page.CancelAfter(TimeSpan.FromMinutes(_o.PageTimeoutMinutes));
                try
                {
                    using (var req = new HttpRequestMessage(HttpMethod.Get, url))
                    {
                        req.Headers.Authorization = new AuthenticationHeaderValue("Bearer", _token);
                        req.Headers.Accept.Add(new MediaTypeWithQualityHeaderValue("application/json"));
                        req.Headers.Add("client-request-id", Guid.NewGuid().ToString());
                        resp = await _http.SendAsync(req, HttpCompletionOption.ResponseHeadersRead, page.Token).ConfigureAwait(false);
                    }

                    int code = (int)resp.StatusCode;
                    if (code != 401) Interlocked.Exchange(ref _rejectedSinceTicks, 0);
                    if (resp.IsSuccessStatusCode)
                    {
                        using (var stream = await resp.Content.ReadAsStreamAsync(page.Token).ConfigureAwait(false))
                        {
                            var doc = await JsonDocument.ParseAsync(stream, default, page.Token).ConfigureAwait(false);
                            _limiter.OnSuccess(_o.IncreaseAfterCleanPages);
                            return doc;
                        }
                    }
                    if (code == 429)
                    {
                        Interlocked.Increment(ref _pageThrottles);
                        var pause = _limiter.OnThrottled(RetryAfterOf(resp));
                        Log("WARN", string.Format(CultureInfo.InvariantCulture,
                            "Page request throttled (429). All streams paused {0:N0}s; concurrency cut to {1}.",
                            pause.TotalSeconds, _limiter.Limit));
                        continue;
                    }
                    if (code == 401)
                    {
                        await WaitForFreshTokenAsync(tv, ct).ConfigureAwait(false);
                        continue;
                    }
                    if ((code >= 500 || code == 408) && ++transient <= 8)
                    {
                        await Task.Delay(Backoff(transient), ct).ConfigureAwait(false);
                        continue;
                    }
                    var body = await resp.Content.ReadAsStringAsync(page.Token).ConfigureAwait(false);
                    throw new GraphRequestException(code, body, url);
                }
                catch (HttpRequestException ex) when (++transient <= 8)
                {
                    Log("WARN", "Network error paging records (" + ex.Message + ") - retrying.");
                    await Task.Delay(Backoff(transient), ct).ConfigureAwait(false);
                }
                catch (OperationCanceledException) when (!ct.IsCancellationRequested && ++transient <= 8)
                {
                    // The page's own limit, or HttpClient's: not a stop.
                    Log("WARN", "Page request timed out - retrying.");
                    await Task.Delay(Backoff(transient), ct).ConfigureAwait(false);
                }
                catch (JsonException) when (++transient <= 8)
                {
                    Log("WARN", "Truncated/invalid JSON page - retrying.");
                    await Task.Delay(Backoff(transient), ct).ConfigureAwait(false);
                }
                catch (System.IO.IOException ex) when (++transient <= 8)
                {
                    // .NET 8 surfaces a connection dropped mid-body as HttpIOException (an IOException).
                    Log("WARN", "Connection dropped while reading a page (" + ex.Message + ") - retrying.");
                    await Task.Delay(Backoff(transient), ct).ConfigureAwait(false);
                }
                finally
                {
                    resp?.Dispose();
                    page.Dispose();
                    _limiter.Release();
                }
            }
        }

        object[] MapRow(JsonElement rec, AttemptState st)
        {
            var row = new object[RowSchema.Columns.Length];
            row[0] = st.Window.WindowId;
            row[1] = st.Attempt;

            string id = Str(rec, "id");
            JsonElement ad = default;
            bool hasAudit = rec.TryGetProperty("auditData", out ad) &&
                            ad.ValueKind != JsonValueKind.Null && ad.ValueKind != JsonValueKind.Undefined;
            if (string.IsNullOrEmpty(id) && hasAudit && ad.ValueKind == JsonValueKind.Object) id = Str(ad, "Id");
            if (string.IsNullOrEmpty(id)) { Interlocked.Increment(ref _skipped); return null; }
            row[2] = Fit(id, 2);

            string created = Str(rec, "createdDateTime");
            if (string.IsNullOrEmpty(created) && hasAudit && ad.ValueKind == JsonValueKind.Object) created = Str(ad, "CreationTime");
            if (string.IsNullOrEmpty(created) ||
                !DateTime.TryParse(created, CultureInfo.InvariantCulture,
                                   DateTimeStyles.AdjustToUniversal | DateTimeStyles.AssumeUniversal, out var createdUtc))
            {
                Interlocked.Increment(ref _skipped);
                return null;
            }
            row[3] = createdUtc;
            TrackRange(createdUtc.Ticks);

            foreach (var (col, prop) in RowSchema.Scalars) row[col] = Fit(Str(rec, prop), col);

            if (rec.TryGetProperty("administrativeUnits", out var au) && au.ValueKind == JsonValueKind.Array)
            {
                var sb = new StringBuilder();
                foreach (var a in au.EnumerateArray())
                {
                    if (sb.Length > 0) sb.Append(';');
                    sb.Append(a.ValueKind == JsonValueKind.String ? a.GetString() : a.GetRawText());
                }
                row[13] = sb.Length > 0 ? Fit(sb.ToString(), 13) : null;
            }

            row[14] = hasAudit ? Gzip(ad.GetRawText()) : null;
            if (hasAudit)
            {
                st.Walk.Add(ad);
                var f = FieldExtractor.Extract(ad);
                if (f != null)
                {
                    row[15] = f.Service; row[16] = f.UserId; row[17] = f.ClientIp; row[18] = f.ObjectId;
                    row[19] = f.ItemName; row[20] = f.Location; row[21] = f.ResultStatus; row[22] = true;
                }
            }
            return row;
        }

        /// <summary>
        /// gzip of the UTF-16LE JSON - exactly what SQL Server's COMPRESS() produces
        /// for NVARCHAR, so CAST(DECOMPRESS(AuditDataGz) AS NVARCHAR(MAX)) reads it
        /// back. Measured on Microsoft's documented CopilotInteraction samples:
        /// 2.4x for a record with one accessed file, 7.2x with eight - both land
        /// around 1.1-1.3 KB per record, versus 2.5-9 KB uncompressed.
        /// </summary>
        byte[] Gzip(string json)
        {
            var raw = Encoding.Unicode.GetBytes(json);
            using (var ms = new MemoryStream(raw.Length / 4 + 64))
            {
                using (var gz = new GZipStream(ms, CompressionLevel.Fastest, leaveOpen: true))
                    gz.Write(raw, 0, raw.Length);
                var packed = ms.ToArray();
                Interlocked.Add(ref _auditBytesRaw, raw.Length);
                Interlocked.Add(ref _auditBytesPacked, packed.Length);
                return packed;
            }
        }

        static string Str(JsonElement e, string prop)
        {
            if (e.ValueKind != JsonValueKind.Object || !e.TryGetProperty(prop, out var v)) return null;
            switch (v.ValueKind)
            {
                case JsonValueKind.String: return v.GetString();
                case JsonValueKind.Null:
                case JsonValueKind.Undefined: return null;
                default: return v.GetRawText();
            }
        }

        string Fit(string value, int col)
        {
            int max = RowSchema.MaxLength[col];
            if (value == null || max <= 0 || value.Length <= max) return value;
            Interlocked.Increment(ref _truncated);
            return value.Substring(0, max);
        }

        void TrackRange(long ticks)
        {
            long cur;
            while (ticks < (cur = Interlocked.Read(ref _oldestTicks)) &&
                   Interlocked.CompareExchange(ref _oldestTicks, ticks, cur) != cur) { }
            while (ticks > (cur = Interlocked.Read(ref _newestTicks)) &&
                   Interlocked.CompareExchange(ref _newestTicks, ticks, cur) != cur) { }
        }

        // ---------------- SQL writers -----------------------------------------

        async Task WriterLoopAsync(CancellationToken ct)
        {
            await foreach (var batch in _batches.Reader.ReadAllAsync(ct).ConfigureAwait(false))
            {
                for (int attempt = 1; ; attempt++)
                {
                    try
                    {
                        await _sink.WriteAsync(batch, ct).ConfigureAwait(false);
                        break;
                    }
                    catch (TransientException tx) when (attempt < 6 && !ct.IsCancellationRequested)
                    {
                        Log("WARN", "SQL write failed transiently (" + tx.Message + ") - retry " + attempt + ".");
                        await Task.Delay(Backoff(attempt), ct).ConfigureAwait(false);
                    }
                }

                Interlocked.Add(ref _rowsWritten, batch.Rows.Count);
                var st = batch.State;
                if (Interlocked.Decrement(ref st.Outstanding) == 0 &&
                    Interlocked.CompareExchange(ref st.DownloadDone, 0, 0) == 1)
                {
                    await TryFinishAsync(st, ct).ConfigureAwait(false);
                }
            }
        }

        async Task TryFinishAsync(AttemptState st, CancellationToken ct)
        {
            if (Interlocked.Exchange(ref st.Finished, 1) != 0) return;
            var w = st.Window;
            w.Status = WindowStatus.Loaded;
            w.RowsLoaded = st.Rows;
            w.CompletedUtc = DateTime.UtcNow;
            w.LastError = null;
            // A window loaded from a search Microsoft marked failed keeps a note in its state row, so a gap it may
            // leave can be found later; fewer rows than the search reported is said in the log as well.
            if (w.FromFailedSearch)
            {
                w.LastError = string.Format(CultureInfo.InvariantCulture,
                    FailedSearchNote + ": ~{0:N0} records reported, {1:N0} loaded", w.ApproxRecords ?? 0, st.Rows);
                if (w.ApproxRecords.HasValue && st.Rows < w.ApproxRecords.Value * 0.9)
                    Log("WARN", w + ": " + w.LastError + ". Fewer than reported: those hours may be incomplete. The next -Incremental run searches them again if they are inside its -LookbackHours (RUNBOOK section 8).");
            }
            // The rows actually loaded are the only density signal when the status
            // call reports no approximate count - which a live tenant did for every
            // search, Copilot and Entra alike. Without this, a fresh run plans every
            // window at InitialWindowHours and only a restart (which reads the last
            // loaded window) lets them grow.
            double usual = UsualShare(w);
            var other = OtherShares(w);   // both before this download is counted in them
            ObserveCount(LaneOf(w), w, st.Rows);
            LaneOf(w).LoadedAny = true;
            if (!w.ApproxRecords.HasValue) ObserveDensity(w, st.Rows);
            // Far fewer rows than the search reported: Microsoft's count is approximate, but a download that stopped
            // early looks the same. Said in the log and kept in the window's row, with both numbers, to be checked.
            // Short even at the smallest window, or again after one search in halves: loaded, with both numbers kept in the window's row and said in the log.
            else if (IsShortDownload(w, st.Rows, usual))
            {
                w.LastError = string.Format(CultureInfo.InvariantCulture, "~{0:N0} records reported, {1:N0} downloaded", w.ApproxRecords.Value, st.Rows);
                Log("WARN", w + ": " + w.LastError + " (" + (100.0 * st.Rows / w.ApproxRecords.Value).ToString("N0", CultureInfo.InvariantCulture) +
                    "%)" + (HalfOfShortSplit(w) ? ", after searching again in halves" : ", at the smallest window") + ". Microsoft's count is approximate and can run high; check these hours if the gap matters.");
            }
            // Whole by the bar of its own hours, but not by the source's. Those hours may simply come to less of their
            // count; or downloads cut short have taught them so, one after another, and each made room for the next.
            // Nothing else would say so: the bar only moves.
            else if (IsShortDownload(w, st.Rows, Math.Max(other.Source, other.ByTime)))
            {
                w.LastError = string.Format(CultureInfo.InvariantCulture, "~{0:N0} records reported, {1:N0} downloaded", w.ApproxRecords.Value, st.Rows);
                bool bySource = IsShortDownload(w, st.Rows, other.Source);
                Log(bySource ? "WARN" : "INFO", string.Format(CultureInfo.InvariantCulture,
                    bySource ? "{0}: {1} ({2:N0}%). Kept, as searches of these hours usually come to {3:N0}% of their count; the source as a whole comes to {4:N0}%, and by that this one is short. If the same hours show this at every load, compare one of them with Purview's own export."
                             : "{0}: {1} ({2:N0}%). Kept: it crosses quiet and busy hours, whose shares differ, and is held to {3:N0}%. Weighed by time alone they come to {4:N0}%, and by that it is short.",
                    w, w.LastError, 100.0 * st.Rows / w.ApproxRecords.Value, 100 * usual, 100 * (bySource ? other.Source : other.ByTime)));
            }
            var paths = st.Walk.Paths();
            if (paths != null && _store is IFieldPathStore fp) await fp.FinishAsync(w, st.Attempt, paths, ct).ConfigureAwait(false);
            else await _store.UpdateAsync(w, ct).ConfigureAwait(false);
            Log("INFO", string.Format(CultureInfo.InvariantCulture, "{0}: loaded {1:N0} rows.", w, st.Rows));
        }

        // ---------------- helpers ---------------------------------------------

        async Task WaitForFreshTokenAsync(long seenVersion, CancellationToken ct)
        {
            if (Interlocked.Exchange(ref _tokenRefreshRequested, 1) == 0)
                Log("WARN", "Graph returned 401 - waiting for a fresh access token.");
            // Counted from the first 401 with nothing let through since, not from this one: a token handed back
            // that Graph rejects again (revoked, or for another tenant) restarted the wait every time, and the run
            // retried forever holding its lock.
            Interlocked.CompareExchange(ref _rejectedSinceTicks, DateTime.UtcNow.Ticks, 0);
            var deadline = new DateTime(Interlocked.Read(ref _rejectedSinceTicks), DateTimeKind.Utc).AddMinutes(_o.TokenWaitMinutes);
            while (true)
            {
                bool fresh = Interlocked.Read(ref _tokenVersion) != seenVersion;
                if (DateTime.UtcNow > deadline)
                {
                    // Nobody completed the sign-in. Stop the whole pipeline rather than
                    // burning window retries; everything done so far is saved.
                    throw new FatalGraphException(new InvalidOperationException(string.Format(CultureInfo.InvariantCulture,
                        "Graph rejected the access token and no new sign-in completed within {0:N0} minutes. " +
                        "Progress is saved - run the same command again to resume.", _o.TokenWaitMinutes)));
                }
                if (fresh) return;
                await Task.Delay(250, ct).ConfigureAwait(false);
            }
        }

        internal static bool SameAuthority(string url, string expected) =>
            Uri.TryCreate(url, UriKind.Absolute, out var a) && Uri.TryCreate(expected, UriKind.Absolute, out var b)
            && string.Equals(a.Scheme, b.Scheme, StringComparison.OrdinalIgnoreCase)
            && string.Equals(a.Authority, b.Authority, StringComparison.OrdinalIgnoreCase);

        static TimeSpan Backoff(int attempt) =>
            TimeSpan.FromSeconds(Math.Min(120, Math.Pow(2, attempt)) + Random.Shared.NextDouble() * 2);

        static TimeSpan? RetryAfterOf(HttpResponseMessage resp)
        {
            var ra = resp.Headers.RetryAfter;
            if (ra == null) return null;
            if (ra.Delta.HasValue) return ra.Delta.Value;
            if (ra.Date.HasValue)
            {
                var d = ra.Date.Value - DateTimeOffset.UtcNow;
                return d > TimeSpan.Zero ? d : TimeSpan.FromSeconds(1);
            }
            return null;
        }

        static DateTime? JwtExpiry(string jwt)
        {
            try
            {
                var parts = jwt.Split('.');
                if (parts.Length < 2) return null;
                var p = parts[1].Replace('-', '+').Replace('_', '/');
                switch (p.Length % 4) { case 2: p += "=="; break; case 3: p += "="; break; }
                using (var doc = JsonDocument.Parse(Convert.FromBase64String(p)))
                {
                    if (doc.RootElement.TryGetProperty("exp", out var e) && e.ValueKind == JsonValueKind.Number)
                        return DateTimeOffset.FromUnixTimeSeconds(e.GetInt64()).UtcDateTime;
                }
            }
            catch { }
            return null;
        }
    }
}
