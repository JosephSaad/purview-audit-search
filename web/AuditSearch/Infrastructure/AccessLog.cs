namespace AuditSearch.Infrastructure;

/// <summary>The access log could not be written, so the request is not served.</summary>
public sealed class AccessLogUnavailableException(Exception inner) : Exception("The access log could not be written.", inner)
{
    public const string Message503 =
        "This page was not shown because the access log could not be written, and nothing is shown that is not logged.\n" +
        "Likely causes: the database is unreachable, or the site's account has lost INSERT on app.AccessLog (run Install-AuditSearch.ps1 again).\n" +
        "Try again in a minute; if it persists, tell the administrator.";
}

/// <summary>
/// One row for every search, record opened, export, refusal and admin change: who, what, with which filters, from
/// where, when. What is not logged is not served: a failed write is tried once more, then the request stops (503).
/// </summary>
public sealed class AccessLog(Db db, IHttpContextAccessor http)
{
    public const string Search = "Search", View = "View", Export = "Export", Denied = "Denied", Admin = "Admin";

    public async Task WriteAsync(Viewer viewer, string action, string path, string? detail, int? records = null)
    {
        var args = new
        {
            sid = Cut(viewer.Sid, 184), name = Cut(viewer.Name, 256), action = Cut(action, 16), path = Cut(path, 400),
            detail = Cut(detail, 4000), records, ip = Cut(http.HttpContext?.Connection.RemoteIpAddress?.ToString(), 64),
        };
        const string sql = "INSERT INTO app.AccessLog (UserSid, UserName, Action, Path, Detail, Records, ClientIp) VALUES (@sid, @name, @action, @path, @detail, @records, @ip)";
        try { await db.ExecuteAsync(sql, args, timeout: 15); }
        catch (Exception first) when (first is Microsoft.Data.SqlClient.SqlException or InvalidOperationException or TimeoutException)
        {
            try { await db.ExecuteAsync(sql, args, timeout: 15); }
            catch (Exception second) when (second is Microsoft.Data.SqlClient.SqlException or InvalidOperationException or TimeoutException)
            {
                throw new AccessLogUnavailableException(second);
            }
        }
    }

    /// <summary>Cut to the column's width, so a long value never loses the row.</summary>
    internal static string? Cut(string? value, int width) => value is null || value.Length <= width ? value : value[..width];
}
