using System.Text;
using AuditSearch.Infrastructure;
using Xunit;

namespace AuditSearch.Tests;

public class AccessRulesTests
{
    const string Me = "S-1-5-21-1-2-3-1001";
    const string MyGroup = "S-1-5-21-1-2-3-2001";
    const string Other = "S-1-5-21-1-2-3-1002";

    static HashSet<string> Roles(IEnumerable<(string, string)> grants, string[]? bootstrap = null, string[]? groups = null, string sid = Me, string name = @"CONTOSO\avery")
        => AccessRules.RolesFor(sid, groups ?? [], name, grants, bootstrap ?? []);

    [Fact]
    public void No_grant_holds_nothing_and_may_not_search()
    {
        var roles = Roles([(Other, "Searcher"), (Other, "Admin")]);
        Assert.Empty(roles);
        Assert.False(AccessRules.MaySearch(roles));
        Assert.False(AccessRules.MayAdminister(roles));
    }

    [Fact]
    public void A_grant_to_the_account_is_held()
    {
        var roles = Roles([(Me, "Searcher")]);
        Assert.True(AccessRules.MaySearch(roles));
        Assert.False(AccessRules.MayAdminister(roles));
    }

    [Fact]
    public void A_grant_to_a_group_the_account_is_in_is_held()
    {
        Assert.True(AccessRules.MaySearch(Roles([(MyGroup, "Searcher")], groups: [MyGroup])));
        Assert.Empty(Roles([(MyGroup, "Searcher")], groups: []));
    }

    [Fact]
    public void Admin_may_search()
    {
        var roles = Roles([(Me, "Admin")]);
        Assert.True(AccessRules.MaySearch(roles));
        Assert.True(AccessRules.MayAdminister(roles));
    }

    [Fact]
    public void A_role_the_site_does_not_know_is_ignored()
    {
        Assert.Empty(Roles([(Me, "Owner"), (Me, "admin")]));
    }

    [Fact]
    public void A_bootstrap_admin_is_matched_on_the_name_whatever_its_case()
    {
        Assert.True(AccessRules.MayAdminister(Roles([], bootstrap: [@" contoso\AVERY "])));
        Assert.Empty(Roles([], bootstrap: [@"CONTOSO\blake", "", "  "]));
    }

    [Fact]
    public void An_account_with_no_sid_matches_no_grant()
    {
        /* A grant row with an empty SID would otherwise match an account that has none. */
        Assert.Empty(AccessRules.RolesFor("", [], "", [(Other, "Admin")], [""]));
    }
}

public class CsvTests
{
    [Theory]
    [InlineData("=HYPERLINK(\"http://x\")", "\"'=HYPERLINK(\"\"http://x\"\")\"")]
    [InlineData("+1", "'+1")]
    [InlineData("-1", "'-1")]
    [InlineData("@SUM(A1)", "'@SUM(A1)")]
    [InlineData("\tx", "'\tx")]
    [InlineData("plain", "plain")]
    [InlineData("a,b", "\"a,b\"")]
    [InlineData("say \"hi\"", "\"say \"\"hi\"\"\"")]
    [InlineData("two\nlines", "\"two\nlines\"")]
    [InlineData("", "")]
    [InlineData(null, "")]
    public void Cell(string? value, string expected) => Assert.Equal(expected, Csv.Cell(value));

    [Fact]
    public void Line_joins_cells_and_ends_with_crlf()
    {
        var sb = new StringBuilder();
        Csv.Line(sb, "a", null, "b,c");
        Assert.Equal("a,,\"b,c\"\r\n", sb.ToString());
    }
}

public class ReportingZoneTests
{
    [Fact]
    public void A_zone_the_server_does_not_know_is_utc()
    {
        Assert.Equal("UTC", ReportingZone.From("Not/AZone").Name);
        Assert.Equal("UTC", ReportingZone.From(null).Name);
        Assert.Equal("UTC", ReportingZone.From("  ").Name);
    }

    [Fact]
    public void Utc_round_trips()
    {
        var z = ReportingZone.From("UTC");
        var t = new DateTime(2026, 12, 16, 9, 30, 0);
        Assert.Equal(t, z.ToUtc(t));
        Assert.Equal(DateTimeKind.Utc, z.ToUtc(t).Kind);
        Assert.Equal("2026-12-16 09:30:00", z.Show(t));
    }

    [Fact]
    public void A_zone_with_daylight_saving_converts_both_ways()
    {
        var z = ReportingZone.From("America/New_York");
        Assert.Equal("America/New_York", z.Name);
        Assert.Equal(new DateTime(2026, 12, 16, 14, 0, 0), z.ToUtc(new DateTime(2026, 12, 16, 9, 0, 0)));   // EST, UTC-5
        Assert.Equal(new DateTime(2026, 7, 1, 13, 0, 0), z.ToUtc(new DateTime(2026, 7, 1, 9, 0, 0)));       // EDT, UTC-4
        Assert.Equal(new DateTime(2026, 7, 1, 9, 0, 0), z.ToLocal(new DateTime(2026, 7, 1, 13, 0, 0)));
    }

    [Fact]
    public void A_time_the_clocks_skip_moves_on_and_one_that_repeats_is_the_first()
    {
        var z = ReportingZone.From("America/New_York");
        /* 2026-03-08 02:30 does not exist: 03:00 EDT is 07:00 UTC. */
        Assert.Equal(new DateTime(2026, 3, 8, 7, 0, 0), z.ToUtc(new DateTime(2026, 3, 8, 2, 30, 0)));
        /* 2026-11-01 01:30 happens twice: the first is EDT, 05:30 UTC. */
        Assert.Equal(new DateTime(2026, 11, 1, 5, 30, 0), z.ToUtc(new DateTime(2026, 11, 1, 1, 30, 0)));
    }
}

public class SearchCriteriaTests
{
    [Fact]
    public void Normalized_trims_blanks_to_null_and_cuts_to_width()
    {
        var c = new SearchCriteria { Source = "  ", Operation = " FileAccessed ", RecordId = new string('a', 100), User = "" }.Normalized();
        Assert.Null(c.Source);
        Assert.Null(c.User);
        Assert.Equal("FileAccessed", c.Operation);
        Assert.Equal(64, c.RecordId!.Length);
    }

    [Fact]
    public void Describe_names_only_the_filters_used()
    {
        var c = new SearchCriteria { User = "avery@contoso.com" }.Normalized();
        var json = c.Describe(new DateTime(2026, 12, 1, 0, 0, 0), new DateTime(2026, 12, 2, 0, 0, 0));
        Assert.Equal("{\"fromUtc\":\"2026-12-01 00:00\",\"toUtc\":\"2026-12-02 00:00\",\"user\":\"avery@contoso.com\"}", json);
    }

    [Fact]
    public void RouteValues_repeat_the_search()
    {
        var v = new SearchCriteria { From = new DateTime(2026, 12, 1, 8, 5, 0), Operation = "FileDeleted", Item = " " }.RouteValues();
        Assert.Equal("1", v["run"]);
        Assert.Equal("2026-12-01T08:05", v["From"]);
        Assert.Equal("FileDeleted", v["Operation"]);
        Assert.False(v.ContainsKey("Item"));
        Assert.False(v.ContainsKey("To"));
    }

    [Fact]
    public void Pretty_indents_json_and_leaves_what_is_not_json()
    {
        Assert.Contains("\n", SearchService.Pretty("{\"a\":1}"));
        Assert.Equal("not json", SearchService.Pretty("not json"));
        Assert.Equal("", SearchService.Pretty(null));
    }
}

public class FieldCriteriaTests
{
    [Fact]
    public void A_field_search_is_normalized_described_and_repeated()
    {
        /* The old single field filter becomes the first refine row, and is repeated as one. */
        var c = new SearchCriteria { Source = "SharePoint", Field = " UserAgent ", FieldValue = " Mozilla* " }.Normalized();
        Assert.Null(c.Field);
        var f = Assert.Single(c.F);
        Assert.Equal(("UserAgent", "starts", "Mozilla"), (f.Field, f.Op, f.Value));
        var json = c.Describe(new DateTime(2026, 12, 1), new DateTime(2026, 12, 2));
        Assert.Contains("UserAgent starts Mozilla", json);
        var v = c.RouteValues();
        Assert.Equal("UserAgent", v["F[0].Field"]);
        Assert.Equal("Mozilla", v["F[0].Value"]);
        Assert.False(v.ContainsKey("Field"));
    }

    [Fact]
    public void A_search_without_a_field_does_not_mention_one()
    {
        var c = new SearchCriteria { User = "avery@contoso.com" }.Normalized();
        Assert.Null(c.Field);
        Assert.DoesNotContain("filters", c.Describe(new DateTime(2026, 12, 1), new DateTime(2026, 12, 2)));
        Assert.False(c.RouteValues().ContainsKey("Field"));
    }
}

public class SearchDatesTests
{
    static readonly DateTime Shown = new(2026, 12, 20, 18, 36, 0);

    [Fact]
    public void A_quick_range_stands_when_the_dates_are_as_the_form_showed_them()
    {
        var q = new SearchCriteria { Range = "30d", From = Shown.AddDays(-30), To = Shown, From0 = Shown.AddDays(-30), To0 = Shown }.Normalized();
        Assert.Equal("30d", q.Range);
    }

    [Fact]
    public void Dates_typed_over_a_quick_range_are_the_ones_meant()
    {
        var q = new SearchCriteria { Range = "30d", From = new DateTime(2026, 11, 26), To = new DateTime(2026, 11, 28), From0 = Shown.AddDays(-30), To0 = Shown }.Normalized();
        Assert.Equal("custom", q.Range);
        Assert.Equal(new DateTime(2026, 11, 26), q.From);
        Assert.Equal("2026-11-26T00:00", q.RouteValues()["From"]);   // and the links of the result keep them
    }

    [Fact]
    public void A_link_with_a_quick_range_and_no_shown_dates_keeps_its_range()
    {
        Assert.Equal("7d", new SearchCriteria { Range = "7d" }.Normalized().Range);
        Assert.Equal("7d", new SearchCriteria { Range = "7d", From = Shown }.Normalized().Range);
    }
}

public class CoverageNoteTests
{
    static readonly ReportingZone Utc = ReportingZone.From("UTC");
    static readonly List<(string SourceKey, DateTime OldestUtc, DateTime NewestUtc)> Held =
    [
        ("SharePoint", new DateTime(2026, 11, 26, 5, 0, 0), new DateTime(2026, 11, 28, 9, 0, 0)),
        ("PowerBI", new DateTime(2026, 11, 26, 5, 0, 0), new DateTime(2026, 12, 20, 10, 0, 0)),
    ];
    static List<string> Notes(string? source, DateTime from, DateTime to) => AuditSearch.Pages.IndexModel.CoverageNotes(Held, source, from, to, k => k, Utc);

    [Fact]
    public void A_range_inside_what_is_held_says_nothing() =>
        Assert.Empty(Notes("SharePoint", new DateTime(2026, 11, 26, 6, 0, 0), new DateTime(2026, 11, 28, 9, 30, 0)));

    [Fact]
    public void A_range_past_the_last_record_says_where_the_records_end()
    {
        var note = Assert.Single(Notes("SharePoint", new DateTime(2026, 11, 20, 18, 36, 0), new DateTime(2026, 12, 20, 18, 36, 0)));
        Assert.Equal("SharePoint: only 2026-11-26 05:00 to 2026-11-28 09:00 of this time range is held. Nothing after 2026-11-28 09:00 is loaded yet.", note);
    }

    [Fact]
    public void A_range_with_nothing_held_says_so_and_gives_the_dates_that_are()
    {
        var note = Assert.Single(Notes("SharePoint", new DateTime(2026, 12, 19, 18, 36, 0), new DateTime(2026, 12, 20, 18, 36, 0)));
        Assert.Equal("SharePoint: nothing is held for this time range. Its records here run from 2026-11-26 05:00 to 2026-11-28 09:00.", note);
    }

    [Fact]
    public void Every_service_is_checked_when_none_is_chosen_and_one_never_loaded_is_named()
    {
        Assert.Single(Notes(null, new DateTime(2026, 12, 1), new DateTime(2026, 12, 20)));   // SharePoint only: Power BI holds those days
        Assert.Equal("Dataverse: no record is held yet.", Assert.Single(Notes("Dataverse", new DateTime(2026, 12, 1), new DateTime(2026, 12, 20))));
    }
}
