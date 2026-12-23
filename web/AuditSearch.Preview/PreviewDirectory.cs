using AuditSearch.Infrastructure;

namespace AuditSearch.Preview;

/// <summary>
/// A sample organization in place of Active Directory: Rowan leads Sasha and Quinn; Sasha leads Avery; Quinn leads 120
/// people. Morgan leads another organization. Switch Down on to see the pages when the directory does not answer.
/// </summary>
public sealed class PreviewDirectory : IDirectorySource
{
    public const string Rowan = "S-1-5-21-1-2-3-3001", Sasha = "S-1-5-21-1-2-3-3002", Quinn = "S-1-5-21-1-2-3-3003", Morgan = "S-1-5-21-1-2-3-3004";

    public bool Down { get; set; }
    /// <summary>How often a person was looked up, for the tests.</summary>
    public int Reads { get; private set; }
    public List<DirectoryPerson> People { get; } =
    [
        Make(Rowan, "Rowan Hale", null, "Chief Operating Officer"),
        Make(Sasha, "Sasha Reyes", "Rowan Hale", "Head of Compliance"),
        Make(Quinn, "Quinn Ito", "Rowan Hale", "Head of Operations"),
        Make(Morgan, "Morgan Frey", null, "Chief Information Officer"),
        Make(PreviewAuth.Sid, "Avery Lee", "Sasha Reyes", "Investigator"),
        .. Enumerable.Range(1, 120).Select(n => Make($"S-1-5-21-1-2-3-{4000 + n}", $"Operator {n:000}", "Quinn Ito", "Operator")),
    ];

    public static string Dn(string name) => $"CN={name},OU=People,DC=contoso,DC=com";
    public static DirectoryPerson Make(string sid, string name, string? manager, string? title = null, bool enabled = true) =>
        new(sid, Dn(name), manager is null ? null : Dn(manager), name, name.Split(' ')[0].ToLowerInvariant(), title, null, enabled);

    public IDirectorySession Open() => new Session(this);

    sealed class Session(PreviewDirectory d) : IDirectorySession
    {
        List<DirectoryPerson> People => d.Down ? throw new DirectoryUnavailableException("No domain controller was found for CONTOSO: the sample directory is switched off.") : d.People;

        public DirectoryPerson? BySid(string domain, string sid) { d.Reads++; return People.FirstOrDefault(p => p.Sid == sid); }
        public DirectoryPerson? ByDn(string dn) { d.Reads++; return People.FirstOrDefault(p => p.Dn == dn); }
        public List<DirectoryPerson> Search(string domain, string text, int most) =>
            People.Where(p => p.Enabled && (p.Name.StartsWith(text, StringComparison.OrdinalIgnoreCase) || p.Account == text.ToLowerInvariant())).Take(most).ToList();
        public List<DirectoryPerson> ReportsOf(string domain, IReadOnlyCollection<string> managerDns) =>
            People.Where(p => p.ManagerDn is { } m && managerDns.Contains(m)).ToList();
        public void Dispose() { }
    }
}
