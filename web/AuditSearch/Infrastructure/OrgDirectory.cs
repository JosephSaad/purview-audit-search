using System.ComponentModel;
using System.Diagnostics;
using System.DirectoryServices.Protocols;
using System.Runtime.InteropServices;
using System.Security.Principal;
using System.Text;
using System.Text.RegularExpressions;
using Microsoft.Extensions.Caching.Memory;

namespace AuditSearch.Infrastructure;

/// <summary>A person as Active Directory holds them. Sid is empty for an entry that cannot sign in, such as a contact.</summary>
public sealed record DirectoryPerson(string Sid, string Dn, string? ManagerDn, string Name, string? Account, string? Title, string? Department, bool Enabled);

/// <summary>The directory could not be asked. The message says why, in words an administrator can act on.</summary>
public sealed class DirectoryUnavailableException(string message, Exception? inner = null) : Exception(message, inner);

/// <summary>Where people and their managers are read. One implementation reads Active Directory; the preview and the tests have their own.</summary>
public interface IDirectorySource
{
    IDirectorySession Open();
}

/// <summary>One piece of work against the directory: its connections are kept until it is disposed. Every call may throw DirectoryUnavailableException.</summary>
public interface IDirectorySession : IDisposable
{
    DirectoryPerson? BySid(string domain, string sid);
    /// <summary>The entry, in whichever domain its distinguished name says. Null when it is not there.</summary>
    DirectoryPerson? ByDn(string dn);
    List<DirectoryPerson> Search(string domain, string text, int most);
    /// <summary>Everyone in the domain whose manager is one of these.</summary>
    List<DirectoryPerson> ReportsOf(string domain, IReadOnlyCollection<string> managerDns);
}

/// <summary>An account's own SID and those of everyone above it. Complete is false when the directory could not be read to the top.</summary>
public sealed record ReportingLine(IReadOnlySet<string> Sids, bool Complete);

/// <summary>How many people an organization holds, by the domain its leader is in. Complete is false when counting stopped early.</summary>
public sealed record OrganizationSize(int Direct, int Total, bool Complete);

/// <summary>
/// Who reports to whom, from each account's manager in the directory. A person's line is walked upwards, from them to
/// the top: a handful of reads whatever the organization's size, and no list of its people to keep up to date.
/// </summary>
public sealed class OrgDirectory(IDirectorySource source, ILogger<OrgDirectory> log)
{
    public const int MaxLevels = 50, MaxPeople = 50_000, MaxMatches = 25;
    /// <summary>How long a line is remembered: someone who moves to another manager is seen to have moved after this.</summary>
    public static readonly TimeSpan Remember = TimeSpan.FromMinutes(10);
    /// <summary>A line the directory could not give whole is asked for again sooner.</summary>
    public static readonly TimeSpan RememberIncomplete = TimeSpan.FromMinutes(1);
    static readonly TimeSpan WalkLimit = TimeSpan.FromSeconds(10), CountLimit = TimeSpan.FromSeconds(30);

    readonly MemoryCache _lines = new(new MemoryCacheOptions { SizeLimit = 20_000 });

    /// <summary>DOMAIN of DOMAIN\name; empty when there is none.</summary>
    public static string DomainOf(string account) => account.IndexOf('\\') is var i and > 0 ? account[..i].Trim() : "";

    public async Task<ReportingLine> LineAsync(string sid, string account)
    {
        if (_lines.TryGetValue(sid, out ReportingLine? known) && known is not null) return known;
        var line = await Task.Run(() => Walk(sid, DomainOf(account)));
        _lines.Set(sid, line, new MemoryCacheEntryOptions { Size = 1, AbsoluteExpirationRelativeToNow = line.Complete ? Remember : RememberIncomplete });
        return line;
    }

    /// <summary>Never throws: what was read before the directory stopped answering is true, and what was not read gives nothing.</summary>
    ReportingLine Walk(string sid, string domain)
    {
        var sids = new HashSet<string>(StringComparer.OrdinalIgnoreCase) { sid };
        var seen = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        var clock = Stopwatch.StartNew();
        try
        {
            using var directory = source.Open();
            var person = directory.BySid(domain, sid);
            for (var level = 0; person?.ManagerDn is { Length: > 0 } above && seen.Add(person.Dn) && level < MaxLevels; level++)
            {
                if (clock.Elapsed > WalkLimit) throw new DirectoryUnavailableException($"Active Directory took longer than {WalkLimit.TotalSeconds:0} seconds.");
                person = directory.ByDn(above);
                if (person is { Sid.Length: > 0 }) sids.Add(person.Sid);
            }
            return new ReportingLine(sids, true);
        }
        catch (DirectoryUnavailableException ex)
        {
            log.LogError(ex, "The managers above {Sid} could not all be read: a grant to an organization may not reach this person until they can.", sid);
            return new ReportingLine(sids, false);
        }
    }

    /// <summary>People whose name, or account, starts with the words typed. DOMAIN\ in front says which domain; otherwise the asker's own.</summary>
    public Task<(string Domain, List<DirectoryPerson> People)> FindAsync(string typed, string askerAccount) => Task.Run(() =>
    {
        typed = typed.Trim();
        var domain = DomainOf(typed);
        var text = domain.Length > 0 ? typed[(typed.IndexOf('\\') + 1)..].Trim() : typed;
        if (domain.Length == 0) domain = DomainOf(askerAccount);
        using var directory = source.Open();
        return (domain, directory.Search(domain, text, MaxMatches));
    });

    public Task<DirectoryPerson?> PersonAsync(string domain, string sid) => Task.Run(() =>
    {
        using var directory = source.Open();
        return directory.BySid(domain, sid);
    });

    /// <summary>Counts the enabled accounts under a leader, level by level. Only a figure to check before granting: access itself is decided by LineAsync.</summary>
    public Task<OrganizationSize> SizeAsync(string domain, DirectoryPerson leader) => Task.Run(() =>
    {
        var clock = Stopwatch.StartNew();
        var seen = new HashSet<string>(StringComparer.OrdinalIgnoreCase) { leader.Dn };
        List<string> level = [leader.Dn];
        int direct = 0, total = 0;
        using var directory = source.Open();
        for (var depth = 0; level.Count > 0; depth++)
        {
            var next = new List<string>();
            foreach (var some in level.Chunk(100))
            {
                if (depth >= MaxLevels || seen.Count > MaxPeople || clock.Elapsed > CountLimit) return new OrganizationSize(direct, total, false);
                foreach (var p in directory.ReportsOf(domain, some))
                {
                    if (!seen.Add(p.Dn)) continue;
                    next.Add(p.Dn);      // a disabled manager's people are still in the line
                    if (!p.Enabled) continue;
                    total++;
                    if (depth == 0) direct++;
                }
            }
            level = next;
        }
        return new OrganizationSize(direct, total, true);
    });
}

/// <summary>
/// Active Directory over LDAP, signed and encrypted, as the site's own account. Any domain account may read people and
/// their managers, so the account needs nothing granted. A domain in another forest needs a trust that lets it in.
/// </summary>
public sealed partial class ActiveDirectorySource : IDirectorySource
{
    public IDirectorySession Open() => new Session();

    /// <summary>A value inside an LDAP filter, with the characters the filter would read as its own escaped (RFC 4515).</summary>
    public static string Escape(string value)
    {
        var s = new StringBuilder(value.Length + 8);
        foreach (var c in value)
            if (c is '\\' or '*' or '(' or ')' or '\0') s.Append('\\').Append(((int)c).ToString("x2"));
            else s.Append(c);
        return s.ToString();
    }

    /// <summary>corp.contoso.com for CN=Ann,OU=People,DC=corp,DC=contoso,DC=com. Empty when the name has no DC parts.</summary>
    public static string DomainOfDn(string dn) =>
        string.Join('.', DcPart().Matches(dn).Select(m => m.Groups[1].Value));

    /// <summary>A DC= part after an unescaped comma, or at the start.</summary>
    [GeneratedRegex(@"(?:^|(?<!\\),)\s*DC=([^,\\]+)", RegexOptions.IgnoreCase)]
    private static partial Regex DcPart();

    [GeneratedRegex(@"^S-1-\d+(-\d+){1,14}$", RegexOptions.IgnoreCase)]
    private static partial Regex SidShape();

    sealed class Session : IDirectorySession
    {
        static readonly string[] Attributes = ["objectSid", "distinguishedName", "manager", "displayName", "cn", "sAMAccountName", "title", "department", "userAccountControl"];
        const string People = "(objectCategory=person)(objectClass=user)";
        const string NotDisabled = "(!(userAccountControl:1.2.840.113556.1.4.803:=2))";

        /* By the name asked for, so CONTOSO and contoso.com may each have a connection to the same domain. */
        readonly Dictionary<string, (LdapConnection Ldap, string BaseDn)> _open = new(StringComparer.OrdinalIgnoreCase);

        public DirectoryPerson? BySid(string domain, string sid) =>
            SidShape().IsMatch(sid) ? Read(domain, $"<SID={sid}>") : null;

        public DirectoryPerson? ByDn(string dn) => Read(DomainOfDn(dn), dn);

        public List<DirectoryPerson> Search(string domain, string text, int most) =>
            Query(domain, $"(&{People}{NotDisabled}(anr={Escape(text)}))", most).OrderBy(p => p.Name, StringComparer.CurrentCultureIgnoreCase).ToList();

        public List<DirectoryPerson> ReportsOf(string domain, IReadOnlyCollection<string> managerDns) =>
            Query(domain, $"(&{People}(|{string.Concat(managerDns.Select(d => $"(manager={Escape(d)})"))}))", int.MaxValue);

        DirectoryPerson? Read(string domain, string dn)
        {
            var (ldap, _) = Connect(domain);
            try
            {
                var r = (SearchResponse)ldap.SendRequest(new SearchRequest(dn, "(objectClass=*)", SearchScope.Base, Attributes));
                return r.Entries.Count > 0 ? Person(r.Entries[0]) : null;
            }
            catch (DirectoryOperationException ex) when (ex.Response?.ResultCode == ResultCode.NoSuchObject) { return null; }
            catch (DirectoryException ex) { throw Failed(domain, ex); }
        }

        List<DirectoryPerson> Query(string domain, string filter, int most)
        {
            var (ldap, baseDn) = Connect(domain);
            var people = new List<DirectoryPerson>();
            var page = new PageResultRequestControl(Math.Min(most, 500));
            var request = new SearchRequest(baseDn, filter, SearchScope.Subtree, Attributes);
            request.Controls.Add(page);
            try
            {
                while (true)
                {
                    var r = (SearchResponse)ldap.SendRequest(request);
                    foreach (SearchResultEntry e in r.Entries) people.Add(Person(e));
                    var cookie = r.Controls.OfType<PageResultResponseControl>().FirstOrDefault()?.Cookie;
                    if (people.Count >= most || cookie is not { Length: > 0 }) return people;
                    page.Cookie = cookie;
                }
            }
            catch (DirectoryException ex) { throw Failed(domain, ex); }
        }

        static DirectoryPerson Person(SearchResultEntry e)
        {
            string? Text(string name) => e.Attributes[name] is { Count: > 0 } a ? a.GetValues(typeof(string))[0] as string : null;
            var sid = e.Attributes["objectSid"] is { Count: > 0 } s && s.GetValues(typeof(byte[]))[0] is byte[] raw ? new SecurityIdentifier(raw, 0).Value : "";
            var account = Text("sAMAccountName");
            var disabled = int.TryParse(Text("userAccountControl"), out var flags) && (flags & 2) != 0;
            return new DirectoryPerson(sid, Text("distinguishedName") ?? e.DistinguishedName, Text("manager"), Text("displayName") ?? Text("cn") ?? account ?? e.DistinguishedName,
                                       account, Text("title"), Text("department"), !disabled);
        }

        (LdapConnection Ldap, string BaseDn) Connect(string domain)
        {
            if (_open.TryGetValue(domain, out var have)) return have;
            if (!OperatingSystem.IsWindows()) throw new DirectoryUnavailableException("Active Directory is read on Windows only.");
            try { return _open[domain] = Bind(domain, rediscover: false); }
            catch (LdapException) { /* The controller Windows remembered may be down: look for another, once. */ }
            try { return _open[domain] = Bind(domain, rediscover: true); }
            catch (LdapException ex) { throw Failed(domain, ex); }
        }

        static (LdapConnection, string) Bind(string domain, bool rediscover)
        {
            var (server, dnsDomain) = DomainController.Find(domain, rediscover);
            var ldap = new LdapConnection(new LdapDirectoryIdentifier(server, 389, true, false), null, AuthType.Negotiate) { Timeout = TimeSpan.FromSeconds(5) };
            try
            {
                ldap.SessionOptions.ProtocolVersion = 3;
                ldap.SessionOptions.Signing = true;
                ldap.SessionOptions.Sealing = true;
                ldap.SessionOptions.ReferralChasing = ReferralChasingOptions.None;
                ldap.Bind();
                return (ldap, string.Join(',', dnsDomain.Split('.').Select(p => $"DC={p}")));
            }
            catch { ldap.Dispose(); throw; }
        }

        static DirectoryUnavailableException Failed(string domain, Exception ex) =>
            new($"Active Directory for {(domain.Length > 0 ? domain : "this server's domain")} did not answer: {ex.Message}", ex);

        public void Dispose()
        {
            foreach (var (ldap, _) in _open.Values) ldap.Dispose();
            _open.Clear();
        }
    }
}

/// <summary>Windows' own search for a domain controller: takes a domain's short name (CONTOSO) or its DNS name, or none for this server's domain.</summary>
static class DomainController
{
    const uint ForceRediscovery = 0x1, DirectoryServiceRequired = 0x10, ReturnDnsName = 0x40000000;

    public static (string Server, string DnsDomain) Find(string domain, bool rediscover)
    {
        var error = DsGetDcNameW(null, domain.Length > 0 ? domain : null, 0, null, ReturnDnsName | DirectoryServiceRequired | (rediscover ? ForceRediscovery : 0), out var found);
        if (error != 0)
            throw new DirectoryUnavailableException($"No domain controller was found for {(domain.Length > 0 ? domain : "this server's domain")}: {new Win32Exception(error).Message}");
        try
        {
            var info = Marshal.PtrToStructure<Info>(found);
            return (info.DomainControllerName.TrimStart('\\').TrimEnd('.'), info.DomainName.TrimEnd('.'));
        }
        finally { _ = NetApiBufferFree(found); }
    }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    struct Info
    {
        public string DomainControllerName;
        public string DomainControllerAddress;
        public uint DomainControllerAddressType;
        public Guid DomainGuid;
        public string DomainName;
        public string DnsForestName;
        public uint Flags;
        public string DcSiteName;
        public string ClientSiteName;
    }

    [DllImport("netapi32.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
    static extern int DsGetDcNameW(string? computer, string? domain, nint domainGuid, string? site, uint flags, out nint info);

    [DllImport("netapi32.dll", ExactSpelling = true)]
    static extern int NetApiBufferFree(nint buffer);
}
