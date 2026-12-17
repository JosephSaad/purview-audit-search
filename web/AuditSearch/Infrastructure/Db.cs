using Dapper;
using Microsoft.Data.SqlClient;
using Microsoft.Extensions.Options;

namespace AuditSearch.Infrastructure;

/// <summary>A thin wrapper over Dapper: one connection per call, values always bound as parameters. Virtual so the preview host can serve sample data.</summary>
public class Db(IOptions<AppOptions> options)
{
    string Cs => options.Value.ConnectionString;

    public SqlConnection Connection() => new(Cs);

    public virtual async Task<List<T>> QueryAsync<T>(string sql, object? args = null, int timeout = 60)
    {
        await using var c = new SqlConnection(Cs);
        return (await c.QueryAsync<T>(new CommandDefinition(sql, args, commandTimeout: timeout))).AsList();
    }

    public virtual async Task<T?> ScalarAsync<T>(string sql, object? args = null, int timeout = 60)
    {
        await using var c = new SqlConnection(Cs);
        return await c.ExecuteScalarAsync<T>(new CommandDefinition(sql, args, commandTimeout: timeout));
    }

    public virtual async Task<int> ExecuteAsync(string sql, object? args = null, int timeout = 60)
    {
        await using var c = new SqlConnection(Cs);
        return await c.ExecuteAsync(new CommandDefinition(sql, args, commandTimeout: timeout));
    }
}
