using System.Net;
using AuditSearch.Infrastructure;
using AuditSearch.Preview;
using Xunit;

namespace AuditSearch.Tests;

/// <summary>
/// The real pages, rendered against the preview's sample records and the shipped catalog: what a person sees, short of
/// a database and Windows sign-in. These would have caught a search form that never ran its search.
/// </summary>
public class PageTests : IClassFixture<PreviewFactory>
{
    readonly HttpClient _client;
    public PageTests(PreviewFactory factory) => _client = factory.CreateClient(new() { AllowAutoRedirect = false });

    async Task<string> Get(string url)
    {
        var r = await _client.GetAsync(url);
        var body = WebUtility.HtmlDecode(await r.Content.ReadAsStringAsync());
        Assert.True(r.StatusCode == HttpStatusCode.OK, $"{url}: {(int)r.StatusCode} {System.Text.RegularExpressions.Regex.Match(body, @"[A-Za-z.]*Exception: [^<\n]{0,300}").Value}");
        return body;
    }

    [Fact]
    public async Task The_search_page_opens_on_the_common_questions()
    {
        var html = await Get("/");
        Assert.Contains("Start from a common question", html);
        Assert.Contains("Files shared with guests", html);
        Assert.DoesNotContain("Narrow to", html);
    }

    [Fact]
    public async Task A_submitted_search_runs_and_reads_in_sentences()
    {
        var html = await Get("/?run=1&Range=7d");
        Assert.Contains("Everything in every service, last 7 days.", html);
        Assert.Contains("300 records", html);
        Assert.Contains("Narrow to", html);
        Assert.Contains("Change this search", html);
        Assert.Matches(@"[a-z]+@contoso\.com (opened|edited|downloaded|viewed|searched)", html);
    }

    [Fact]
    public async Task Every_common_question_runs()
    {
        foreach (var q in Questions.All)
        {
            var query = AuditSearch.Pages.IndexModel.QueryOf(q.Search);
            var html = await Get("/" + query);
            Assert.DoesNotContain("class=\"error\"", html);
            Assert.Contains(" record", html);
        }
    }

    [Fact]
    public async Task A_logged_search_says_how_many_it_found_and_which_page_was_shown()
    {
        // 300 sample records, 50 a page: the log's count is the 50 shown, and the detail holds the 300 and the page.
        await Get("/?run=1&Range=7d&P=2");
        var log = await Get("/Admin/Log?Action=Search");
        Assert.Contains("Records shown", log);
        Assert.Matches(@"<b>Found</b> 300 records</span><span class=""logpair""><b>Page</b> 2</span></td><td class=""num"">50</td>", log);
    }

    [Fact]
    public async Task A_refine_row_on_a_paired_value_is_said_in_words()
    {
        var html = await Get("/?run=1&Range=7d&Kind=PowerPlatform%7CApps&F%5B0%5D.Field=PropertyCollection%5BName%3Dpowerplatform.analytics.resource.power_app.display_name%5D.Value&F%5B0%5D.Op=starts&F%5B0%5D.Value=Exp");
        Assert.Contains("where App name starts with “Exp”", html);
        Assert.Contains("opened the app Expense claims", html);
        Assert.DoesNotContain("opened the app Leave requests", html);
    }

    [Fact]
    public async Task A_place_reads_as_its_site_name_in_the_summary_and_chips()
    {
        var html = await Get("/?run=1&Range=7d&Source=SharePoint&Location=https%3A%2F%2Fcontoso.sharepoint.com%2Fsites%2Ffinance");
        Assert.Contains("Everything in SharePoint, last 7 days, in finance.", html);
        Assert.Contains("Place: finance", html);
        Assert.Matches(@"searched finance for (salaries|budget|layoffs plan)", html);
    }

    [Fact]
    public async Task A_refine_row_without_a_service_says_what_to_do()
    {
        var html = await Get("/?run=1&Range=7d&F%5B0%5D.Field=SiteUrl&F%5B0%5D.Op=is&F%5B0%5D.Value=x");
        Assert.Contains("choose a service or a kind of activity first", html);
    }

    [Fact]
    public async Task A_record_opens_in_words_and_admin_pages_render()
    {
        var html = await Get("/?run=1&Range=7d&Source=PowerBI&Ops%5B0%5D=ShareReport");
        var id = System.Text.RegularExpressions.Regex.Match(html, @"/Record\?id=([0-9a-f-]+)").Groups[1].Value;
        var record = await Get("/Record?id=" + id);
        Assert.Contains("Shared a report", record);
        Assert.Contains("Everything the record says", record);
        Assert.Contains("Shared with (email)", record);
        var admin = await Get("/Admin/Interactions?Show=uncatalogued");
        Assert.Contains("FileVersionsAllDeleted", admin);
        Assert.Contains("File versions all deleted", admin);
        await Get("/Admin/Interactions");
        var fields = await Get("/Admin/Fields");
        Assert.Contains("PropertyCollection[]", fields);
        Assert.Contains("Connectors used", fields);
        Assert.DoesNotContain("shred.shred.", fields);
        Assert.Contains(@"CONTOSO\Compliance Investigators", await Get("/Admin/Access"));
        Assert.Contains("app@sharepoint", await Get("/Admin/Sources"));
        await Get("/Admin/Health");
        Assert.Contains("Search", await Get("/Admin/Log"));
    }
}
