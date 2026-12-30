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
    readonly PreviewFactory _factory;
    public PageTests(PreviewFactory factory)
    {
        _factory = factory;
        _client = factory.CreateClient(new() { AllowAutoRedirect = false });
    }

    [Fact]
    public async Task An_export_holds_every_match_logs_its_rows_and_leaves_no_file_behind()
    {
        var before = Directory.GetFiles(Path.GetTempPath(), "auditsearch-export-*.csv").Length;
        var r = await _client.GetAsync("/?handler=Export&run=1&Range=7d");
        Assert.Equal(HttpStatusCode.OK, r.StatusCode);
        Assert.Equal("text/csv", r.Content.Headers.ContentType?.MediaType);
        var bytes = await r.Content.ReadAsByteArrayAsync();
        Assert.Equal([0xEF, 0xBB, 0xBF], bytes[..3]);   // Excel reads it as UTF-8
        var lines = System.Text.Encoding.UTF8.GetString(bytes[3..]).Split("\r\n", StringSplitOptions.RemoveEmptyEntries);
        Assert.StartsWith("Time (", lines[0]);
        Assert.Equal(301, lines.Length);                // the header and all 300 sample records
        Assert.DoesNotContain(lines, l => l.StartsWith("Stopped at"));
        Assert.Equal(before, Directory.GetFiles(Path.GetTempPath(), "auditsearch-export-*.csv").Length);
        var log = await Get("/Admin/Log?Action=Export");
        Assert.Matches(@"<td class=""num"">300</td>", log);
    }

    [Fact]
    public async Task The_search_page_says_which_dates_are_held_and_what_a_time_range_misses()
    {
        var page = await Get("/?run=1&Range=30d&Source=SharePoint");
        Assert.Contains("Held now:", page);
        Assert.Contains("of this time range is held. Nothing before", page);   // the sample records are a week old at most
        Assert.Contains("Custom: the Start and End dates", page);
        Assert.Contains(@"name=""From0""", page);
        // An error is shown above the form, not under it where it was missed.
        var bad = await Get("/?run=1&Range=custom&From=2026-12-02T00:00&To=2026-12-01T00:00");
        Assert.True(bad.IndexOf("The Start of the date and time range must be before its End.", StringComparison.Ordinal) is var at and > 0
                    && at < bad.IndexOf(@"<form method=""get""", StringComparison.Ordinal));
    }

    [Fact]
    public async Task A_search_that_reads_every_record_of_a_big_range_offers_the_background_first()
    {
        // The sample holds 300 records; with the limit at 100 a "contains" search is not run until the person says so.
        using var small = _factory.WithWebHostBuilder(b => b.UseSetting("AuditSearch:BackgroundSearchRecords", "100"));
        var c = small.CreateClient();
        var page = await c.GetStringAsync("/?run=1&Range=7d&ObjectContains=sites");
        Assert.Contains("This search was not run yet", page);
        Assert.Contains("about 300 records", page);
        Assert.Contains("Run it in the background", page);
        Assert.DoesNotContain("class=\"results\"", page);
        // Narrowed by a person it reads an index first, and runs; so does one the person chose to wait for.
        Assert.DoesNotContain("This search was not run yet", await c.GetStringAsync("/?run=1&Range=7d&ObjectContains=sites&User=drew@contoso.com"));
        Assert.DoesNotContain("This search was not run yet", await c.GetStringAsync("/?run=1&Range=7d&ObjectContains=sites&wait=true"));
        // At the shipped limit the sample is far under it.
        Assert.DoesNotContain("This search was not run yet", await Get("/?run=1&Range=7d&ObjectContains=sites"));
    }

    [Fact]
    public async Task Dates_typed_over_a_quick_range_are_searched_as_typed()
    {
        var page = await Get("/?run=1&Range=30d&From=2026-12-18T00:00&To=2026-12-19T00:00&From0=2026-11-21T00:05&To0=2026-12-21T00:05");
        Assert.Contains("2026-12-18 00:00 to 2026-12-19 00:00", page);
        Assert.DoesNotContain("last 30 days", page);
    }

    [Fact]
    public async Task An_export_cut_at_its_limit_says_so_in_its_last_line()
    {
        // 300 sample records match; the limit is 100. Before 1.1.2 the count stopped at 10,000, so a file cut at
        // 50,000 never said it was cut.
        using var small = _factory.WithWebHostBuilder(b => b.UseSetting("AuditSearch:MaxExportRows", "100"));
        var csv = await small.CreateClient().GetStringAsync("/?handler=Export&run=1&Range=7d");
        var lines = csv.TrimStart('﻿').Split("\r\n", StringSplitOptions.RemoveEmptyEntries);
        Assert.Equal(102, lines.Length);                // header, 100 rows, the note
        Assert.Equal("Stopped at 100 rows: more records match. Narrow the search and export again.", lines[^1]);
    }

    [Fact]
    public async Task Another_sites_image_or_export_is_refused_but_a_link_from_mail_still_opens()
    {
        async Task<HttpStatusCode> Send(string url, string site, string mode, string dest)
        {
            var m = new HttpRequestMessage(HttpMethod.Get, url);
            m.Headers.Add("Sec-Fetch-Site", site); m.Headers.Add("Sec-Fetch-Mode", mode); m.Headers.Add("Sec-Fetch-Dest", dest);
            return (await _client.SendAsync(m)).StatusCode;
        }
        Assert.Equal(HttpStatusCode.Forbidden, await Send("/?run=1&Range=7d", "cross-site", "no-cors", "image"));
        Assert.Equal(HttpStatusCode.Forbidden, await Send("/?handler=Export&run=1&Range=7d", "cross-site", "navigate", "document"));
        Assert.Equal(HttpStatusCode.Forbidden, await Send("/?handler=Export&run=1&Range=7d", "same-site", "no-cors", "image"));
        Assert.Equal(HttpStatusCode.OK, await Send("/?run=1&Range=7d", "cross-site", "navigate", "document"));
        Assert.Equal(HttpStatusCode.OK, await Send("/?handler=Export&run=1&Range=7d", "same-origin", "navigate", "document"));
        Assert.Contains("request from another site", await Get("/Admin/Log?Action=Denied"));
    }

    [Theory]
    [InlineData("/?run=1&To=0001-01-01T00:00", "between the years 2000 and 2100")]
    [InlineData("/?To=0001-01-01T00:00", "Start from a common question")]
    [InlineData("/?run=1&Range=7d&Ops%5B0%5D=FileAccessed%2CFileDeleted", "cannot be searched together")]
    public async Task A_crafted_query_string_gets_a_reason_not_a_crash(string url, string expected) =>
        Assert.Contains(expected, await Get(url));

    [Theory]
    [InlineData(100, 101, 100, true)]     // full, and the count found one more
    [InlineData(100, 100, 100, false)]    // exactly the limit matched: the file is whole
    [InlineData(40, 40, 100, false)]      // fewer than the limit
    [InlineData(1000000, 1000001, 1000000, true)]
    public void The_stop_note_is_written_only_when_more_match(int written, int matches, int max, bool expected) =>
        Assert.Equal(expected, AuditSearch.Pages.IndexModel.StoppedAtLimit(new ExportResult(written, matches, DateTime.UtcNow, DateTime.UtcNow), max));

    [Theory]
    [InlineData(50000, 50000)]
    [InlineData(1000000, 1000000)]
    [InlineData(5000000, 1000000)]        // never past the ceiling, whatever the settings file says
    public void The_export_limit_reaches_a_million_and_no_further(int configured, int expected) =>
        Assert.Equal(expected, Math.Clamp(configured, 1, AuditSearch.Pages.IndexModel.MaxExportCeiling));

    [Theory]
    [InlineData(25000, 1000000, 25000)]
    [InlineData(10000, 1000000, 10000)]   // a lower setting is kept
    [InlineData(100000, 1000000, 25000)]  // never past its own ceiling
    [InlineData(0, 1000000, 1)]           // out of range is brought into range, never refused
    [InlineData(-5, 1000000, 1)]
    [InlineData(25000, 5000, 5000)]       // never more than the summary export
    public void The_raw_export_limit_is_25000_at_most(int configured, int maxExport, int expected) =>
        Assert.Equal(expected, AuditSearch.Pages.IndexModel.RawLimit(configured, maxExport));

    [Fact]
    public async Task The_shipped_export_limits_are_a_million_rows_and_25000_with_the_raw_JSON()
    {
        var page = await Get("/?run=1&Range=7d");
        Assert.Contains("(up to 1,000,000 rows; 25,000 with raw JSON)", page);
    }

    [Fact]
    public async Task A_raw_JSON_export_cut_at_its_own_limit_says_so()
    {
        using var small = _factory.WithWebHostBuilder(b => b.UseSetting("AuditSearch:MaxExportRawRows", "100"));
        var csv = await small.CreateClient().GetStringAsync("/?handler=Export&run=1&Range=7d&raw=true");
        var lines = csv.TrimStart('﻿').Split("\r\n", StringSplitOptions.RemoveEmptyEntries);
        Assert.Equal("Stopped at 100 rows: more records match. Narrow the search and export again.", lines[^1]);
        // The summary export of the same search is not cut by it.
        var summary = (await small.CreateClient().GetStringAsync("/?handler=Export&run=1&Range=7d")).TrimStart('﻿').Split("\r\n", StringSplitOptions.RemoveEmptyEntries);
        Assert.DoesNotContain(summary, l => l.StartsWith("Stopped at"));
    }

    [Fact]
    public async Task Every_services_kinds_are_sent_each_tied_to_its_service_for_the_style_sheet()
    {
        // With a workload ticked the other workloads' kinds are still on the page, so ticking another workload
        // shows its kinds at once; the style sheet hides the groups whose number is not a ticked workload's.
        var page = await Get("/?run=1&Range=7d&Source=SharePoint");
        var options = System.Text.RegularExpressions.Regex.Matches(page, @"<input type=""checkbox"" name=""Source"" value=""(\w+)"" data-n=""(\d+)""");
        var groups = System.Text.RegularExpressions.Regex.Matches(page, @"<optgroup label=""[^""]+"" data-n=""(\d+)""");
        Assert.True(options.Count > 1);
        Assert.Equal(options.Select(m => m.Groups[2].Value), groups.Select(m => m.Groups[1].Value));
        Assert.Contains(@"value=""PowerBI|", page);
        var css = await Get("/site.css");
        Assert.True(options.Count <= 30, "The style sheet ties up to 30 services to their kinds.");
        foreach (System.Text.RegularExpressions.Match m in options)
            Assert.Contains($@":not(:has(input[name=""Source""][data-n=""{m.Groups[2].Value}""]:checked)) select[name=""Kind""] optgroup[data-n=""{m.Groups[2].Value}""] {{ display: none; }}", css);
    }

    [Fact]
    public async Task From_and_To_can_be_typed_into_under_any_time_range()
    {
        var css = await Get("/site.css");
        Assert.DoesNotContain("pointer-events: none", css);
        Assert.Contains("Time range becomes \"Custom\"", System.Net.WebUtility.HtmlDecode(await Get("/")));
    }

    [Fact]
    public async Task Refine_by_anything_in_the_record_is_folded_until_a_row_is_used()
    {
        var folded = await Get("/?run=1&Range=7d&Source=SharePoint");
        Assert.Matches(@"<details class=""band refineband"">\s*<summary>Refine by anything in the record</summary>", folded);
        var open = await Get("/?run=1&Range=7d&Source=SharePoint&F%5B0%5D.Field=UserType&F%5B0%5D.Op=is&F%5B0%5D.Value=0");
        Assert.Matches(@"<details class=""band refineband"" open=""open"">", open);
    }

    [Theory]
    [InlineData(null, 0)]
    [InlineData("", 0)]
    [InlineData("0", 0)]
    [InlineData("30", 30)]
    [InlineData("180", 180)]
    [InlineData("181", 0)]       // out of range is read as the retention boundary, as the load reads it
    [InlineData("-5", 0)]
    [InlineData("thirty", 0)]
    public void FirstLoadDays_is_read_as_the_load_reads_it(string? stored, int expected) =>
        Assert.Equal(expected, AuditSearch.Pages.Admin.SourcesModel.ReadFirstLoadDays(stored));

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
        Assert.Contains("Everything in all workloads, last 7 days.", html);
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
        Assert.Contains("choose a workload or a group of activities first", html);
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
        var sources = await Get("/Admin/Sources");
        Assert.Contains("app@sharepoint", sources);
        Assert.Contains("Start a source's first load", sources);
        Assert.Contains("Personal (OneDrive) sites", sources);
        Assert.Contains("handler=PersonalSites", sources);
        var health = await Get("/Admin/Health");
        Assert.Contains("Load pace", health);
        Assert.Contains("1 (one search)", health);                    // a load of over a million records sent as one search is marked
        Assert.Contains("20.0 GB", health);
        Assert.Contains("grows 64 MB at a time, small for its size", health);
        Assert.Contains("Search", await Get("/Admin/Log"));
    }

    [Fact]
    public async Task Background_exports_are_offered_listed_and_refused_from_another_site()
    {
        var results = await Get("/?run=1&Range=7d");
        Assert.Contains("Export in the background", results);
        Assert.Contains("My exports", results);                       // the menu
        var mine = await Get("/Exports");
        Assert.Contains("No exports in the last 7 days", mine);
        var m = new HttpRequestMessage(HttpMethod.Get, "/Exports?handler=Download&id=1");
        m.Headers.Add("Sec-Fetch-Site", "cross-site"); m.Headers.Add("Sec-Fetch-Mode", "navigate"); m.Headers.Add("Sec-Fetch-Dest", "document");
        Assert.Equal(HttpStatusCode.Forbidden, (await _client.SendAsync(m)).StatusCode);   // a download is an export: never from another site
    }

    [Theory]
    [InlineData(100_000, 99_999, false, false)]
    [InlineData(100_000, 100_000, false, true)]
    [InlineData(600_000, 500_001, true, true)]   // more than the count goes to: large
    [InlineData(0, 5_000_000, true, false)]      // 0: the direct download is always offered
    public void A_large_result_is_exported_in_the_background(long limit, long matches, bool capped, bool expected) =>
        Assert.Equal(expected, AuditSearch.Pages.IndexModel.SendToBackground(limit, matches, capped));

    [Theory]
    [InlineData(100_000, 100_000)]
    [InlineData(1, 10_000)]            // never under the page's own 10,000
    [InlineData(0, 10_000)]
    [InlineData(5_000_000, 500_000)]   // never over what the procedure counts to
    public void The_page_counts_far_enough_to_know_a_large_result(long setting, int expected) =>
        Assert.Equal(expected, SearchService.PageCountCap(setting));

    [Fact]
    public async Task A_large_result_offers_the_background_export_and_queues_it()
    {
        using var small = _factory.WithWebHostBuilder(b => b.UseSetting("AuditSearch:BackgroundExportRows", "1"));
        var client = small.CreateClient(new() { AllowAutoRedirect = false });
        var page = await client.GetStringAsync("/?run=1&Range=7d");
        Assert.Contains("Export CSV in the background:", page);
        var forms = System.Text.RegularExpressions.Regex.Matches(page, "<form[^>]*action=\"([^\"]*handler=QueueExport[^\"]*)\"")
                          .Select(m => WebUtility.HtmlDecode(m.Groups[1].Value)).ToList();
        Assert.Equal(2, forms.Count);
        Assert.Single(forms, f => f.Contains("raw=True", StringComparison.OrdinalIgnoreCase));
        Assert.DoesNotContain("handler=Export", page);                 // the direct links are not offered beside it
        var token = System.Text.RegularExpressions.Regex.Match(page, "name=\"__RequestVerificationToken\" type=\"hidden\" value=\"([^\"]+)\"").Groups[1].Value;
        var posted = await client.PostAsync(forms.Single(f => f.Contains("raw=True", StringComparison.OrdinalIgnoreCase)),
            new FormUrlEncodedContent([new KeyValuePair<string, string>("__RequestVerificationToken", token)]));
        Assert.Equal(HttpStatusCode.Redirect, posted.StatusCode);
        Assert.Contains("/Exports", posted.Headers.Location!.ToString());
        // The default leaves an ordinary result its direct links.
        var usual = await _factory.CreateClient().GetStringAsync("/?run=1&Range=7d");
        Assert.Contains("handler=Export", usual);
        Assert.DoesNotContain("Export CSV in the background:", usual);
    }

    [Fact]
    public void Health_marks_a_big_load_sent_as_one_search_and_a_small_growth_step()
    {
        var t = DateTime.UtcNow;
        Assert.True(new LoadPaceRow(1, "SharePoint", t, 1_000_001, 24m, 120, 1).OneSearch);
        Assert.False(new LoadPaceRow(1, "SharePoint", t, 1_000_000, 24m, 120, 1).OneSearch);
        Assert.False(new LoadPaceRow(1, "SharePoint", t, 9_000_000, 24m, 120, 12).OneSearch);
        var l = new LoadPaceRow(1, "SharePoint", t, 2_400_000, 24m, 120, 3);
        Assert.Equal(100_000, l.RecordsPerDataHour);
        Assert.Equal(1_200_000, l.RecordsPerRunHour);
        Assert.Equal(0, new LoadPaceRow(1, "PowerBI", t, 0, 0m, 0, 0).RecordsPerDataHour);
        Assert.Null(new DatabaseFileRow("d", "ROWS", 648, 600, 64, 0).GrowthWarning);                // small file: any step will do
        Assert.Contains("set 1024 MB", new DatabaseFileRow("d", "ROWS", 1_048_576, 900_000, 64, 0).GrowthWarning);
        Assert.Contains("fixed step (512 MB)", new DatabaseFileRow("l", "LOG", 20_480, 100, 0, 10).GrowthWarning);
        Assert.Null(new DatabaseFileRow("d", "ROWS", 1_048_576, 900_000, 1024, 0).GrowthWarning);
        Assert.Contains("does not grow", new DatabaseFileRow("d", "ROWS", 100, 50, 0, 0).GrowthWarning);
        Assert.Equal("648 MB", Plain.Megabytes(648));
        Assert.Equal("1.09 TB", Plain.Megabytes(1_142_947));
    }

    [Fact]
    public void The_sites_database_role_may_save_over_a_saved_search_and_keep_its_form_keys()
    {
        // Saving a search is a MERGE, which needs UPDATE even for a new name: without it every Save failed (500).
        var sql = File.ReadAllText(Path.Combine(Repo(), "sql", "Create-AuditSearchAppSchema.sql"));
        Assert.Contains("GRANT SELECT, INSERT, UPDATE, DELETE ON app.SavedSearch TO AuditSearchWebApp;", sql);
        Assert.Contains("GRANT SELECT, INSERT ON app.DataProtectionKey TO AuditSearchWebApp;", sql);
        Assert.Contains("GRANT SELECT, INSERT, UPDATE, DELETE ON app.ExportJob TO AuditSearchWebApp;", sql);
        // Every statement that touches a person's job names them; every one the worker sends names its claim.
        var jobs = File.ReadAllText(Path.Combine(Repo(), "web", "AuditSearch", "Infrastructure", "ExportJobs.cs"));
        Assert.Equal(5, System.Text.RegularExpressions.Regex.Matches(jobs, @"OwnerSid = @sid").Count);
        Assert.Equal(3, System.Text.RegularExpressions.Regex.Matches(jobs, @"AND ClaimToken = @token").Count);
    }

    static string Repo()
    {
        var dir = AppContext.BaseDirectory;
        while (dir is not null && !File.Exists(Path.Combine(dir, "sql", "Create-AuditSearchAppSchema.sql"))) dir = Path.GetDirectoryName(dir);
        return dir ?? throw new InvalidOperationException("Run the tests from inside the repository.");
    }

    [Fact]
    public void The_catalog_cache_drops_a_catalog_read_while_a_change_was_made()
    {
        var cache = new CatalogCache();
        var now = DateTime.UtcNow;
        var v = cache.Version;
        cache.Invalidate();                                  // a change lands while the catalog is read
        cache.Put(Catalog.Empty, v, now);
        Assert.Null(cache.Get(now));
        cache.Put(Catalog.Empty, cache.Version, now);
        Assert.NotNull(cache.Get(now));
        Assert.Null(cache.Get(now + CatalogCache.Life));     // a minute at most
    }
}
