using System.Net;
using System.Text.RegularExpressions;
using AuditSearch.Infrastructure;
using AuditSearch.Preview;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.Logging.Abstractions;
using Xunit;

namespace AuditSearch.Tests;

/// <summary>Who reports to whom, walked up from a person and counted down from a leader.</summary>
public class OrganizationTests
{
    const string Avery = PreviewAuth.Sid, Account = PreviewAuth.Name;
    static (PreviewDirectory Directory, OrgDirectory Org) New()
    {
        var d = new PreviewDirectory();
        return (d, new OrgDirectory(d, NullLogger<OrgDirectory>.Instance));
    }

    [Fact]
    public async Task A_line_holds_the_person_and_everyone_above_them_and_nobody_else()
    {
        var line = await New().Org.LineAsync(Avery, Account);
        Assert.True(line.Complete);
        Assert.Equal(new[] { Avery, PreviewDirectory.Sasha, PreviewDirectory.Rowan }.Order(), line.Sids.Order());
    }

    [Fact]
    public async Task Someone_the_directory_does_not_know_has_only_themselves_in_their_line()
    {
        var line = await New().Org.LineAsync("S-1-5-21-9-9-9-9", @"OTHER\x");
        Assert.Equal(["S-1-5-21-9-9-9-9"], line.Sids);
    }

    [Fact]
    public async Task Managers_in_a_circle_end_the_walk_and_the_count()
    {
        var (d, org) = New();
        d.People.RemoveAll(p => p.Sid == PreviewDirectory.Rowan);
        d.People.Add(PreviewDirectory.Make(PreviewDirectory.Rowan, "Rowan Hale", "Avery Lee"));
        Assert.Equal(3, (await org.LineAsync(Avery, Account)).Sids.Count);
        var size = await org.SizeAsync("CONTOSO", d.People.Single(p => p.Sid == PreviewDirectory.Rowan));
        Assert.Equal(new OrganizationSize(2, 123, true), size);
    }

    [Fact]
    public async Task A_directory_that_does_not_answer_gives_the_person_alone_and_says_it_is_not_whole()
    {
        var (d, org) = New();
        d.Down = true;
        var line = await org.LineAsync(Avery, Account);
        Assert.False(line.Complete);
        Assert.Equal([Avery], line.Sids);
        await Assert.ThrowsAsync<DirectoryUnavailableException>(() => org.FindAsync("Rowan", Account));
    }

    [Fact]
    public async Task A_line_is_read_once_and_remembered()
    {
        var (d, org) = New();
        await org.LineAsync(Avery, Account);
        var reads = d.Reads;
        await org.LineAsync(Avery, Account);
        Assert.Equal(3, reads);
        Assert.Equal(reads, d.Reads);
    }

    [Fact]
    public async Task An_organization_is_counted_to_the_bottom_without_disabled_accounts()
    {
        var (d, org) = New();
        d.People.Add(PreviewDirectory.Make("S-1-5-21-1-2-3-5001", "Left Already", "Sasha Reyes", enabled: false));
        d.People.Add(PreviewDirectory.Make("S-1-5-21-1-2-3-5002", "Still Here", "Left Already"));
        var size = await org.SizeAsync("CONTOSO", d.People.Single(p => p.Sid == PreviewDirectory.Rowan));
        Assert.Equal(new OrganizationSize(2, 124, true), size);   // Sasha, Quinn, Avery, 120 operators, and the one under a disabled manager
    }

    [Theory]
    [InlineData("Rowan", "CONTOSO", 1)]
    [InlineData(@"FABRIKAM\Rowan", "FABRIKAM", 1)]
    [InlineData("Operator", "CONTOSO", OrgDirectory.MaxMatches)]
    public async Task A_leader_is_looked_for_in_the_askers_domain_unless_another_is_typed(string typed, string domain, int matches)
    {
        var (found, people) = await New().Org.FindAsync(typed, Account);
        Assert.Equal(domain, found);
        Assert.Equal(matches, people.Count);
    }

    [Fact]
    public void A_grant_to_an_organization_reaches_its_line_and_gives_only_Researcher()
    {
        var line = new HashSet<string> { Avery, PreviewDirectory.Rowan };
        Assert.True(AccessRules.InGrantedOrganization(line, [(PreviewDirectory.Morgan, "Researcher"), (PreviewDirectory.Rowan, "Researcher")]));
        Assert.False(AccessRules.InGrantedOrganization(line, [(PreviewDirectory.Morgan, "Researcher")]));
        Assert.False(AccessRules.InGrantedOrganization(line, [(PreviewDirectory.Rowan, "Admin")]));
    }

    [Theory]
    [InlineData("CN=Ann,OU=People,DC=corp,DC=contoso,DC=com", "corp.contoso.com")]
    [InlineData(@"CN=Lee\, Ann,OU=a,dc=contoso,dc=com", "contoso.com")]
    [InlineData(@"CN=x\,DC=evil,DC=contoso,DC=com", "contoso.com")]
    [InlineData("CN=Ann", "")]
    public void The_domain_of_a_distinguished_name(string dn, string domain) => Assert.Equal(domain, ActiveDirectorySource.DomainOfDn(dn));

    [Fact]
    public void What_is_typed_cannot_change_the_directory_filter() =>
        Assert.Equal(@"a\2a\29\28x=\5c\00", ActiveDirectorySource.Escape("a*)(x=\\\0"));

    [Fact]
    public void A_domain_Windows_does_not_know_is_said_to_be_unknown()
    {
        using var session = new ActiveDirectorySource().Open();
        var ex = Assert.Throws<DirectoryUnavailableException>(() => session.BySid("no-such-domain.invalid", Avery));
        Assert.Contains("no-such-domain.invalid", ex.Message);
    }
}

/// <summary>The Access page and the way in, with the sample organization. Each test has a site of its own: they change its grants.</summary>
public class OrganizationPageTests
{
    static (HttpClient Client, PreviewDirectory Directory, List<GrantRow> Grants) Site(PreviewFactory f)
    {
        var client = f.CreateClient(new() { AllowAutoRedirect = false });
        return (client, (PreviewDirectory)f.Services.GetRequiredService<IDirectorySource>(), ((PreviewDb)f.Services.GetRequiredService<Db>()).Grants);
    }

    static GrantRow Org(string sid, string role = "Researcher") => new(50, sid, @"Leader (CONTOSO\leader)", "Org", role, "test", DateTime.UtcNow);

    static async Task<HttpResponseMessage> Post(HttpClient c, string handler, params (string, string)[] fields)
    {
        var token = Regex.Match(await c.GetStringAsync("/Admin/Access"), @"name=""__RequestVerificationToken"" type=""hidden"" value=""([^""]+)""").Groups[1].Value;
        return await c.PostAsync($"/Admin/Access?handler={handler}",
            new FormUrlEncodedContent(fields.Append(("__RequestVerificationToken", token)).Select(x => new KeyValuePair<string, string>(x.Item1, x.Item2))));
    }

    [Fact]
    public async Task A_leader_is_found_counted_and_granted()
    {
        using var f = new PreviewFactory();
        var (c, _, grants) = Site(f);
        var found = WebUtility.HtmlDecode(await (await Post(c, "Grant", ("account", "rowan"), ("type", "Org"), ("role", "Searcher"))).Content.ReadAsStringAsync());
        Assert.Contains("Chief Operating Officer", found);
        Assert.Contains(PreviewDirectory.Rowan, found);

        var chosen = await (await Post(c, "Leader", ("domain", "CONTOSO"), ("sid", PreviewDirectory.Rowan))).Content.ReadAsStringAsync();
        Assert.Contains("2 report directly and 123 in all", chosen);
        Assert.Contains("every record this site holds", chosen);
        Assert.DoesNotContain(grants, g => g.PrincipalType == "Org");      // looking grants nothing

        Assert.Equal(HttpStatusCode.Redirect, (await Post(c, "GrantLeader", ("domain", "CONTOSO"), ("sid", PreviewDirectory.Rowan), ("role", "Admin"))).StatusCode);
        var g = Assert.Single(grants, x => x.PrincipalType == "Org");
        Assert.Equal((PreviewDirectory.Rowan, "Researcher", @"Rowan Hale (CONTOSO\rowan)"), (g.PrincipalSid, g.Role, g.PrincipalName));

        var page = await c.GetStringAsync("/Admin/Access");
        Assert.Contains("<td>All users under</td><td>Researcher</td>", page);
        Assert.Matches(@"<option value=""Org""[^>]*>All users under</option>", page);
        Assert.Contains("grant Researcher to Rowan Hale", await c.GetStringAsync("/Admin/Log?Action=Admin"));

        await Post(c, "GrantLeader", ("domain", "CONTOSO"), ("sid", PreviewDirectory.Morgan));      // a second organization beside it
        Assert.Equal(2, grants.Count(x => x.PrincipalType == "Org"));
        await Post(c, "Revoke", ("id", g.GrantId.ToString()));
        Assert.Equal(PreviewDirectory.Morgan, Assert.Single(grants, x => x.PrincipalType == "Org").PrincipalSid);
    }

    [Fact]
    public async Task All_users_under_someone_are_Researchers_whatever_role_is_sent_and_the_form_alone_grants_nothing()
    {
        using var f = new PreviewFactory();
        var (c, _, grants) = Site(f);
        Assert.Contains("Grant Researcher to all of them", await (await Post(c, "Grant", ("account", "rowan"), ("type", "Org"), ("role", "Admin"))).Content.ReadAsStringAsync());
        await Post(c, "Grant", ("account", "S-1-5-21-1-2-3-9001"), ("type", "User"), ("role", "Researcher"));      // not a role for one person
        Assert.DoesNotContain(grants, g => g.PrincipalSid == "S-1-5-21-1-2-3-9001");
        // One match goes straight to the count; several are listed to choose from.
        Assert.Contains("2 report directly and 123 in all", await (await Post(c, "Grant", ("account", "rowan"), ("type", "Org"), ("role", "Searcher"))).Content.ReadAsStringAsync());
        var several = await (await Post(c, "Grant", ("account", "Operator"), ("type", "Org"), ("role", "Searcher"))).Content.ReadAsStringAsync();
        Assert.Contains(">Choose</button>", several);
        Assert.DoesNotContain("report directly", several);
        Assert.DoesNotContain(grants, g => g.PrincipalType == "Org");
    }

    [Fact]
    public async Task An_Admin_can_be_a_Researcher_too_and_stays_an_Admin()
    {
        using var f = new PreviewFactory();
        var (c, _, grants) = Site(f);
        await Post(c, "GrantLeader", ("domain", "CONTOSO"), ("sid", PreviewAuth.Sid));
        Assert.Equal(new[] { "Admin", "Researcher" }, grants.Where(g => g.PrincipalSid == PreviewAuth.Sid).Select(g => g.Role).Order());
        Assert.Equal(HttpStatusCode.OK, (await c.GetAsync("/Admin/Access")).StatusCode);
    }

    [Fact]
    public async Task Someone_under_a_granted_leader_may_search_but_not_administer_until_it_is_revoked()
    {
        using var f = new PreviewFactory();
        var (c, _, grants) = Site(f);
        grants.Clear();
        Assert.Equal(HttpStatusCode.Redirect, (await c.GetAsync("/")).StatusCode);
        grants.Add(Org(PreviewDirectory.Morgan));                       // another leader's organization
        Assert.Equal(HttpStatusCode.Redirect, (await c.GetAsync("/")).StatusCode);
        grants.Add(Org(PreviewDirectory.Rowan));                        // two levels up
        Assert.Equal(HttpStatusCode.OK, (await c.GetAsync("/")).StatusCode);
        Assert.Equal(HttpStatusCode.Redirect, (await c.GetAsync("/Admin/Access")).StatusCode);
        grants.RemoveAll(g => g.PrincipalSid == PreviewDirectory.Rowan);
        Assert.Equal(HttpStatusCode.Redirect, (await c.GetAsync("/")).StatusCode);
    }

    [Fact]
    public async Task The_directory_is_not_asked_about_someone_who_is_let_in_anyway_or_when_no_organization_is_granted()
    {
        using var f = new PreviewFactory();
        var (c, d, grants) = Site(f);
        await c.GetAsync("/");
        grants.Add(Org(PreviewDirectory.Rowan));
        await c.GetAsync("/");                                          // an administrator by their own grant
        grants.Clear();
        await c.GetAsync("/");
        Assert.Equal(0, d.Reads);
    }

    [Fact]
    public async Task When_the_directory_is_down_nobody_is_let_in_by_it_and_the_log_says_why()
    {
        using var f = new PreviewFactory();
        var (c, d, grants) = Site(f);
        d.Down = true;
        var page = WebUtility.HtmlDecode(await (await Post(c, "Grant", ("account", "rowan"), ("type", "Org"), ("role", "Searcher"))).Content.ReadAsStringAsync());
        Assert.Contains("No domain controller was found for CONTOSO", page);
        var admins = grants.ToList();
        grants.Clear();
        grants.Add(Org(PreviewDirectory.Rowan));
        Assert.Equal(HttpStatusCode.Redirect, (await c.GetAsync("/")).StatusCode);
        grants.AddRange(admins);
        Assert.Contains("Active Directory did not give everyone above this person", await c.GetStringAsync("/Admin/Log?Action=Denied"));
    }
}
