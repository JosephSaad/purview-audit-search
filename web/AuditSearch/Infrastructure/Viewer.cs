using System.Security.Claims;
using Microsoft.Extensions.Options;

namespace AuditSearch.Infrastructure;

public static class Roles
{
    /// <summary>Searches, opens a record and exports.</summary>
    public const string Searcher = "Searcher";
    /// <summary>Everything a Searcher does, and the Admin pages: health, sources, access, the access log.</summary>
    public const string Admin = "Admin";

    /// <summary>What a Searcher does, held by a person and everyone who reports to them. Given only by a grant to all users under someone.</summary>
    public const string Researcher = "Researcher";

    public static readonly string[] All = [Searcher, Admin, Researcher];
    /// <summary>The roles a grant to one person or a group can give.</summary>
    public static readonly string[] Direct = [Searcher, Admin];

    public static readonly Dictionary<string, string> Describe = new()
    {
        [Searcher] = "Searches the audit records, opens a record with its raw JSON, and exports results to CSV. Every search, record opened and export is written to the access log.",
        [Admin] = "Everything a Searcher does, and the Admin pages: health, sources and exclusion rules, retention, access, and the access log.",
        [Researcher] = "The same as a Searcher, for a person and everyone who reports to them, directly or through others. An Admin or a Searcher can be a Researcher too.",
    };
}

/// <summary>What a grant is to, as app.RoleGrant keeps it.</summary>
public static class GrantTypes
{
    public const string User = "User", Group = "Group";
    /// <summary>A person, and everyone who reports to them, directly or through others. The pages call this kind "All users under".</summary>
    public const string Org = "Org";

    public static string Describe(string type) => type switch { Group => "Group", Org => "All users under", _ => "Person" };
}

/// <summary>Who is looking, and what they may do.</summary>
public sealed class Viewer
{
    /// <summary>The account's SID: what grants are matched on, and what the access log keeps.</summary>
    public required string Sid { get; init; }
    /// <summary>DOMAIN\name as the sign-in gave it: a label.</summary>
    public required string Name { get; init; }
    public required IReadOnlySet<string> Roles { get; init; }
    /// <summary>The managers above this person could not all be read, so a grant to an organization may be missing from Roles.</summary>
    public bool LineIncomplete { get; init; }

    public bool IsAdmin => Roles.Contains(Infrastructure.Roles.Admin);
    public bool CanSearch => AccessRules.MaySearch(Roles);
}

/// <summary>The decisions, as pure functions: the pages, the export and the tests all call these.</summary>
public static class AccessRules
{
    public static bool MaySearch(IReadOnlySet<string> roles) => roles.Contains(Roles.Searcher) || roles.Contains(Roles.Researcher) || roles.Contains(Roles.Admin);
    public static bool MayAdminister(IReadOnlySet<string> roles) => roles.Contains(Roles.Admin);

    /// <summary>
    /// The roles an account holds: every grant to its own SID or to the SID of a group it is in, and Admin when the
    /// configuration file names it. A grant is matched on the SID only: its stored name is a label.
    /// </summary>
    public static HashSet<string> RolesFor(string sid, IEnumerable<string> groupSids, string name,
                                           IEnumerable<(string PrincipalSid, string Role)> grants, IEnumerable<string> bootstrapAdmins)
    {
        var mine = new HashSet<string>(groupSids, StringComparer.OrdinalIgnoreCase) { sid };
        var roles = new HashSet<string>(StringComparer.Ordinal);
        foreach (var (principal, role) in grants)
            if (mine.Contains(principal) && Roles.Direct.Contains(role)) roles.Add(role);
        if (bootstrapAdmins.Any(a => !string.IsNullOrWhiteSpace(a) && string.Equals(a.Trim(), name, StringComparison.OrdinalIgnoreCase)))
            roles.Add(Roles.Admin);
        return roles;
    }

    /// <summary>
    /// Whether a grant to an organization reaches a person: its leader is the person, or someone above them. Such a
    /// grant gives Researcher and nothing else.
    /// </summary>
    public static bool InGrantedOrganization(IReadOnlySet<string> line, IEnumerable<(string LeaderSid, string Role)> organizations) =>
        organizations.Any(o => o.Role == Roles.Researcher && line.Contains(o.LeaderSid));
}

/// <summary>
/// Resolves the viewer from the authenticated account, once a request. Grants are read from the database on every
/// request and never cached: a grant removed stops working at the next click. When the grants cannot be read, the
/// viewer holds nothing but what the configuration file gives (fail closed). The directory is asked who a person
/// reports to only when an organization has been granted and nothing else lets the person in; that answer is
/// remembered for some minutes (OrgDirectory.Remember).
/// </summary>
public sealed class ViewerService(IHttpContextAccessor http, Db db, OrgDirectory organization, IOptions<AppOptions> options, ILogger<ViewerService> log)
{
    Viewer? _viewer;

    public async Task<Viewer> GetAsync()
    {
        if (_viewer is not null) return _viewer;
        var user = http.HttpContext?.User ?? throw new InvalidOperationException("No request.");
        var name = user.Identity?.Name ?? "";
        var sid = user.FindFirst(ClaimTypes.PrimarySid)?.Value ?? "";
        var groups = user.FindAll(ClaimTypes.GroupSid).Select(c => c.Value).ToList();

        List<(string Sid, string Role, string Type)> grants = [];
        if (sid.Length > 0)
        {
            try { grants = (await db.QueryAsync<(string, string, string)>("SELECT PrincipalSid, Role, PrincipalType FROM app.RoleGrant")).ToList(); }
            catch (Exception ex) when (ex is Microsoft.Data.SqlClient.SqlException or InvalidOperationException)
            {
                log.LogError(ex, "The grants could not be read: {Name} holds only what the configuration file gives.", name);
            }
        }
        /* An account with no SID (not a Windows sign-in) holds nothing from the database: there is nothing to match a grant on. */
        var roles = AccessRules.RolesFor(sid, groups, name, grants.Where(g => g.Type != GrantTypes.Org).Select(g => (g.Sid, g.Role)), options.Value.BootstrapAdmins);
        var organizations = grants.Where(g => g.Type == GrantTypes.Org).Select(g => (g.Sid, g.Role)).ToList();
        var incomplete = false;
        if (organizations.Count > 0 && !AccessRules.MaySearch(roles))
        {
            var line = await organization.LineAsync(sid, name);
            if (AccessRules.InGrantedOrganization(line.Sids, organizations)) roles.Add(Roles.Researcher);
            else incomplete = !line.Complete;
        }
        return _viewer = new Viewer { Sid = sid.Length > 0 ? sid : "(none)", Name = name.Length > 0 ? name : "(unknown)", Roles = roles, LineIncomplete = incomplete };
    }
}
