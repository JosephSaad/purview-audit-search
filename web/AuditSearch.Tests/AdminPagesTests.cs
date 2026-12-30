using System.Net;
using System.Text.RegularExpressions;
using AuditSearch.Infrastructure;
using AuditSearch.Pages.Admin;
using AuditSearch.Preview;
using Microsoft.Extensions.DependencyInjection;
using Xunit;

namespace AuditSearch.Tests;

/// <summary>How a purge stands, the load's time left, the settings' limits and the intake rules: the rules behind the Admin pages, without a site.</summary>
public class AdminRulesTests
{
    static readonly DateTime Now = new(2027, 3, 1, 12, 0, 0, DateTimeKind.Utc);

    static PurgeRow Purge(int id, string? outcome = null, DateTime? ended = null, bool whatIf = false, string? phase = "Records", int? session = 60, DateTime? started = null) =>
        new(id, started ?? Now.AddHours(-1), ended, Now.AddDays(-180), 180, whatIf, 10, phase, null, 0, 5, 0, Now.AddMinutes(-1), outcome, null, session);

    [Fact]
    public void A_purge_with_no_end_is_running_only_when_it_is_the_newest_and_a_purge_holds_the_lock()
    {
        var newest = Purge(9);
        var older = Purge(8);
        var board = new PurgeBoard([newest, older], Running: true, StopRequested: false);
        Assert.Same(newest, board.Current);
        Assert.Equal(PurgeState.Running, board.StateOf(newest, Now));
        Assert.Equal(PurgeState.EndedUnmarked, board.StateOf(older, Now));     // an older row with no end died: only the newest can be the one running

        var idle = new PurgeBoard([newest, older], Running: false, StopRequested: false);
        Assert.Null(idle.Current);
        Assert.Equal(PurgeState.EndedUnmarked, idle.StateOf(newest, Now));     // no lock held: it stopped without a word
    }

    [Fact]
    public void A_report_only_count_is_never_taken_for_the_purge_that_is_running()
    {
        var count = Purge(9, whatIf: true, phase: null);
        var real = Purge(8, outcome: "Completed", ended: Now.AddMinutes(-30));
        var board = new PurgeBoard([count, real], Running: true, StopRequested: false);
        Assert.Null(board.Current);                                            // the newest that deletes has ended
        Assert.Equal(PurgeState.Counting, board.StateOf(count, Now));
        Assert.Equal(PurgeState.EndedUnmarked, board.StateOf(Purge(7, whatIf: true, phase: null, started: Now.AddDays(-2)), Now));
    }

    [Theory]
    [InlineData("Completed", PurgeState.Completed)]
    [InlineData("Stopped", PurgeState.Stopped)]
    [InlineData("Failed", PurgeState.Failed)]
    [InlineData("Abandoned", PurgeState.Abandoned)]
    public void A_purge_that_ended_says_how(string outcome, PurgeState expected) =>
        Assert.Equal(expected, PurgeBoard.None.StateOf(Purge(1, outcome, Now), Now));

    [Fact]
    public void A_row_from_before_progress_was_kept_reads_as_such()
    {
        var old = new PurgeRow(1, Now.AddDays(-9), null, Now.AddDays(-189), 180, false, 12);
        Assert.True(old.BeforeProgress);
        Assert.Equal(PurgeState.NotFinishedOld, new PurgeBoard([old], false, false).StateOf(old, Now));
        var ended = new PurgeRow(2, Now.AddDays(-9), Now.AddDays(-9).AddMinutes(4), Now.AddDays(-189), 180, false, 12);
        Assert.Equal(PurgeState.Completed, PurgeBoard.None.StateOf(ended, Now));   // it has an end: it finished
    }

    static LoadProgress Progress(int waiting = 0, int searching = 0, long found = 1_000_000, long written = 400_000, long recent = 300_000, int minutesWriting = 120, int loaded = 2, int failed = 0) =>
        new(5, searching, 5 - waiting - searching, found, written, 2m, 6m, null, Now.AddMinutes(-1),
            Waiting: waiting, Loaded: loaded, Failed: failed, Merged: 1, RowsMerged: 100_000, Reported: 1_500_000, RecentRows: recent, FirstLoadedUtc: Now.AddMinutes(-minutesWriting), Submissions: 5);

    [Fact]
    public void Time_left_is_the_records_to_go_at_the_pace_of_the_last_hour()
    {
        // 600,000 to go at 300,000 in the last hour: two hours.
        Assert.Equal(TimeSpan.FromHours(2), Progress().DownloadLeft(Now));
        // Writing began 30 minutes ago: the pace is measured over those 30 minutes, not a whole hour.
        Assert.Equal(TimeSpan.FromHours(1), Progress(minutesWriting: 30).DownloadLeft(Now));
    }

    [Fact]
    public void Time_left_is_not_known_where_the_figures_do_not_say()
    {
        Assert.Null(Progress(waiting: 1).DownloadLeft(Now));         // a search not sent yet: its count is not known
        Assert.Null(Progress(searching: 1).DownloadLeft(Now));       // Purview still running one
        Assert.Null(Progress(failed: 1).DownloadLeft(Now));
        Assert.Null(Progress(recent: 0).DownloadLeft(Now));          // nothing written in the last hour: stopped, or waiting
        Assert.Null(Progress(minutesWriting: 5).DownloadLeft(Now));  // too little to measure a pace from
        Assert.Null(Progress(written: 1_000_000).DownloadLeft(Now)); // nothing left to download
        Assert.Null(Progress(loaded: 5).DownloadLeft(Now));          // every search written: the merge is what is left
    }

    [Fact]
    public void Every_setting_has_a_label_help_and_a_default_inside_its_own_limits()
    {
        Assert.Equal(LoadSettings.All.Count, LoadSettings.All.Select(d => d.Name).Distinct().Count());
        foreach (var d in LoadSettings.All)
        {
            Assert.False(string.IsNullOrWhiteSpace(d.Label), d.Name);
            Assert.True(d.Help.Length > 40, d.Name + " needs help text");
            Assert.True(d.Name.Length <= 128, d.Name);
            if (d.Default.Length > 0) Assert.Null(d.Read(d.Default).Problem);
            if (d.IsNumber) Assert.True(d.Max > d.Min, d.Name);
        }
        foreach (var name in new[] { "MaxSubmissionsPer24h", "RecordsPerSearch", "LookbackHours", "BusyLookbackHours", "MaxRunHours", "AlertWebhookUrl", "AlertSmtpServer", "AlertBehindHours" })
            Assert.NotNull(LoadSettings.Find(name));
        // Retention and the first load have one place, Sources and retention: they are not offered twice.
        Assert.Null(LoadSettings.Find("RetentionDays"));
        Assert.Null(LoadSettings.Find("FirstLoadDays"));
    }

    [Theory]
    [InlineData("MaxSubmissionsPer24h", "150", "150")]
    [InlineData("MaxSubmissionsPer24h", "200", "200")]
    [InlineData("MaxSubmissionsPer24h", "201", null)]              // the load takes 1 to 200
    [InlineData("MaxSubmissionsPer24h", "0", null)]
    [InlineData("MaxSubmissionsPer24h", "12.5", null)]
    [InlineData("RecordsPerSearch", "5000000", "5000000")]
    [InlineData("RecordsPerSearch", "5,000,000", "5000000")]
    [InlineData("RecordsPerSearch", "5000001", null)]              // the load refuses over 5,000,000
    [InlineData("RecordsPerSearch", "9999", null)]
    [InlineData("RecordsPerSearch", "auto", "Auto")]
    [InlineData("RecordsPerSearch", "0", "Auto")]
    [InlineData("RecordsPerSearch", "", "Auto")]
    [InlineData("RecordsPerSearch", "-1", null)]
    [InlineData("RecordsPerSearch", "1,5", null)]                  // not grouping: refused, never read as 15
    [InlineData("MaxRunHours", "2.5", "2.5")]
    [InlineData("MaxRunHours", "0", "0")]
    [InlineData("MaxRunHours", "2,5", null)]                       // a decimal comma is refused, never read as 25
    [InlineData("MaxRunHours", "169", null)]
    [InlineData("MaxRunHours", "0.0004", null)]                    // would be kept as 0, which takes the limit away
    [InlineData("MaxRunHours", "0.001", "0.001")]
    [InlineData("MaxRunHours", "0.0", "0")]
    [InlineData("AlertBehindHours", "0.0001", null)]
    [InlineData("LookbackHours", "168", "168")]
    [InlineData("LookbackHours", "169", null)]
    [InlineData("AdaptiveLookback", "1", "1")]
    [InlineData("AdaptiveLookback", "yes", null)]
    [InlineData("AdaptiveLookbackFloorHours", "0", null)]
    [InlineData("AlertWebhookFormat", "CARD", "card")]
    [InlineData("AlertWebhookFormat", "html", null)]
    [InlineData("AlertSmtpPort", "65536", null)]
    [InlineData("AlertSmtpServer", "smtp.contoso.com", "smtp.contoso.com")]
    [InlineData("AlertSmtpServer", "https://smtp.contoso.com", null)]
    [InlineData("AlertSmtpFrom", "auditsearch@contoso.com", "auditsearch@contoso.com")]
    [InlineData("AlertSmtpFrom", "not an address", null)]
    [InlineData("AlertSmtpTo", "ops@contoso.com; dba@contoso.com", "ops@contoso.com; dba@contoso.com")]
    [InlineData("AlertSmtpTo", "ops@contoso.com; nobody", null)]
    [InlineData("AlertSmtpTo", "", "")]                            // cleared: mail is then not sent
    [InlineData("AlertWebhookUrl", "https://contoso.webhook.office.com/hook/abc", "https://contoso.webhook.office.com/hook/abc")]
    [InlineData("AlertWebhookUrl", "ftp://contoso.com/x", null)]
    [InlineData("AlertWebhookUrl", "http://contoso.webhook.office.com/hook/abc", null)]   // in the clear
    [InlineData("AlertSmtpSignInServer", "smtp.contoso.com", null)]                       // the job server's, whatever is typed
    [InlineData("AlertSmtpSignInServer", "", null)]
    [InlineData("AlertWebhookUrl", "contoso.com/hook", null)]
    [InlineData("AlertFileFullPercent", "101", null)]
    public void A_setting_is_held_to_what_the_load_takes(string name, string typed, string? stored)
    {
        var (value, problem) = LoadSettings.Find(name)!.Read(typed);
        if (stored is null) { Assert.Null(value); Assert.False(string.IsNullOrWhiteSpace(problem)); }
        else { Assert.Null(problem); Assert.Equal(stored, value); }
    }

    [Fact]
    public void A_stored_value_the_load_would_not_take_is_marked()
    {
        var d = LoadSettings.Find("MaxSubmissionsPer24h")!;
        Assert.True(d.Valid(null));          // not set: the default applies
        Assert.True(d.Valid("100"));
        Assert.False(d.Valid("900"));
        Assert.False(d.Valid("many"));
        // With thousands separators SQL Server does not read it as a number, and the default is used in its place.
        var busy = LoadSettings.Find("BusyRecordsPerDay")!;
        Assert.True(busy.Valid("1500000"));
        Assert.False(busy.Valid("1,500,000"));
        Assert.True(LoadSettings.Find("AlertSmtpTo")!.Valid("ops@contoso.com, dba@contoso.com"));   // a comma that is no part of a number
        Assert.Equal("1,000,000", LoadSettings.Find("BusyRecordsPerDay")!.Display("1000000"));
        Assert.Equal("Auto", LoadSettings.Find("RecordsPerSearch")!.Display("0"));
        Assert.Equal("contoso.webhook.office.com", SettingDef.HostOf("https://contoso.webhook.office.com/hook/secret"));
    }

    [Theory]
    [InlineData(30, 180, false)]     // at the limit
    [InlineData(31, 30, true)]       // a new value over it
    [InlineData(36, 36, false)]      // the value already stored, over the limit: left alone
    [InlineData(90, 36, true)]
    [InlineData(20, 90, false)]
    public void Retention_over_30_days_needs_an_override_unless_it_is_what_is_stored(int days, int stored, bool over) =>
        Assert.Equal(over, SourcesModel.RetentionOver(days, stored) is not null);

    [Theory]
    [InlineData(7, 0, 180, false)]
    [InlineData(8, 7, 180, true)]
    [InlineData(25, 25, 180, false)]   // the value already stored
    [InlineData(0, 7, 180, true)]      // 0 is the retention boundary: 180 days back
    [InlineData(0, 7, 5, false)]       // records kept 5 days: the boundary is inside the limit
    [InlineData(30, 7, 5, false)]      // never further back than records are kept
    [InlineData(0, 0, 180, false)]
    public void A_first_load_reaching_over_7_days_back_needs_an_override_unless_it_is_what_is_stored(int days, int stored, int retention, bool over) =>
        Assert.Equal(over, SourcesModel.FirstLoadOver(days, stored, retention) is not null);

    [Fact]
    public void Kept_days_are_said_for_the_database_and_for_each_source_kept_shorter()
    {
        Assert.Equal("Records are kept 180 days.", AdminData.KeptSentence(180, []));
        Assert.Equal("Records are kept 180 days (Exchange Online 30, Microsoft Entra ID 90).",
            AdminData.KeptSentence(180, [new("Exchange", "Exchange Online", 30), new("Entra", "Microsoft Entra ID", 90)]));
        Assert.Equal(30, new SourceRow { RetentionDays = 30 }.KeptDays(180));
        Assert.Equal(90, new SourceRow { RetentionDays = 120 }.KeptDays(90));   // never longer than the database's
        Assert.Equal(90, new SourceRow().KeptDays(90));
    }

    [Fact]
    public void A_hidden_activity_is_left_out_of_the_lists_and_still_named()
    {
        var cat = new Catalog(
        [
            new("PowerPlatform", "LaunchPowerApp", "Apps", "Opened an app", null, true, false),
            new("PowerPlatform", "ApiEndpointCallEvent", "Web calls by connectors", "Web call made by a connector", null, true, false, Hidden: true),
        ], [], []);
        var kinds = cat.Categories("PowerPlatform").ToList();
        Assert.Equal(["Apps"], kinds.Select(k => k.Category));                 // a group holding only hidden activities goes with them
        Assert.Equal("Web call made by a connector", cat.NameOf("PowerPlatform", "ApiEndpointCallEvent"));
        Assert.True(cat.Find("PowerPlatform", "ApiEndpointCallEvent")!.Hidden);
        Assert.Equal("Web calls by connectors", cat.CategoryOf("PowerPlatform", "ApiEndpointCallEvent"));
    }

    [Theory]
    [InlineData(null, 5)]
    [InlineData("", 5)]
    [InlineData("0", 0)]
    [InlineData("2.5", 2.5)]
    [InlineData("500", 168)]
    [InlineData("soon", 5)]
    public void MaxRunHours_is_read_as_the_pipeline_reads_it(string? stored, double expected) =>
        Assert.Equal(expected, HealthModel.ReadMaxRunHours(stored));
}

/// <summary>The Admin pages against the preview's sample data. Each test has a site of its own: they change its settings.</summary>
public class AdminPagesTests
{
    static async Task<string> Get(HttpClient c, string url)
    {
        var r = await c.GetAsync(url);
        var body = WebUtility.HtmlDecode(await r.Content.ReadAsStringAsync());
        Assert.True(r.StatusCode == HttpStatusCode.OK, $"{url}: {(int)r.StatusCode} {Regex.Match(body, @"[A-Za-z.]*Exception: [^<\n]{0,300}").Value}");
        return body;
    }

    /// <summary>Posts a form of a page with the page's own anti-forgery token, and returns the page it leads back to.</summary>
    static async Task<string> Post(HttpClient c, string page, string handler, params (string, string)[] fields)
    {
        var token = Regex.Match(await c.GetStringAsync(page), @"name=""__RequestVerificationToken"" type=""hidden"" value=""([^""]+)""").Groups[1].Value;
        var r = await c.PostAsync($"{page}?handler={handler}",
            new FormUrlEncodedContent(fields.Append(("__RequestVerificationToken", token)).Select(x => new KeyValuePair<string, string>(x.Item1, x.Item2))));
        Assert.Equal(HttpStatusCode.Redirect, r.StatusCode);
        return await Get(c, r.Headers.Location!.OriginalString);
    }

    /// <summary>
    /// Posts a form that shortens a retention: the first post must save nothing and answer with the question, whose own
    /// form is then posted as the page wrote it. Returns the question and the page after it.
    /// </summary>
    static async Task<(string Question, string After)> Shorten(HttpClient c, string handler, params (string, string)[] fields)
    {
        var question = await Ask(c, handler, fields);
        var form = Regex.Match(question, @"<section class=""panel"" aria-labelledby=""confirm"">.*?</section>", RegexOptions.Singleline).Value;
        var hidden = Regex.Matches(form, @"<input type=""hidden"" name=""([^_""][^""]*)"" value=""([^""]*)""").Select(m => (m.Groups[1].Value, m.Groups[2].Value)).ToArray();
        Assert.Contains($"handler={handler}", form);
        return (form, await Post(c, "/Admin/Sources", handler, hidden));
    }

    /// <summary>The page a post answers with where it asks to confirm: a page, not the redirect of a saved change.</summary>
    static async Task<string> Ask(HttpClient c, string handler, params (string, string)[] fields)
    {
        var token = Regex.Match(await c.GetStringAsync("/Admin/Sources"), @"name=""__RequestVerificationToken"" type=""hidden"" value=""([^""]+)""").Groups[1].Value;
        var r = await c.PostAsync($"/Admin/Sources?handler={handler}",
            new FormUrlEncodedContent(fields.Append(("__RequestVerificationToken", token)).Select(x => new KeyValuePair<string, string>(x.Item1, x.Item2))));
        Assert.Equal(HttpStatusCode.OK, r.StatusCode);
        var body = WebUtility.HtmlDecode(await r.Content.ReadAsStringAsync());
        Assert.Contains("Nothing is saved yet.", body);
        return body;
    }

    static HttpClient Client(PreviewFactory f) => f.CreateClient(new() { AllowAutoRedirect = false });

    [Fact]
    public async Task Health_shows_the_running_purge_and_how_each_other_ended()
    {
        using var f = new PreviewFactory();
        var health = await Get(Client(f), "/Admin/Health");
        Assert.Contains("A purge is running", health);
        Assert.Contains("deleting the searchable fields of the records deleted", health);
        Assert.Contains("shred.SharePoint__Tags", health);
        Assert.Contains("3 of 11", health);
        Assert.Contains("4,800,000", health);
        Assert.Contains("Stop after this batch", health);
        Assert.Contains("Completed.", health);
        Assert.Contains(@"Stopped on request of CONTOSO\avery", health);
        Assert.Contains("Failed while deleting the searchable fields", health);
        Assert.DoesNotContain("Sample error text", health);                         // an error's text is not put on the page
        Assert.Contains("Abandoned: its session ended without a word", health);
        Assert.Contains("Neither ended nor running", health);
        Assert.Contains("not finished (before this version)", health);
        Assert.DoesNotContain("<script", health, StringComparison.OrdinalIgnoreCase);
        Assert.DoesNotContain("http-equiv", health, StringComparison.OrdinalIgnoreCase);
    }

    [Fact]
    public async Task A_purge_is_asked_to_stop_and_the_request_can_be_taken_back_both_logged()
    {
        using var f = new PreviewFactory();
        var c = Client(f);
        var asked = await Post(c, "/Admin/Health", "StopPurge", ("withdraw", "false"));
        Assert.Contains("The purge was asked to stop", asked);
        Assert.Contains("Stop requested.", asked);
        Assert.Contains("Take the request back", asked);
        Assert.DoesNotContain("Stop after this batch</button>", asked);
        Assert.Equal("1", f.Services.GetRequiredService<PreviewData>().Settings["PurgeStopRequested"].Value);
        var back = await Post(c, "/Admin/Health", "StopPurge", ("withdraw", "true"));
        Assert.Contains("The request to stop was taken back", back);
        Assert.Contains("Stop after this batch</button>", back);
        Assert.Equal("0", f.Services.GetRequiredService<PreviewData>().Settings["PurgeStopRequested"].Value);
        var log = await Get(c, "/Admin/Log?Action=Admin");
        Assert.Contains("purge: asked to stop after the batch in hand", log);
        Assert.Contains("purge: the request to stop was taken back", log);
    }

    [Fact]
    public async Task A_post_without_the_forms_token_changes_nothing()
    {
        using var f = new PreviewFactory();
        var r = await Client(f).PostAsync("/Admin/Health?handler=StopPurge", new FormUrlEncodedContent([new KeyValuePair<string, string>("withdraw", "false")]));
        Assert.Equal(HttpStatusCode.BadRequest, r.StatusCode);
        Assert.False(f.Services.GetRequiredService<PreviewData>().Settings.ContainsKey("PurgeStopRequested"));
        r = await Client(f).PostAsync("/Admin/Settings?handler=Save", new FormUrlEncodedContent([new KeyValuePair<string, string>("name", "MaxRunHours"), new KeyValuePair<string, string>("value", "9")]));
        Assert.Equal(HttpStatusCode.BadRequest, r.StatusCode);
        Assert.Empty(f.Services.GetRequiredService<PreviewData>().Settings);
    }

    [Fact]
    public async Task Health_shows_the_load_in_progress_and_its_time_left()
    {
        using var f = new PreviewFactory();
        var health = await Get(Client(f), "/Admin/Health");
        Assert.Contains("Load in progress", health);
        Assert.Contains("Load 513 (SharePoint)", health);
        Assert.Matches(@"<strong>900,000</strong> of about 2,400,000 found so far", health);
        Assert.Contains("Microsoft's own count for the searches that have reported is 3,800,000", health);
        Assert.Contains("3 of 8 written", health);
        Assert.Contains("2 of 8 search(es), 600,000 record(s), are already in the record table", health);
        Assert.Contains("5 of the 100 allowed in 24 hours", health);
        // 1,500,000 to go at 900,000 in the 45 minutes written so far: 75 minutes.
        Assert.Contains("About 1 h 15 min of downloading, at the pace of the last hour", health);
        Assert.Contains("Run 101 started", health);
        Assert.Contains("may load for 5 hours", health);
        Assert.Contains("reload the page to see the latest", health);
    }

    [Fact]
    public async Task The_settings_page_lists_every_setting_with_its_help_default_and_limits()
    {
        using var f = new PreviewFactory();
        var page = await Get(Client(f), "/Admin/Settings");
        foreach (var d in LoadSettings.All)
        {
            Assert.Contains(d.Label, page);
            Assert.Contains(d.Help, page);
            if (d.IsNumber) Assert.Contains(d.Range, page);
        }
        Assert.Contains("A change takes effect at the next run", page);
        Assert.Contains("Never: the default is in use", page);
        Assert.Contains("Auto, or 10,000 to 5,000,000", page);
        Assert.Contains("Load settings</a>", await Get(Client(f), "/"));          // the menu
        Assert.DoesNotContain("<script", page, StringComparison.OrdinalIgnoreCase);
    }

    [Fact]
    public async Task A_setting_is_saved_within_its_limits_and_logged_with_old_and_new()
    {
        using var f = new PreviewFactory();
        var c = Client(f);
        var settings = f.Services.GetRequiredService<PreviewData>().Settings;

        var refused = await Post(c, "/Admin/Settings", "Save", ("name", "RecordsPerSearch"), ("value", "5000001"));
        Assert.Contains("Not changed. Records per search is Auto, or 10,000 to 5,000,000 records: 5,000,001 is outside that.", refused);
        Assert.False(settings.ContainsKey("RecordsPerSearch"));

        var saved = await Post(c, "/Admin/Settings", "Save", ("name", "RecordsPerSearch"), ("value", "250,000"));
        Assert.Contains("Records per search is now 250,000. It takes effect at the next run", saved);
        Assert.Equal("250000", settings["RecordsPerSearch"].Value);
        Assert.Equal(PreviewAuth.Name, settings["RecordsPerSearch"].UpdatedBy);
        Assert.Contains(@"by CONTOSO\avery", saved);

        await Post(c, "/Admin/Settings", "Save", ("name", "RecordsPerSearch"), ("value", "auto"));
        Assert.Equal("Auto", settings["RecordsPerSearch"].Value);
        await Post(c, "/Admin/Settings", "Save", ("name", "MaxSubmissionsPer24h"), ("value", "150"));

        var same = await Post(c, "/Admin/Settings", "Save", ("name", "MaxSubmissionsPer24h"), ("value", "150"));
        Assert.Contains("Audit searches a day is 150 already.", same);

        Assert.Contains("No such setting.", await Post(c, "/Admin/Settings", "Save", ("name", "RetentionDays"), ("value", "90")));
        Assert.False(settings.ContainsKey("RetentionDays"));

        var log = await Get(c, "/Admin/Log?Action=Admin");
        Assert.Contains("setting RecordsPerSearch: (not set: Auto) -> 250000", log);
        Assert.Contains("setting RecordsPerSearch: 250000 -> Auto", log);
        Assert.Contains("setting MaxSubmissionsPer24h: (not set: 100) -> 150", log);
        Assert.Single(Regex.Matches(log, @"<span class=""logpair"">setting MaxSubmissionsPer24h"));          // saving the same value again is no change and is not logged as one
        Assert.DoesNotContain("5000001", log);
        // Health reads the new number at once.
        Assert.Contains("of the 150 allowed in 24 hours", await Get(c, "/Admin/Health"));
    }

    [Fact]
    public async Task The_webhook_address_is_shown_by_its_host_only_and_never_logged()
    {
        using var f = new PreviewFactory();
        var c = Client(f);
        const string secret = "https://contoso.webhook.office.com/webhookb2/7d1c-secret-part";
        var saved = await Post(c, "/Admin/Settings", "Save", ("name", "AlertWebhookUrl"), ("value", secret));
        Assert.Contains("Teams or chat webhook address is saved, at contoso.webhook.office.com. It takes effect at the end of the next run.", saved);
        Assert.Contains("Set, at contoso.webhook.office.com. The rest of the address is not shown.", saved);
        Assert.DoesNotContain("7d1c-secret-part", saved);
        Assert.Equal(secret, f.Services.GetRequiredService<PreviewData>().Settings["AlertWebhookUrl"].Value);

        await Post(c, "/Admin/Settings", "Save", ("name", "AlertWebhookUrl"), ("value", secret + "2"));
        var removed = await Post(c, "/Admin/Settings", "Save", ("name", "AlertWebhookUrl"), ("value", ""), ("remove", "true"));
        Assert.Contains("Teams or chat webhook address is removed.", removed);
        Assert.Equal("", f.Services.GetRequiredService<PreviewData>().Settings["AlertWebhookUrl"].Value);

        var log = await Get(c, "/Admin/Log?Action=Admin");
        Assert.Contains("setting AlertWebhookUrl: set (its value is not logged)", log);
        Assert.Contains("setting AlertWebhookUrl: changed (its value is not logged)", log);
        Assert.Contains("setting AlertWebhookUrl: removed (its value is not logged)", log);
        Assert.DoesNotContain("secret-part", log);
        Assert.DoesNotContain("webhookb2", log);

        Assert.Contains("Not changed. Teams or chat webhook address is a whole web address starting with https://.",
            await Post(c, "/Admin/Settings", "Save", ("name", "AlertWebhookUrl"), ("value", "contoso.com/hook")));
    }

    [Theory]
    [InlineData("http://contoso.webhook.office.com/webhookb2/7d1c-secret-part")]
    [InlineData("contoso.webhook.office.com/webhookb2/7d1c-secret-part")]
    [InlineData("ttps://contoso.webhook.office.com/webhookb2/7d1c-secret-part")]
    public async Task A_stored_address_that_cannot_be_used_is_said_to_be_so_and_not_shown(string stored)
    {
        using var f = new PreviewFactory();
        f.Services.GetRequiredService<PreviewData>().Settings["AlertWebhookUrl"] = new SettingRow("AlertWebhookUrl", stored, DateTime.UtcNow, @"CONTOSO\dba");
        var page = await Get(Client(f), "/Admin/Settings");
        Assert.DoesNotContain("7d1c-secret-part", page);
        Assert.DoesNotContain("webhookb2", page);
        Assert.Contains("The value stored is not a whole web address starting with https://, so nothing is posted. It is not shown here.", page);
        Assert.Contains("Set, but not to an address that can be used.", page);
    }

    [Fact]
    public async Task The_mail_sign_in_is_shown_and_cannot_be_changed_on_the_site()
    {
        using var f = new PreviewFactory();
        var c = Client(f);
        var settings = f.Services.GetRequiredService<PreviewData>().Settings;
        var page = await Get(c, "/Admin/Settings");
        Assert.Contains("Off: mail is sent without signing in.", page);
        Assert.DoesNotContain(@"name=""name"" value=""AlertSmtpSignInServer""", page);
        foreach (var name in new[] { "AlertSmtpSignInServer", "AlertSmtpWindowsSignIn" })
        {
            await Post(c, "/Admin/Settings", "Save", ("name", name), ("value", "mail.example.com"));
            await Post(c, "/Admin/Settings", "Save", ("name", name), ("value", "1"), ("remove", "true"));
            Assert.False(settings.ContainsKey(name));
        }
        Assert.Contains("Not changed. Mail server the job's account signs in to is set on the job server only, not here.",
            await Post(c, "/Admin/Settings", "Save", ("name", "AlertSmtpSignInServer"), ("value", "mail.example.com")));

        void Set(string name, string value) => settings[name] = new SettingRow(name, value, DateTime.UtcNow, @"CONTOSO\dba");
        Set("AlertSmtpSignInServer", "smtp.contoso.com"); Set("AlertSmtpServer", "SMTP.contoso.com"); Set("AlertSmtpTls", "1");
        Assert.Contains("On, for smtp.contoso.com.", await Get(c, "/Admin/Settings"));
        Set("AlertSmtpTls", "0");
        Assert.Contains("but the connection is not encrypted: mail is sent without signing in.", await Get(c, "/Admin/Settings"));
        Set("AlertSmtpServer", "mail.example.com");
        Assert.Contains("which is not the mail server above: mail is sent without signing in.", await Get(c, "/Admin/Settings"));
    }

    [Fact]
    public async Task Retention_over_the_intake_limit_needs_an_override_with_a_reason_which_is_logged()
    {
        using var f = new PreviewFactory();
        var c = Client(f);
        var data = f.Services.GetRequiredService<PreviewData>();
        var page = await Get(c, "/Admin/Sources");
        Assert.Contains("Override the limit of 30 days", page);
        Assert.Contains("Override the limit of 7 days", page);
        Assert.Contains("this database keeps 180 days", page);

        // The preview keeps 180 days, over the limit: saving it again unchanged asks for nothing.
        Assert.Contains("Records are now kept 180 days.", await Post(c, "/Admin/Sources", "Retention", ("days", "180")));
        // A new value over the limit is refused without the box and the reason.
        Assert.Contains("Not changed: 90 days is over the intake limit of 30 days of retention.", await Post(c, "/Admin/Sources", "Retention", ("days", "90")));
        Assert.Contains("Not changed: 90 days is over the intake limit", await Post(c, "/Admin/Sources", "Retention", ("days", "90"), ("over", "true"), ("reason", "  ")));
        Assert.Equal(180, data.RetentionDays);
        // With both it is made, and the reason is in the log line.
        Assert.Contains("Records are now kept 90 days.", (await Shorten(c, "Retention", ("days", "90"), ("over", "true"), ("reason", "Quarterly access reviews"))).After);
        Assert.Equal(90, data.RetentionDays);
        // At or under the limit needs nothing.
        Assert.Contains("Records are now kept 30 days.", (await Shorten(c, "Retention", ("days", "30"))).After);

        // The first load: 0 reaches the retention boundary, 30 days back here, over the limit of 7.
        Assert.Contains("over the limit of 7 days", await Post(c, "/Admin/Sources", "FirstLoad", ("days", "25")));
        Assert.Contains("A source never loaded now starts 7 days back", await Post(c, "/Admin/Sources", "FirstLoad", ("days", "7")));
        Assert.Contains("Not changed: that is a first load reaching 30 day(s) back (the retention boundary)", await Post(c, "/Admin/Sources", "FirstLoad", ("days", "0")));
        Assert.Contains("A source never loaded now starts 25 days back", await Post(c, "/Admin/Sources", "FirstLoad", ("days", "25"), ("over", "true"), ("reason", "A backfill for the audit")));

        var log = await Get(c, "/Admin/Log?Action=Admin");
        Assert.Matches(@"RetentionDays 180 -> 90\. Confirmed: about 0 record\(s\) older than [-0-9: ]+Z to be deleted\. Intake limit overridden: records kept 90 day\(s\), over the limit of 30\. Reason: Quarterly access reviews", log);
        Assert.Matches(@"RetentionDays 90 -> 30\. Confirmed: about 0 record\(s\) older than [-0-9: ]+Z to be deleted<", log);
        Assert.Contains("FirstLoadDays 7 -> 25. Intake limit overridden: a first load reaching 25 day(s) back, over the limit of 7. Reason: A backfill for the audit", log);
    }

    [Fact]
    public async Task A_source_can_be_kept_shorter_than_the_database_never_longer_and_the_pages_say_so()
    {
        using var f = new PreviewFactory();
        var c = Client(f);
        var data = f.Services.GetRequiredService<PreviewData>();
        Assert.Contains("Records are kept 180 days. Times are", await Get(c, "/"));

        var saved = (await Shorten(c, "SourceRetention", ("key", "PowerBI"), ("days", "30"))).After;
        Assert.Contains("Power BI is now kept 30 days.", saved);
        Assert.Contains("Kept 30 days, not the database's 180", saved);
        Assert.Equal(30, data.SourceDays["PowerBI"]);
        Assert.Contains("Records are kept 180 days (Power BI 30). Times are", await Get(c, "/"));
        Assert.Contains("Records are kept 180 days (Power BI 30).", await Get(c, "/Admin/Health"));

        // Never longer than the database's.
        await Shorten(c, "Retention", ("days", "20"));
        var refused = await Post(c, "/Admin/Sources", "SourceRetention", ("key", "SharePoint"), ("days", "60"));
        Assert.Contains("SharePoint cannot be kept 60 days: the database keeps records 20 days", refused);
        Assert.False(data.SourceDays.ContainsKey("SharePoint"));
        // Power BI's 30 is now no shorter than the database's 20: it is kept 20, and the pages stop naming it.
        Assert.Contains("Kept 20 days: its own 30 is not shorter than the database's", refused);
        Assert.Contains("Records are kept 20 days. Times are", await Get(c, "/"));

        Assert.Contains("A source's own retention is a whole number of days from 1 to 180", await Post(c, "/Admin/Sources", "SourceRetention", ("key", "PowerBI"), ("days", "0")));
        var cleared = await Post(c, "/Admin/Sources", "SourceRetention", ("key", "PowerBI"), ("days", ""));
        Assert.Contains("Power BI is kept as long as the database's retention, 20 days.", cleared);
        Assert.False(data.SourceDays.ContainsKey("PowerBI"));

        var log = await Get(c, "/Admin/Log?Action=Admin");
        Assert.Contains("source PowerBI: RetentionDays (the database's) -> 30", log);
        Assert.Contains("source PowerBI: RetentionDays 30 -> (the database's)", log);
    }

    [Fact]
    public async Task A_shorter_retention_of_a_source_saves_nothing_until_its_count_is_confirmed()
    {
        using var f = new PreviewFactory();
        var c = Client(f);
        var data = f.Services.GetRequiredService<PreviewData>();
        var page = await Get(c, "/Admin/Sources");
        Assert.Contains("Fewer days: its older records are deleted for good.", page);     // said beside the box, before anything is typed
        Assert.DoesNotContain("Nothing is saved yet", page);

        // The first post: nothing saved, nothing logged, and what would go is said.
        var held = data.Records.Count(r => r.SourceKey == "SharePoint" && r.CreatedUtc.Date <= DateTime.UtcNow.AddDays(-2).Date);
        Assert.True(held > 0);
        var asked = await Ask(c, "SourceRetention", ("key", "SharePoint"), ("days", "2"));
        Assert.Contains("Delete the older records of SharePoint?", asked);
        Assert.Contains("SharePoint is kept 180 days now. With 2 days, the next purge deletes for good every SharePoint record older than", asked);
        Assert.Contains(DateTime.UtcNow.AddDays(-2).ToString("yyyy-MM-dd"), asked);
        Assert.Contains($"about {held:N0}</strong> held today", asked);
        Assert.Contains("Keep 2 days and delete the older records</button>", asked);
        Assert.DoesNotContain("<script", asked, StringComparison.OrdinalIgnoreCase);
        Assert.False(data.SourceDays.ContainsKey("SharePoint"));
        Assert.DoesNotContain("RetentionDays (the database's) -> 2", await Get(c, "/Admin/Log?Action=Admin"));

        // A post that confirms another number, or was asked from another retention, is asked again: never saved.
        await Ask(c, "SourceRetention", ("key", "SharePoint"), ("days", "2"), ("confirm", "20"), ("was", "180"));
        await Ask(c, "SourceRetention", ("key", "SharePoint"), ("days", "2"), ("confirm", "2"), ("was", "90"));
        await Ask(c, "SourceRetention", ("key", "SharePoint"), ("days", "2"), ("confirm", "2"));
        Assert.False(data.SourceDays.ContainsKey("SharePoint"));

        // The page's own second button saves exactly that number, and the log has the count.
        var (_, after) = await Shorten(c, "SourceRetention", ("key", "SharePoint"), ("days", "2"));
        Assert.Contains("SharePoint is now kept 2 days. The next purge deletes its older records for good", after);
        Assert.Equal(2, data.SourceDays["SharePoint"]);
        Assert.Matches($@"source SharePoint: RetentionDays \(the database's\) -> 2\. Confirmed: about {held:N0} record\(s\) older than [-0-9: ]+Z to be deleted", await Get(c, "/Admin/Log?Action=Admin"));

        // Longer, or the same, is saved at once as before, and says what a running purge does with it.
        Assert.Contains("SharePoint is now kept 2 days.", await Post(c, "/Admin/Sources", "SourceRetention", ("key", "SharePoint"), ("days", "2")));
        var longer = await Post(c, "/Admin/Sources", "SourceRetention", ("key", "SharePoint"), ("days", "9"));
        Assert.Contains("SharePoint is now kept 9 days. Records already deleted do not come back. A purge that is running reads this before its next batch", longer);
        Assert.Equal(9, data.SourceDays["SharePoint"]);
        await Ask(c, "SourceRetention", ("key", "SharePoint"), ("days", "8"));                // shorter than its own 9: asked again
        var back = await Post(c, "/Admin/Sources", "SourceRetention", ("key", "SharePoint"), ("days", ""));
        Assert.Contains("SharePoint is kept as long as the database's retention, 180 days. Records already deleted do not come back. A purge that is running reads this", back);
    }

    [Fact]
    public async Task A_shorter_retention_of_the_database_names_each_source_it_would_delete_from()
    {
        using var f = new PreviewFactory();
        var c = Client(f);
        var data = f.Services.GetRequiredService<PreviewData>();
        data.SourceDays["PowerBI"] = 2;                                                  // kept shorter already: the setting takes nothing more from it
        var asked = await Ask(c, "Retention", ("days", "3"));
        var past = data.Records.Where(r => r.SourceKey != "PowerBI" && r.CreatedUtc.Date <= DateTime.UtcNow.AddDays(-3).Date).ToList();
        Assert.Contains("Delete the older records of every source?", asked);
        Assert.Contains("Records are kept 180 days now. With 3 days, the next purge deletes for good every record older than", asked);
        Assert.Contains($"about {past.Count:N0}</strong> held today", asked);
        Assert.Contains($"<li>SharePoint: about {past.Count(r => r.SourceKey == "SharePoint"):N0}</li>", asked);
        Assert.DoesNotContain("<li>Power BI: about", asked);
        Assert.Equal(180, data.RetentionDays);
        await Ask(c, "Retention", ("days", "3"), ("confirm", "30"), ("was", "180"));
        Assert.Equal(180, data.RetentionDays);

        // Over the intake limit too: the reason goes along with the question, and is still needed.
        Assert.Contains("Not changed: 60 days is over the intake limit", await Post(c, "/Admin/Sources", "Retention", ("days", "60"), ("confirm", "60"), ("was", "180")));
        var (question, after) = await Shorten(c, "Retention", ("days", "60"), ("over", "true"), ("reason", "Reviews & audits"));
        Assert.Contains(@"name=""reason"" value=""Reviews & audits""", question);
        Assert.Contains("Records are now kept 60 days. Older ones stop being shown at once and are deleted for good by the next run.", after);
        Assert.Equal(60, data.RetentionDays);
        Assert.Contains("Records are now kept 180 days. Records already deleted do not come back. A purge that is running reads this before its next batch",
            await Post(c, "/Admin/Sources", "Retention", ("days", "180"), ("over", "true"), ("reason", "Put back")));
    }

    [Fact]
    public async Task While_a_field_table_is_converted_a_dead_purge_is_not_shown_as_running_and_cannot_be_stopped()
    {
        using var f = new PreviewFactory();
        var c = Client(f);
        f.Services.GetRequiredService<PreviewData>().PurgeLock = "Conversion";
        var health = await Get(c, "/Admin/Health");
        Assert.Contains("A field table is being converted.", health);
        Assert.DoesNotContain("A purge is running", health);
        Assert.DoesNotContain("Stop after this batch", health);
        Assert.Contains("Neither ended nor running", health);
        // A button pressed on a page opened before the conversion began: refused, and no request is left for a later purge.
        var token = Regex.Match(await c.GetStringAsync("/Admin/Sources"), @"name=""__RequestVerificationToken"" type=""hidden"" value=""([^""]+)""").Groups[1].Value;
        var r = await c.PostAsync("/Admin/Health?handler=StopPurge", new FormUrlEncodedContent([new("withdraw", "false"), new("__RequestVerificationToken", token)]));
        Assert.Equal(HttpStatusCode.Redirect, r.StatusCode);
        Assert.Contains("No purge is running now, so there is nothing to stop.", await Get(c, "/Admin/Health"));
        Assert.False(f.Services.GetRequiredService<PreviewData>().Settings.ContainsKey("PurgeStopRequested"));
    }

    [Fact]
    public async Task A_source_that_is_off_and_holds_nothing_is_not_offered_to_search_until_it_is_switched_on()
    {
        using var f = new PreviewFactory();
        var c = Client(f);
        var form = await Get(c, "/");
        Assert.Contains(@"name=""Source"" value=""SharePoint""", form);
        Assert.Contains(@"name=""Source"" value=""CopilotStudio""", form);          // on, with nothing loaded yet: offered
        Assert.DoesNotContain(@"name=""Source"" value=""Exchange""", form);         // off as shipped, no records: not offered
        var sources = await Get(c, "/Admin/Sources");
        Assert.Contains("Exchange Online", sources);                                // Admin > Sources lists every source
        Assert.Contains("Off, never loaded", sources);
        Assert.Contains(@"<option value=""Exchange""", await Get(c, "/Admin/Interactions"));

        var on = await Post(c, "/Admin/Sources", "Source", ("key", "Exchange"), ("enabled", "true"));
        Assert.Contains("Exchange Online is on. It has never been loaded, so its first load starts 7 days back", on);
        Assert.Contains(@"name=""Source"" value=""Exchange""", await Get(c, "/"));
        Assert.Contains("source Exchange: Enabled False -> True; never loaded, so its first load starts no further than 7 days back", await Get(c, "/Admin/Log?Action=Admin"));

        // A source that has been loaded and is switched off keeps its records, so it stays on the form.
        await Post(c, "/Admin/Sources", "Source", ("key", "PowerBI"), ("enabled", "false"));
        Assert.Contains(@"name=""Source"" value=""PowerBI""", await Get(c, "/"));
    }

    [Fact]
    public async Task An_activity_left_out_of_the_lists_is_not_offered_and_is_still_found_and_named()
    {
        using var f = new PreviewFactory();
        var c = Client(f);
        var before = await Get(c, "/?run=1&Range=7d&Source=PowerBI");
        Assert.Matches(@"<a title=""ViewReport"" href=""[^""]*"">Viewed a report</a>", before);       // offered to narrow by
        var admin = await Post(c, "/Admin/Interactions", "InteractionHidden", ("source", "PowerBI"), ("operation", "ViewReport"), ("hidden", "true"));
        Assert.Contains("\"Viewed a report\" is left out of the activity lists.", admin);
        Assert.Contains("left out of the lists", admin);
        Assert.Contains("list it again", admin);

        var after = await Get(c, "/?run=1&Range=7d&Source=PowerBI");
        Assert.DoesNotMatch(@"<a title=""ViewReport"" href=""[^""]*"">Viewed a report</a>", after);    // no longer offered
        Assert.Contains("Viewed a report", after);                                  // its records are found and named
        var only = await Get(c, "/?run=1&Range=7d&Source=PowerBI&Ops%5B0%5D=ViewReport");
        Assert.Contains("viewed the report", only, StringComparison.OrdinalIgnoreCase);

        var again = await Post(c, "/Admin/Interactions", "InteractionHidden", ("source", "PowerBI"), ("operation", "ViewReport"), ("hidden", "false"));
        Assert.Contains("\"Viewed a report\" is listed again.", again);
        Assert.Matches(@"<a title=""ViewReport"" href=""[^""]*"">Viewed a report</a>", await Get(c, "/?run=1&Range=7d&Source=PowerBI"));
        Assert.Contains("No such activity.", await Post(c, "/Admin/Interactions", "InteractionHidden", ("source", "PowerBI"), ("operation", "NoSuchThing"), ("hidden", "true")));

        var log = await Get(c, "/Admin/Log?Action=Admin");
        Assert.Contains("activity PowerBI/ViewReport \"Viewed a report\": left out of the activity lists", log);
        Assert.Contains("activity PowerBI/ViewReport \"Viewed a report\": listed again", log);
    }
}
