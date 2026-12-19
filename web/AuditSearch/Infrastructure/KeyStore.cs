using System.Xml.Linq;
using Microsoft.AspNetCore.DataProtection.Repositories;
using Microsoft.Data.SqlClient;

namespace AuditSearch.Infrastructure;

/// <summary>
/// The keys that sign the site's forms (anti-forgery tokens), kept in app.DataProtectionKey. Kept in memory only, as
/// an IIS app pool without a loaded profile does, they were lost at every recycle, so a page opened before it failed
/// when its form was sent; and two web servers could not read each other's. In the database, every server and
/// every restart uses the same ones. ASP.NET Core adds a new key every 90 days and keeps the old ones to read.
/// </summary>
public sealed class SqlKeyStore(Db db) : IXmlRepository
{
    public IReadOnlyCollection<XElement> GetAllElements()
    {
        var list = new List<XElement>();
        using var conn = db.Connection();
        conn.Open();
        using var cmd = new SqlCommand("SELECT Xml FROM app.DataProtectionKey ORDER BY KeyId", conn);
        using var r = cmd.ExecuteReader();
        while (r.Read()) list.Add(XElement.Parse(r.GetString(0)));
        return list;
    }

    public void StoreElement(XElement element, string friendlyName)
    {
        using var conn = db.Connection();
        conn.Open();
        using var cmd = new SqlCommand("INSERT INTO app.DataProtectionKey (FriendlyName, Xml) VALUES (@n, @x)", conn);
        cmd.Parameters.AddWithValue("@n", (object?)friendlyName ?? DBNull.Value);
        cmd.Parameters.AddWithValue("@x", element.ToString(SaveOptions.DisableFormatting));
        cmd.ExecuteNonQuery();
    }
}
