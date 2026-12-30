using System.Net;
using System.Text.Json;
using System.Text.RegularExpressions;
using AuditSearch.Infrastructure;
using AuditSearch.Preview;
using Microsoft.AspNetCore.Hosting;
using Microsoft.AspNetCore.TestHost;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.Options;
using Xunit;

namespace AuditSearch.Tests;

/// <summary>
/// Several workloads and users in one search, record types, the keyword that runs only in the background, an
/// environment said by its address, dates filled in again when the form was left open, and an export too big for
/// a page sent to the background by the site: on the real pages, against the preview's sample records.
/// </summary>
public class SearchFiltersTests(PreviewFactory factory) : IClassFixture<PreviewFactory>
{
    readonly HttpClient _client = factory.CreateClient(new() { AllowAutoRedirect = false });

    async Task<string> Get(string url, HttpClient? client = null)
    {
        var r = await (client ?? _client).GetAsync(url);
        var body = WebUtility.HtmlDecode(await r.Content.ReadAsStringAsync());
        Assert.True(r.StatusCode == HttpStatusCode.OK, $"{url}: {(int)r.StatusCode} {Regex.Match(body, @"[A-Za-z.]*Exception: [^<\n]{0,300}").Value}");
        return body;
    }

    static int Found(string page) => int.Parse(Regex.Match(page, @"<strong>(\d+) record").Groups[1].Value);
    static int Rows(string csv) => csv.Split("\r\n", StringSplitOptions.RemoveEmptyEntries).Length - 1;
    static List<string> Ticked(string page, string name) =>
        Regex.Matches(page, $@"<input type=""checkbox"" name=""{name}"" value=""([^""]*)""[^>]*checked=""checked""").Select(m => m.Groups[1].Value).ToList();

    // ---- several workloads ---------------------------------------------------

    [Fact]
    public async Task Several_workloads_are_ticked_and_searched_together()
    {
        var sp = Found(await Get("/?run=1&Range=7d&Source=SharePoint"));
        var bi = Found(await Get("/?run=1&Range=7d&Source=PowerBI"));
        Assert.True(sp > 0 && bi > 0);
        // As the form sends its ticked boxes: one value each.
        var page = await Get("/?run=1&Range=7d&Source=SharePoint&Source=PowerBI");
        Assert.Equal(sp + bi, Found(page));
        Assert.Contains("Everything in SharePoint or Power BI, last 7 days.", page);
        Assert.Equal(["SharePoint", "PowerBI"], Ticked(page, "Source"));
        // Paging, export and saved searches carry them in one value, which finds the same.
        Assert.Contains("Source=SharePoint%2CPowerBI", page);
        Assert.Equal(sp + bi, Found(await Get("/?run=1&Range=7d&Source=SharePoint,PowerBI")));
        Assert.Equal(sp + bi, Rows(await Get("/?handler=Export&run=1&Range=7d&Source=SharePoint,PowerBI")));
        // Each has its own chip, and the log names both.
        Assert.Matches(@"title=""Remove this filter"" href=""/\?run=1&Range=7d&Source=PowerBI"">SharePoint ", page);
        Assert.Contains("<b>Workload</b> SharePoint, PowerBI", await Get("/Admin/Log?Action=Search"));
    }

    [Fact]
    public async Task One_workload_in_an_older_link_is_searched_as_before()
    {
        var page = await Get("/?run=1&Range=7d&Source=SharePoint");
        Assert.Contains("Everything in SharePoint, last 7 days.", page);
        Assert.Equal(["SharePoint"], Ticked(page, "Source"));
        Assert.Empty(Ticked(await Get("/?run=1&Range=7d"), "Source"));   // none ticked: all workloads
    }

    [Fact]
    public async Task A_refine_row_needs_one_workload_and_an_unknown_one_is_refused()
    {
        Assert.Contains("tick one workload only", await Get("/?run=1&Range=7d&Source=SharePoint,PowerBI&F%5B0%5D.Field=SiteUrl&F%5B0%5D.Op=is&F%5B0%5D.Value=x"));
        Assert.Contains("One of those workloads is not one of the workloads collected.", await Get("/?run=1&Range=7d&Source=SharePoint,Nowhere"));
        Assert.Contains("That workload is not one of the workloads collected.", await Get("/?run=1&Range=7d&Source=Nowhere"));
    }

    [Fact]
    public async Task A_group_of_activities_with_several_workloads_finds_that_group_in_each()
    {
        // "Sharing and access" is a group of SharePoint and of Power BI.
        var sp = Found(await Get("/?run=1&Range=7d&Kind=" + Uri.EscapeDataString("SharePoint|Sharing and access")));
        var bi = Found(await Get("/?run=1&Range=7d&Kind=" + Uri.EscapeDataString("PowerBI|Sharing and access")));
        Assert.True(sp > 0 && bi > 0);
        var both = await Get("/?run=1&Range=7d&Source=SharePoint&Source=PowerBI&Kind=" + Uri.EscapeDataString("SharePoint|Sharing and access"));
        Assert.Equal(sp + bi, Found(both));
        Assert.Contains("Any activity in the group “Sharing and access” in SharePoint or Power BI", both);
        // A group left over from a workload no longer ticked is dropped, as it was for one workload.
        Assert.Contains("Everything in Power BI,", await Get("/?run=1&Range=7d&Source=PowerBI&Kind=" + Uri.EscapeDataString("SharePoint|Sharing and access")));
    }

    [Theory]
    [InlineData("SharePoint", null, "SharePoint")]
    [InlineData("SharePoint,PowerBI", null, "SharePoint,PowerBI")]
    [InlineData(" SharePoint , PowerBI,SharePoint,", null, "SharePoint,PowerBI")]
    [InlineData(null, "PowerBI|Exports", "PowerBI")]                    // a group brings its workload when none is ticked
    [InlineData("SharePoint,PowerBI", "PowerBI|Exports", "SharePoint,PowerBI")]
    [InlineData(null, null, "")]
    public void Workloads_are_read_from_one_value_or_several(string? source, string? kind, string expected)
    {
        var q = new SearchCriteria { Source = source, Kind = kind }.Normalized();
        Assert.Equal(expected, string.Join(',', q.AllSources()));
        Assert.Equal(q.Sources.Count == 1 ? q.Sources[0] : null, q.Source);
        Assert.Equal(expected.Length == 0 ? null : expected, q.RouteValues().GetValueOrDefault("Source"));
        // The background queue keeps the search as JSON: it comes back the same.
        var back = JsonSerializer.Deserialize<SearchCriteria>(JsonSerializer.Serialize(q, ExportJobs.Json), ExportJobs.Json)!.Normalized();
        Assert.Equal(q.AllSources(), back.AllSources());
        Assert.Equal(q.Kind, back.Kind);
    }

    // ---- several users ------------------------------------------------------

    [Fact]
    public async Task Several_users_are_searched_together_and_each_can_be_removed()
    {
        var a = Found(await Get("/?run=1&Range=7d&User=avery@contoso.com"));
        var b = Found(await Get("/?run=1&Range=7d&User=blake@contoso.com"));
        var page = await Get("/?run=1&Range=7d&User=" + Uri.EscapeDataString("avery@contoso.com; Blake@contoso.com, avery@contoso.com"));
        Assert.Equal(a + b, Found(page));
        Assert.Contains("by avery@contoso.com or Blake@contoso.com.", page);
        Assert.Contains(@"name=""User"" value=""avery@contoso.com, Blake@contoso.com""", page);
        Assert.Matches(@"User=Blake(@|%40)contoso.com"">User: avery@contoso.com ", page);   // the chip that removes avery leaves blake
        Assert.Equal(a + b, Rows(await Get("/?handler=Export&run=1&Range=7d&User=avery@contoso.com,blake@contoso.com")));
        Assert.Contains("<b>User</b> avery@contoso.com, Blake@contoso.com", await Get("/Admin/Log?Action=Search"));
    }

    [Fact]
    public async Task A_user_name_ending_in_a_star_is_searched_alone()
    {
        Assert.True(Found(await Get("/?run=1&Range=7d&User=av*")) > 0);
        Assert.Contains("A user name ending in * is searched on its own", await Get("/?run=1&Range=7d&User=av*,blake@contoso.com"));
        var many = string.Join(",", Enumerable.Range(0, SearchCriteria.MaxUsers + 1).Select(i => $"u{i}@contoso.com"));
        Assert.Contains($"Search for at most {SearchCriteria.MaxUsers} users at once.", await Get("/?run=1&Range=7d&User=" + Uri.EscapeDataString(many)));
    }

    [Theory]
    [InlineData("Smith, Ann (Contoso)")]
    [InlineData("i:0#.f|membership;ann@contoso.com")]
    [InlineData("svc-report*")]
    public async Task Only_this_user_finds_a_name_the_Users_box_cannot_hold(string name)
    {
        using var f = new PreviewFactory();
        var records = f.Services.GetRequiredService<PreviewData>().Records;
        var mine = records.Where(r => r.CreatedUtc > DateTime.UtcNow.AddDays(-6)).OrderByDescending(r => r.CreatedUtc).Take(3).ToList();
        foreach (var r in mine) r.UserId = name;
        var client = f.CreateClient();
        var page = await (await client.GetAsync("/?run=1&Range=7d")).Content.ReadAsStringAsync();
        var link = Regex.Match(page, @"title=""Only this user"" href=""([^""]*UserIs=[^""]*)""").Groups[1].Value;
        Assert.NotEqual("", link);
        var only = await Get(WebUtility.HtmlDecode(link), client);
        Assert.Equal(3, Found(only));
        Assert.Contains($"by {name}.", only);
        Assert.Contains($"User: {name} ", only);
        // The form keeps it, whole, and the Users box stays empty: sent again as typed text it would be split.
        Assert.DoesNotMatch("name=.User. value=", only);
        Assert.Contains($@"name=""UserIs"" value=""{name}""", only);
        // The export and a saved search carry it, and so does the background queue, which keeps the search as JSON.
        Assert.Equal(3, Rows(await Get("/?handler=Export&run=1&Range=7d&UserIs=" + Uri.EscapeDataString(name), client)));
        var q = new SearchCriteria { UserIs = name, Range = "7d" }.Normalized();
        Assert.Equal(name, q.RouteValues()["UserIs"]);
        var back = JsonSerializer.Deserialize<SearchCriteria>(JsonSerializer.Serialize(q, ExportJobs.Json), ExportJobs.Json)!.Normalized();
        Assert.Equal([name], back.Users());
        Assert.False(back.MixesUserStart());
        Assert.Equal($"\"{name}\"", JsonDocument.Parse(q.Describe(DateTime.UtcNow, DateTime.UtcNow)).RootElement.GetProperty("user").GetString());
        // The procedure is given it as a whole name, which no * makes the start of others.
        var args = new SearchService(null!, Options.Create(new AppOptions())).Args(q, DateTime.UtcNow.AddDays(-7), DateTime.UtcNow, 1, 50, false, false);
        Assert.Equal([name], JsonSerializer.Deserialize<List<string>>(args.Get<string>("UserIds"))!);
        Assert.Null(args.Get<string?>("UserId"));
    }

    [Fact]
    public void An_exact_user_joins_those_typed_and_an_ordinary_name_keeps_to_the_Users_box()
    {
        var q = new SearchCriteria();
        q.OnlyUser("ann@contoso.com");
        Assert.Equal("ann@contoso.com", q.User);
        Assert.Null(q.UserIs);
        q = new SearchCriteria { User = "ben@contoso.com", UserIs = "Smith, Ann" }.Normalized();
        Assert.Equal(["ben@contoso.com", "Smith, Ann"], q.Users());
        q.RemoveUser("Smith, Ann");
        Assert.Equal(["ben@contoso.com"], q.Users());
        Assert.True(new SearchCriteria { User = "ben*", UserIs = "Smith, Ann" }.MixesUserStart());
        Assert.False(new SearchCriteria { User = "ben*" }.MixesUserStart());
        // A typed name that ends in * is still the start of names, as before.
        var args = new SearchService(null!, Options.Create(new AppOptions())).Args(new SearchCriteria { User = "ben*" }, DateTime.UtcNow.AddDays(-7), DateTime.UtcNow, 1, 50, false, false);
        Assert.Equal("ben*", args.Get<string>("UserId"));
        Assert.DoesNotContain("UserIds", args.ParameterNames);
    }

    // ---- record types -------------------------------------------------------

    [Fact]
    public async Task Record_types_held_are_offered_and_filter_the_search_and_its_export()
    {
        var all = await Get("/?run=1&Range=7d");
        // Each type is listed with the number of the workload that holds it, for the style sheet.
        Assert.Matches(@"<label class=""check rt"" data-w=""1""><input type=""checkbox"" name=""RecordTypes"" value=""SharePointFileOperation"" /> SharePointFileOperation", all);
        Assert.Contains(@"name=""RecordTypes"" value=""PowerBIAudit""", all);
        var sp = Found(await Get("/?run=1&Range=7d&Source=SharePoint"));
        var bi = Found(await Get("/?run=1&Range=7d&Source=PowerBI"));
        var one = await Get("/?run=1&Range=7d&RecordTypes=SharePointFileOperation");
        Assert.Equal(sp, Found(one));
        Assert.Contains("Everything in all workloads, last 7 days, of record type SharePointFileOperation.", one);
        Assert.Contains("Record type: SharePointFileOperation", one);
        Assert.Equal(["SharePointFileOperation"], Ticked(one, "RecordTypes"));
        // Ticked boxes arrive one value each; links carry them in one.
        var two = await Get("/?run=1&Range=7d&RecordTypes=SharePointFileOperation&RecordTypes=powerbiaudit");
        Assert.Equal(sp + bi, Found(two));
        Assert.Contains("RecordTypes=SharePointFileOperation%2Cpowerbiaudit", two);
        Assert.Equal(sp + bi, Rows(await Get("/?handler=Export&run=1&Range=7d&RecordTypes=SharePointFileOperation,PowerBIAudit")));
        Assert.Equal(0, Found(await Get("/?run=1&Range=7d&Source=PowerBI&RecordTypes=SharePointFileOperation")));   // both must hold
        Assert.Contains("<b>Record types</b> SharePointFileOperation; powerbiaudit", await Get("/Admin/Log?Action=Search"));
        // A type no workload holds, from an older link, is still shown ticked.
        Assert.Equal(["NoSuchType"], Ticked(await Get("/?run=1&Range=7d&RecordTypes=NoSuchType"), "RecordTypes"));
    }

    [Fact]
    public async Task The_style_sheet_lists_the_record_types_of_the_workloads_ticked()
    {
        var css = await Get("/site.css");
        Assert.Contains(@".filters:has(input[name=""Source""]:checked) label.rt:not(:has(input:checked)) { display: none; }", css);
        for (var n = 1; n <= AuditSearch.Pages.IndexModel.StyledWorkloads; n++)
            Assert.Contains($@".filters:has(input[name=""Source""][data-n=""{n}""]:checked) label.rt[data-w~=""{n}""] {{ display: flex; }}", css);
        Assert.DoesNotContain("<script", await Get("/?run=1&Range=7d"));
    }

    // ---- keyword ------------------------------------------------------------

    [Fact]
    public async Task A_keyword_search_is_not_run_on_the_page_and_offers_the_background()
    {
        var page = await Get("/?run=1&Range=7d&Keyword=salaries");
        Assert.Contains("This search was not run here.", page);
        Assert.Contains("with “salaries” anywhere in the record", page);
        Assert.DoesNotContain("class=\"results\"", page);
        Assert.DoesNotContain(" record</strong>", page);
        Assert.DoesNotContain(" records</strong>", page);
        var forms = Regex.Matches(page, "<form[^>]*action=\"([^\"]*handler=QueueExport[^\"]*)\"").Select(m => WebUtility.HtmlDecode(m.Groups[1].Value)).ToList();
        Assert.Equal(2, forms.Count);
        Assert.All(forms, f => Assert.Contains("Keyword=salaries", f));
        // "Run it here anyway" does not exist for a keyword, and wait=true does not run it either.
        Assert.Contains("This search was not run here.", await Get("/?run=1&Range=7d&Keyword=salaries&wait=true"));
        Assert.Contains(@"name=""Keyword"" value=""salaries""", page);
        Assert.Contains("Keyword: salaries", page);
    }

    [Fact]
    public async Task A_keyword_needs_three_characters_and_a_bounded_time_range()
    {
        Assert.Contains("Give a keyword of at least 3 characters", await Get("/?run=1&Range=7d&Keyword=ab"));
        Assert.Contains("the time range may be at most 31 days", await Get("/?run=1&Range=90d&Keyword=salaries"));
        Assert.DoesNotContain("the time range may be at most", await Get("/?run=1&Range=30d&Keyword=salaries"));
        using var week = factory.WithWebHostBuilder(b => b.UseSetting("AuditSearch:KeywordSearchMaxDays", "7"));
        Assert.Contains("the time range may be at most 7 days", await Get("/?run=1&Range=30d&Keyword=salaries", week.CreateClient()));
        // A quick range as long as the limit is inside it, though its ends are rounded outward by some minutes...
        Assert.DoesNotContain("the time range may be at most", await Get("/?run=1&Range=7d&Keyword=salaries", week.CreateClient()));
        // ...and dates typed are held to it exactly.
        var typed = DateTime.UtcNow.Date.AddDays(-9);
        Assert.DoesNotContain("the time range may be at most", await Get("/?run=1&Keyword=salaries" + Sent(typed, typed.AddDays(7)), week.CreateClient()));
        Assert.Contains("the time range may be at most 7 days", await Get("/?run=1&Keyword=salaries" + Sent(typed, typed.AddDays(7).AddMinutes(5)), week.CreateClient()));
        // The limit holds for the background queue too: nothing is queued.
        var page = await Get("/?run=1&Range=7d&Keyword=salaries");
        var token = Regex.Match(page, "name=\"__RequestVerificationToken\" type=\"hidden\" value=\"([^\"]+)\"").Groups[1].Value;
        var posted = await _client.PostAsync("/?handler=QueueExport&run=1&Range=90d&Keyword=salaries", new FormUrlEncodedContent([new KeyValuePair<string, string>("__RequestVerificationToken", token)]));
        Assert.Equal(HttpStatusCode.OK, posted.StatusCode);
        Assert.Contains("the time range may be at most 31 days", WebUtility.HtmlDecode(await posted.Content.ReadAsStringAsync()));
    }

    [Fact]
    public async Task A_keyword_export_asked_for_on_the_page_is_queued_and_logged()
    {
        var client = factory.CreateClient();   // follows the redirect and keeps the message
        var r = await client.GetAsync("/?handler=Export&run=1&Range=7d&Keyword=salaries");
        Assert.Equal("/Exports", r.RequestMessage!.RequestUri!.AbsolutePath);
        var body = WebUtility.HtmlDecode(await r.Content.ReadAsStringAsync());
        Assert.Contains("A keyword search reads the whole of every record, so it is not run while a page waits. It was queued as export", body);
        var log = await Get("/Admin/Log?Action=Export");
        Assert.Contains("\"keyword\":\"salaries\"", log);
        Assert.Contains("sent to the background by the site", log);
    }

    [Fact]
    public async Task The_search_itself_refuses_a_keyword_for_a_page_and_finds_it_for_an_export()
    {
        using var scope = factory.Services.CreateScope();
        var search = scope.ServiceProvider.GetRequiredService<SearchService>();
        var q = new SearchCriteria { Keyword = " *Salaries* " }.Normalized();
        Assert.Equal("Salaries", q.Keyword);
        var now = DateTime.UtcNow;
        await Assert.ThrowsAsync<SearchRefusedException>(() => search.SearchAsync(q, now.AddDays(-7), now, 1, 50, includeRaw: false));
        var found = new List<AuditRow>();
        var result = await search.ExportAsync(q, now.AddDays(-7), now, 1000, includeRaw: true, row => { found.Add(row); return Task.CompletedTask; });
        Assert.True(result.Written > 0);
        Assert.All(found, r => Assert.Contains("salaries", r.AuditData, StringComparison.OrdinalIgnoreCase));
        var all = new List<AuditRow>();
        await search.ExportAsync(new SearchCriteria(), now.AddDays(-7), now, 1000, includeRaw: true, row => { all.Add(row); return Task.CompletedTask; });
        Assert.Equal(all.Count(r => r.AuditData!.Contains("salaries", StringComparison.OrdinalIgnoreCase)), found.Count);
    }

    [Theory]
    [InlineData(@"CONTOSO\ann", @"CONTOSO\\ann")]          // a record's JSON writes one backslash as two
    [InlineData("say \"hi\"", "say \\\"hi\\\"")]
    [InlineData("Budget 2027", "Budget 2027")]
    public void A_keyword_is_looked_for_as_the_records_JSON_writes_it(string typed, string sent)
    {
        var q = new SearchCriteria { Keyword = typed }.Normalized();
        Assert.Equal(sent, q.KeywordText());
        var back = JsonSerializer.Deserialize<SearchCriteria>(JsonSerializer.Serialize(q, ExportJobs.Json), ExportJobs.Json)!.Normalized();
        Assert.Equal(typed, back.Keyword);
        Assert.Equal(typed, q.RouteValues()["Keyword"]);
        Assert.Contains("\"keyword\":", q.Describe(DateTime.UtcNow, DateTime.UtcNow));
    }

    // ---- an environment by its address --------------------------------------

    [Fact]
    public async Task A_result_says_a_Dataverse_environment_by_its_address_and_the_export_keeps_its_name()
    {
        var page = await Get("/?run=1&Range=7d&Source=Dataverse");
        Assert.Matches(@"changed a account record in contoso(-test)?\.crm\.dynamics\.com<", page);
        Assert.DoesNotContain("record in unqcontoso", page);
        // "Narrow to" says the address too, and still narrows by the name the records are indexed by.
        Assert.Matches(@"<a title=""unqcontoso(test)?"" href=""[^""]*Location=unqcontoso(test)?"">contoso(-test)?\.crm\.dynamics\.com</a>", page);
        var id = Regex.Match(page, @"/Record\?id=([0-9a-f-]+)").Groups[1].Value;
        var record = await Get("/Record?id=" + id);
        Assert.Matches(@"<dd class="""">https://contoso(-test)?\.crm\.dynamics\.com \(unqcontoso(test)?\)</dd>", record);
        // The export's columns are unchanged: Location and Summary hold the name the records hold.
        var csv = await Get("/?handler=Export&run=1&Range=7d&Source=Dataverse");
        Assert.Contains("record in unqcontoso", csv);
        Assert.DoesNotContain("record in contoso", csv);
    }

    [Theory]
    [InlineData("{\"InstanceUrl\":\"https://contoso.crm.dynamics.com/\"}", "https://contoso.crm.dynamics.com")]
    [InlineData("{\"Operation\":\"Update\"}", null)]
    [InlineData("{\"Note\":\"the \\\"InstanceUrl\\\" is missing\"}", null)]
    [InlineData("{\"InstanceUrl\":\"not an address\"}", null)]
    [InlineData("{\"InstanceUrl\":", null)]
    [InlineData(null, null)]
    public void An_environment_address_is_read_from_the_records_JSON(string? json, string? expected) =>
        Assert.Equal(expected, Plain.EnvironmentAddress(json));

    // ---- dates filled in again ----------------------------------------------

    static string Stamp(DateTime d) => d.ToString("yyyy-MM-ddTHH:mm", System.Globalization.CultureInfo.InvariantCulture);
    static string Sent(DateTime from, DateTime to) =>
        $"&FromDay={from:yyyy-MM-dd}&FromTime={Uri.EscapeDataString(from.ToString("HH:mm"))}&ToDay={to:yyyy-MM-dd}&ToTime={Uri.EscapeDataString(to.ToString("HH:mm"))}";

    [Fact]
    public async Task Dates_the_form_filled_in_and_nobody_changed_are_moved_to_now_and_the_page_says_so()
    {
        Assert.Contains(@"<input type=""hidden"" name=""Auto"" value=""1"" />", await Get("/"));
        // The form was opened three hours ago: it still holds the 24 hours up to then.
        var to = SearchCriteria.StepUp(DateTime.UtcNow.AddHours(-3));
        var from = to.AddHours(-24);
        var page = await Get($"/?run=1&Range=custom{Sent(from, to)}&From0={Stamp(from)}&To0={Stamp(to)}&Auto=1");
        Assert.Contains($"The Start and End were still the ones filled in when the form was opened ({from:yyyy-MM-dd HH:mm} to {to:yyyy-MM-dd HH:mm}), so they were moved to the 24 hours up to now.", page);
        var now = SearchCriteria.StepUp(DateTime.UtcNow);
        var ran = Regex.Match(page, @"UTC (\d{4}-\d\d-\d\d \d\d:\d\d) to (\d{4}-\d\d-\d\d \d\d:\d\d)\.");
        Assert.InRange((now - DateTime.Parse(ran.Groups[2].Value)).TotalMinutes, 0, 5);
        Assert.InRange((DateTime.Parse(ran.Groups[2].Value) - DateTime.Parse(ran.Groups[1].Value)).TotalMinutes, 24 * 60, 24 * 60 + 5);
        // The links of the result hold the dates searched, so paging and the export do not move.
        Assert.Contains("To=" + Uri.EscapeDataString(DateTime.Parse(ran.Groups[2].Value).ToString("yyyy-MM-ddTHH:mm")), page);
    }

    [Fact]
    public async Task Dates_a_person_set_are_never_moved()
    {
        var to = SearchCriteria.StepUp(DateTime.UtcNow.AddHours(-3));
        var from = to.AddHours(-24);
        var shown = $"&From0={Stamp(from)}&To0={Stamp(to)}&Auto=1";
        // One time changed by five minutes: both dates are searched as the form held them.
        var changed = await Get($"/?run=1&Range=custom{Sent(from.AddMinutes(5), to)}{shown}");
        Assert.Contains($"{from.AddMinutes(5):yyyy-MM-dd HH:mm} to {to:yyyy-MM-dd HH:mm}", changed);
        Assert.DoesNotContain("were moved", changed);
        Assert.DoesNotContain(@"name=""Auto""", changed);
        // Dates of a search that was run (no Auto) stay, changed or not; so do those of a link.
        var kept = await Get($"/?run=1&Range=custom{Sent(from, to)}&From0={Stamp(from)}&To0={Stamp(to)}");
        Assert.Contains($"{from:yyyy-MM-dd HH:mm} to {to:yyyy-MM-dd HH:mm}", kept);
        Assert.DoesNotContain("were moved", kept);
        var link = await Get($"/?run=1&From={Stamp(from)}&To={Stamp(to)}&Auto=1");
        Assert.Contains($"{from:yyyy-MM-dd HH:mm} to {to:yyyy-MM-dd HH:mm}", link);
        Assert.DoesNotContain("were moved", link);
        // A form sent at once holds the dates it would be given anyway: nothing to say.
        var fresh = await Get("/");
        string Box(string name) => Regex.Match(fresh, $@"name=""{name}"" value=""([^""]*)""").Groups[1].Value;
        string Time(string name) => Regex.Match(Regex.Match(fresh, $@"<select name=""{name}""[\s\S]*?</select>").Value, @"<option value=""([^""]*)"" selected").Groups[1].Value;
        var atOnce = await Get($"/?run=1&Range=custom&FromDay={Box("FromDay")}&FromTime={Uri.EscapeDataString(Time("FromTime"))}&ToDay={Box("ToDay")}&ToTime={Uri.EscapeDataString(Time("ToTime"))}&From0={Box("From0")}&To0={Box("To0")}&Auto=1");
        Assert.DoesNotContain("were moved", atOnce);
    }

    [Fact]
    public void Only_untouched_dates_with_the_mark_are_filled_in_again()
    {
        var from = new DateTime(2026, 12, 1, 9, 0, 0);
        var to = from.AddHours(24);
        SearchCriteria Q(string? auto, string? range, DateTime f, DateTime t) =>
            new SearchCriteria { Auto = auto, Range = range, FromDay = f.Date, FromTime = f.ToString("HH:mm"), ToDay = t.Date, ToTime = t.ToString("HH:mm"), From0 = from, To0 = to }.Normalized();
        var moved = Q("1", "custom", from, to);
        Assert.Null(moved.From);
        Assert.Null(moved.To);
        Assert.Equal((from, to), moved.DatesWere);
        Assert.Equal(from, Q(null, "custom", from, to).From);                  // no mark: a search's own dates
        Assert.Equal(from.AddMinutes(5), Q("1", "custom", from.AddMinutes(5), to).From);
        Assert.Equal(to.AddDays(1), Q("1", "custom", from, to.AddDays(1)).To);
        Assert.Equal("7d", Q("1", "7d", from, to).Range);                      // a quick range ends now already
        Assert.NotNull(Q("1", "7d", from, to).From);
        Assert.Null(Q("1", "custom", from, to).Normalized().DatesWere);        // not carried into the background queue
        Assert.DoesNotContain("DatesWere", JsonSerializer.Serialize(moved, ExportJobs.Json));
    }

    // ---- an export too big for a page ---------------------------------------

    [Fact]
    public async Task An_export_of_too_many_rows_asked_for_on_the_page_is_queued_and_says_so()
    {
        using var small = factory.WithWebHostBuilder(b => b.UseSetting("AuditSearch:BackgroundExportRows", "100"));
        var r = await small.CreateClient(new() { AllowAutoRedirect = false }).GetAsync("/?handler=Export&run=1&Range=7d");   // 300 sample records match
        Assert.Equal(HttpStatusCode.Redirect, r.StatusCode);
        Assert.EndsWith("/Exports", r.Headers.Location!.ToString());
        var client = small.CreateClient();
        var body = WebUtility.HtmlDecode(await (await client.GetAsync("/?handler=Export&run=1&Range=7d&raw=true")).Content.ReadAsStringAsync());
        Assert.Contains("This export holds 100 rows or more, too many to write while a page waits. It was queued as export", body);
        var log = await Get("/Admin/Log?Action=Export", client);
        Assert.Contains("+raw (background) (sent to the background by the site)", log);
        // Under the number it is written at once, as before; and 0 keeps the direct download for every size.
        Assert.Equal(HttpStatusCode.OK, (await small.CreateClient(new() { AllowAutoRedirect = false }).GetAsync("/?handler=Export&run=1&Range=7d&Source=Dataverse")).StatusCode);
        using var never = factory.WithWebHostBuilder(b => b.UseSetting("AuditSearch:BackgroundExportRows", "0"));
        Assert.Equal(300, Rows(await Get("/?handler=Export&run=1&Range=7d", never.CreateClient())));
    }

    /// <summary>A search whose export runs into the page's time limit.</summary>
    sealed class SlowExport(Db db, IOptions<AppOptions> options) : SearchService(db, options)
    {
        public override Task<ExportResult> ExportAsync(SearchCriteria criteria, DateTime fromUtc, DateTime toUtc, int maxRows, bool includeRaw, Func<AuditRow, Task> write, int? timeoutSeconds = null) =>
            throw new SearchTimeoutException(300);
    }

    [Fact]
    public async Task An_export_that_runs_into_the_pages_time_limit_is_queued_and_says_so()
    {
        using var slow = factory.WithWebHostBuilder(b => b.ConfigureTestServices(s => s.AddScoped<SearchService, SlowExport>()));
        var client = slow.CreateClient();
        var r = await client.GetAsync("/?handler=Export&run=1&Range=7d");
        Assert.Equal("/Exports", r.RequestMessage!.RequestUri!.AbsolutePath);
        Assert.Contains("The export took longer than a page waits and was stopped. It was queued as export", WebUtility.HtmlDecode(await r.Content.ReadAsStringAsync()));
    }
}
