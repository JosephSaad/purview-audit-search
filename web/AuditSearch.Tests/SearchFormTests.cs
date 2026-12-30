using System.Net;
using System.Text.RegularExpressions;
using AuditSearch.Infrastructure;
using AuditSearch.Preview;
using Xunit;

namespace AuditSearch.Tests;

/// <summary>The search form's dates, times and place, on the real page.</summary>
public class SearchFormTests(PreviewFactory factory) : IClassFixture<PreviewFactory>
{
    readonly HttpClient _client = factory.CreateClient(new() { AllowAutoRedirect = false });

    async Task<string> Get(string url)
    {
        var r = await _client.GetAsync(url);
        Assert.Equal(HttpStatusCode.OK, r.StatusCode);
        return WebUtility.HtmlDecode(await r.Content.ReadAsStringAsync());
    }

    static string Chosen(string page, string list) =>
        Regex.Match(Regex.Match(page, $@"<select name=""{list}""[\s\S]*?</select>").Value, @"<option value=""([^""]*)"" selected").Groups[1].Value;
    static string Day(string page, string box) => Regex.Match(page, $@"name=""{box}"" value=""([^""]*)""").Groups[1].Value;

    [Fact]
    public async Task The_form_opens_on_Custom_with_the_last_24_hours_in_steps_of_five_minutes()
    {
        var page = await Get("/");
        Assert.Equal("custom", Chosen(page, "Range"));
        var from = DateTime.Parse(Day(page, "FromDay") + " " + Chosen(page, "FromTime"));
        var to = DateTime.Parse(Day(page, "ToDay") + " " + Chosen(page, "ToTime"));
        Assert.InRange((to - from).TotalMinutes, 24 * 60, 24 * 60 + 5);
        Assert.Equal(0, from.Minute % 5);
        Assert.Equal(0, to.Minute % 5);
        Assert.DoesNotContain("datetime-local", page);
        Assert.Equal(288, Regex.Matches(Regex.Match(page, @"<select name=""FromTime""[\s\S]*?</select>").Value, "<option").Count);
        Assert.Contains(@"<option value=""23:55""", page);
    }

    [Fact]
    public async Task A_date_and_its_time_are_searched_together_and_shown_again()
    {
        var page = await Get("/?run=1&Range=custom&FromDay=2026-12-18&FromTime=14%3A05&ToDay=2026-12-19&ToTime=00%3A00");
        Assert.Contains("2026-12-18 14:05 to 2026-12-19 00:00", page);
        Assert.Equal("14:05", Chosen(page, "FromTime"));
        Assert.Contains("From=2026-12-18T14%3A05", page);   // the links of the result hold them as one
    }

    [Fact]
    public async Task An_older_link_keeps_a_time_between_two_steps()
    {
        var page = await Get("/?run=1&Range=custom&From=2026-12-18T12:23&To=2026-12-19T12:00");
        Assert.Contains("2026-12-18 12:23 to 2026-12-19 12:00", page);
        Assert.Equal("12:23", Chosen(page, "FromTime"));
    }

    [Fact]
    public async Task A_quick_range_stands_until_a_date_or_time_is_changed()
    {
        const string shown = "&From0=2026-11-21T00:05&To0=2026-12-21T00:05";
        var kept = await Get("/?run=1&Range=30d&FromDay=2026-11-21&FromTime=00%3A05&ToDay=2026-12-21&ToTime=00%3A05" + shown);
        Assert.Contains("last 30 days", kept);
        var typed = await Get("/?run=1&Range=30d&FromDay=2026-11-21&FromTime=00%3A10&ToDay=2026-12-21&ToTime=00%3A05" + shown);
        Assert.Contains("2026-11-21 00:10 to 2026-12-21 00:05", typed);
        Assert.Equal("custom", Chosen(typed, "Range"));
    }

    [Theory]
    [InlineData("99:99")]
    [InlineData("")]
    [InlineData("2 PM")]
    public async Task A_crafted_time_is_midnight_not_a_crash(string time) =>
        Assert.Contains("2026-12-18 00:00 to 2026-12-19", await Get("/?run=1&Range=custom&FromDay=2026-12-18&FromTime=" + Uri.EscapeDataString(time) + "&ToDay=2026-12-19&ToTime=08%3A00"));

    [Theory]
    [InlineData("12:20:00", "12:20:00", "12:20:00")]
    [InlineData("12:20:01", "12:20:00", "12:25:00")]
    [InlineData("23:57:30", "23:55:00", "1.00:00:00")]
    public void Times_move_outward_to_a_step(string at, string down, string up)
    {
        var day = new DateTime(2026, 12, 1);
        Assert.Equal(day + TimeSpan.Parse(down), SearchCriteria.StepDown(day + TimeSpan.Parse(at)));
        Assert.Equal(day + TimeSpan.Parse(up), SearchCriteria.StepUp(day + TimeSpan.Parse(at)));
    }

    [Theory]
    [InlineData("contoso.crm.dynamics.com", "https://contoso.crm.dynamics.com")]
    [InlineData(" https://contoso.crm.dynamics.com/ ", "https://contoso.crm.dynamics.com")]
    [InlineData("https://contoso.crm.dynamics.com/main.aspx?appid=1&pagetype=entitylist", "https://contoso.crm.dynamics.com")]
    [InlineData("contoso.crm4.dynamics.com/*", "https://contoso.crm4.dynamics.com")]
    [InlineData("https://contoso.crm.microsoftdynamics.us", "https://contoso.crm.microsoftdynamics.us")]
    [InlineData("https://contoso.sharepoint.com/sites/crm.dynamics.com", null)]   // told by the host, not by the text
    [InlineData("https://contoso*", null)]
    [InlineData("Contoso (default)", null)]
    [InlineData("unqcontoso", null)]
    [InlineData("*", null)]
    [InlineData("  ", null)]
    public void An_environment_address_in_the_place_box_is_read_as_records_hold_it(string typed, string? expected)
    {
        var q = new SearchCriteria { Location = typed }.Normalized();
        Assert.Equal(expected, q.Environment);
        Assert.Equal(expected is null && typed.Trim().Length > 0 ? typed.Trim() : null, q.Location);   // any other place is searched as it was typed
        // Links and the background queue carry the same search, and a place chosen beside the results takes the address's turn.
        Assert.Equal(expected ?? q.Location, q.RouteValues().GetValueOrDefault("Location"));
        Assert.Equal(expected, q.Normalized().Environment);
        Assert.Equal("unqcontoso", q.With(c => c.Location = "unqcontoso").RouteValues()["Location"]);
    }

    [Fact]
    public async Task One_box_takes_a_site_a_workspace_or_an_environment()
    {
        var page = await Get("/?run=1&Range=7d&Location=contoso-test.crm.dynamics.com");
        Assert.Contains("<label>Site, workspace, or environment <input name=\"Location\" value=\"https://contoso-test.crm.dynamics.com\"", page);
        Assert.DoesNotContain("name=\"Environment\"", page);
        // The environment's own name finds the same records as its address.
        Assert.Equal(Found(page), Found(await Get("/?run=1&Range=7d&Source=Dataverse&Location=unqcontosotest")));
        Assert.True(Found(await Get("/?run=1&Range=7d&Location=" + Uri.EscapeDataString("Contoso (default)"))) > 0);
    }

    [Fact]
    public async Task An_environment_address_finds_that_environments_records_whatever_service_was_chosen()
    {
        var page = await Get("/?run=1&Range=7d&Location=contoso-test.crm.dynamics.com");
        Assert.Contains("Everything in Dataverse, last 7 days, in the environment at https://contoso-test.crm.dynamics.com.", page);
        Assert.Contains("record in contoso-test.crm.dynamics.com<", page);   // a result says the environment by its address
        Assert.DoesNotContain("record in unqcontoso", page);
        Assert.Contains("Environment: https://contoso-test.crm.dynamics.com", page);           // the chip that removes it
        Assert.Contains("Location=https%3A%2F%2Fcontoso-test.crm.dynamics.com", page);      // paging and export keep it
        Assert.Contains("<b>Environment address</b> https://contoso-test.crm.dynamics.com", await Get("/Admin/Log?Action=Search"));
        // The export of the same search holds the same records.
        var csv = await Get("/?handler=Export&run=1&Range=7d&Location=contoso-test.crm.dynamics.com");
        var found = int.Parse(Regex.Match(page, @"<strong>(\d+) record").Groups[1].Value);
        Assert.True(found > 0);
        Assert.Equal(found + 1, csv.Split("\r\n", StringSplitOptions.RemoveEmptyEntries).Length);
    }

    [Fact]
    public async Task An_environment_address_with_another_service_says_which_service_has_it()
    {
        var page = await Get("/?run=1&Range=7d&Source=SharePoint&Location=contoso.crm.dynamics.com");
        Assert.Contains("Only Dataverse records name the address of their environment", page);
    }

    [Fact]
    public void The_address_goes_to_the_procedure_as_one_more_refine_row_and_survives_the_background_queue()
    {
        var q = new SearchCriteria { Source = "Dataverse", Location = "contoso.crm.dynamics.com", F = [new() { Field = "EntityName", Op = "is", Value = "account" }] }.Normalized();
        var back = System.Text.Json.JsonSerializer.Deserialize<SearchCriteria>(System.Text.Json.JsonSerializer.Serialize(q, ExportJobs.Json), ExportJobs.Json)!.Normalized();
        Assert.Equal(q.FiltersJson(), back.FiltersJson());
        Assert.Contains("\"field\":\"InstanceUrl\",\"op\":\"starts\",\"value\":\"https://contoso.crm.dynamics.com\"", q.FiltersJson());
        Assert.Single(q.F);
        Assert.True(AuditSearch.Pages.IndexModel.ReadsEveryRecord(q));
    }

    [Fact]
    public async Task The_form_uses_Purviews_own_names()
    {
        var page = await Get("/");
        Assert.Contains("id=\"workloads-name\">Workloads</span>", page);   // a group of boxes to tick, named as Purview names its list
        foreach (var name in new[] { "Date and time range Start <", "Date and time range End <", "Activities - friendly names", "Users <", "Activities - operation names <", "ObjectId (File, folder, or site) <" })
            Assert.Contains("<label>" + name, page);
        foreach (var before in new[] { "<label>Person", "<label>Service", "<label>Kind of activity", "<label>From", "<label>To " })
            Assert.DoesNotContain(before, page);
    }

    static int Found(string page) => int.Parse(Regex.Match(page, @"<strong>(\d+) record").Groups[1].Value);

    [Fact]
    public async Task Operation_names_are_typed_as_Purview_takes_them_separated_by_commas()
    {
        var one = Found(await Get("/?run=1&Range=7d&Operation=FileAccessed"));
        var other = Found(await Get("/?run=1&Range=7d&Operation=FileDownloaded"));
        Assert.True(one > 0 && other > 0);
        var both = await Get("/?run=1&Range=7d&Operation=" + Uri.EscapeDataString("FileAccessed,filedownloaded , "));
        Assert.Equal(one + other, Found(both));
        Assert.Contains(@"name=""Operation"" value=""FileAccessed, filedownloaded""", both);      // the box keeps them
        Assert.Equal(one + other, Found(await Get("/?run=1&Range=7d&Operation=FileAccessed&Ops%5B0%5D=FileDownloaded")));   // typed and ticked: either
        Assert.True(Found(await Get("/?run=1&Range=7d&Operation=File*")) >= one + other);
        Assert.Contains("is searched on its own", await Get("/?run=1&Range=7d&Operation=File*,PageViewed"));
    }

    [Fact]
    public void Operation_names_reach_the_procedure_whole_or_as_one_start()
    {
        var list = new SearchCriteria { Operation = "A, B,a", Ops = ["C"] }.Normalized();
        Assert.Null(list.OperationStart());
        Assert.Equal(["C", "A", "B"], list.AllOperations());
        var start = new SearchCriteria { Operation = "File*" }.Normalized();
        Assert.Equal("File*", start.OperationStart());
        Assert.Empty(start.AllOperations());
        Assert.Null(new SearchCriteria { Operation = " , " }.Normalized().Operation);
    }

    [Fact]
    public async Task Two_users_at_once_find_the_records_of_either()
    {
        var page = await Get("/?run=1&Range=7d&User=avery@contoso.com,drew@contoso.com");
        Assert.DoesNotContain("Give one user at a time", page);
        Assert.Equal(Found(await Get("/?run=1&Range=7d&User=avery@contoso.com")) + Found(await Get("/?run=1&Range=7d&User=drew@contoso.com")), Found(page));
    }

    [Fact]
    public void An_ObjectId_matches_any_part_so_a_star_at_its_ends_is_dropped() =>
        Assert.Equal("finance", new SearchCriteria { ObjectContains = "*finance*" }.Normalized().ObjectContains);

    [Fact]
    public async Task The_top_bar_stays_in_view()
    {
        Assert.Matches(@"\.top \{ position: sticky; top: 0; z-index: 10; \}", await Get("/site.css"));
    }
}
