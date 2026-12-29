using AuditSearch.Infrastructure;
using AuditSearch.Pages.Admin;
using Xunit;

namespace AuditSearch.Tests;

public class PlainTests
{
    [Theory]
    [InlineData("FileAccessed", "File accessed")]
    [InlineData("SharingInvitationCreated", "Sharing invitation created")]
    [InlineData("DLPRuleMatch", "DLP rule match")]
    [InlineData("BotUpdateOperation-BotPublish", "Bot update operation bot publish")]
    public void An_operation_reads_as_words(string term, string words) => Assert.Equal(words, Plain.Operation(term));

    [Theory]
    [InlineData("ClientIP", "Client IP")]
    [InlineData("AppAccessContext.ClientAppName", "App access context › Client app name")]
    [InlineData("ExtendedProperties[].Name", "Extended properties (any item) › Name")]
    [InlineData("PropertyCollection[Name=powerplatform.analytics.resource.power_app.display_name].Value", "Power app display name")]
    public void A_path_reads_as_words(string path, string words) => Assert.Equal(words, Plain.Element(path));

    [Fact]
    public void A_logged_search_reads_as_labelled_values()
    {
        var pairs = Plain.LogDetail("""{"fromUtc":"2026-12-10 04:27","source":"SharePoint","location":"https://contoso.sharepoint.com/sites/finance*","operations":["FileAccessed","FileDownloaded"]}""");
        Assert.Equal([("Start", "2026-12-10 04:27"), ("Workload", "SharePoint"), ("Place", "finance and below"), ("Activities", "FileAccessed; FileDownloaded")], pairs);
        Assert.Equal([("Found", "8,052 records"), ("Page", "2")], Plain.LogDetail("""{"found":"8052","page":2}"""));
        Assert.Equal([("Found", "1 record")], Plain.LogDetail("""{"found":"1"}"""));
        Assert.Equal([("Found", "more than 10,000 records")], Plain.LogDetail("""{"found":"more than 10000"}"""));
        Assert.Equal([(null, "viewed")], Plain.LogDetail("viewed"));
        Assert.Equal([(null, "{not json")], Plain.LogDetail("{not json"));
    }

    [Theory]
    [InlineData("https://contoso.sharepoint.com/sites/finance", "finance")]
    [InlineData("https://contoso.sharepoint.com/teams/Sales%20EMEA/Shared Documents", "Sales EMEA")]
    [InlineData("https://contoso.sharepoint.com/", "contoso.sharepoint.com")]
    [InlineData("Finance analytics", "Finance analytics")]
    public void A_place_reads_as_its_name(string location, string name) => Assert.Equal(name, Plain.Place(location));

    [Fact]
    public void A_paired_key_keeps_its_dots_in_one_level()
    {
        Assert.Equal(["P[Name=a.b.c]", "Value"], Plain.Segments("P[Name=a.b.c].Value"));
        Assert.Equal(("P", "Name", "a.b.c", "Value"), Plain.Pair("P[Name=a.b.c].Value"));
        Assert.Null(Plain.Pair("P[].Value"));
    }

    [Fact]
    public void A_missing_value_takes_its_preposition_with_it()
    {
        string? R(string n) => n switch { "User" => "ann@contoso.com", "Item" => "Budget.xlsx", _ => null };
        Assert.Equal("ann@contoso.com opened Budget.xlsx", Plain.Render("{User} opened {Item} in {Location}", R));
        Assert.Equal("", Plain.Render("{Location}", R));
    }

    const string Json = """
        {"UserId":"ann@contoso.com","SharingInformation":[{"RecipientEmail":"ben@contoso.com"},{"RecipientEmail":"cy@contoso.com"},{"RecipientEmail":"di@contoso.com"},{"RecipientEmail":"ed@contoso.com"}],
         "PropertyCollection":[{"Name":"powerplatform.analytics.resource.power_app.display_name","Value":"Expenses"},{"Name":"x","Value":"y"}],
         "AppAccessContext":{"ClientAppName":"Teams"}}
        """;

    [Fact]
    public void Values_are_read_by_path_lists_joined_pairs_matched()
    {
        Assert.Equal("Teams", Plain.JsonValue(Json, "AppAccessContext.ClientAppName"));
        Assert.Equal("ben@contoso.com, cy@contoso.com and 2 more", Plain.JsonValue(Json, "SharingInformation[].RecipientEmail"));
        Assert.Equal("Expenses", Plain.JsonValue(Json, "PropertyCollection[Name=powerplatform.analytics.resource.power_app.display_name].Value"));
        Assert.Null(Plain.JsonValue(Json, "Nope"));
        Assert.Null(Plain.JsonValue("not json", "UserId"));
    }

    [Fact]
    public void Flatten_names_every_plain_value_with_its_path()
    {
        var all = Plain.Flatten(Json);
        Assert.Contains(("AppAccessContext.ClientAppName", "Teams"), all);
        Assert.Contains(("SharingInformation[].RecipientEmail", "ed@contoso.com"), all);
    }
}

public class CatalogTests
{
    static Catalog Make() => new(
        [new InteractionRow("SharePoint", "FileDownloaded", "Files and folders", "Downloaded a file", "{User} downloaded {Item} from {Location}", true, false),
         new InteractionRow("PowerBI", "ShareReport", "Sharing and access", "Shared a report", "{User} shared the report {Item} with {field:SharingInformation[].RecipientEmail}", true, false)],
        [new FilterRow(1, "SharePoint", "Files and folders", "File type", "SourceFileExtension", "exact", 10, true, false),
         new FilterRow(2, "SharePoint", "", "Browser or app", "UserAgent", "contains", 900, true, false)],
        [new LabelRow("", "ClientIP", "IP address", false)],
        [new ValueLabelRow("", "UserType", "2", "Admin", false)]);

    [Fact]
    public void Named_operations_read_by_their_name_others_by_their_term()
    {
        var c = Make();
        Assert.Equal("Downloaded a file", c.NameOf("SharePoint", "FileDownloaded"));
        Assert.Equal("File accessed", c.NameOf("SharePoint", "FileAccessed"));
        Assert.Equal("Downloaded a file", c.NameOf("SharePoint", "FileDownloaded"));
        Assert.Equal(Catalog.OtherCategory, c.CategoryOf("PowerBI", "FileDownloaded"));   // keyed by source and operation
    }

    [Fact]
    public void Labels_and_coded_values_read_in_words()
    {
        var c = Make();
        Assert.Equal("IP address", c.LabelOf("SharePoint", "ClientIP"));
        Assert.Equal("Site url", c.LabelOf("SharePoint", "SiteUrl"));
        Assert.Equal("Admin", c.ValueOf("SharePoint", "UserType", "2"));
        Assert.Equal("7", c.ValueOf("SharePoint", "UserType", "7"));
    }

    [Fact]
    public void A_kind_offers_its_own_filters_first_then_the_services()
    {
        var f = Make().FiltersFor("SharePoint", "Files and folders");
        Assert.Equal(["File type", "Browser or app"], f.Select(x => x.Label));
        Assert.Equal(["Browser or app"], Make().FiltersFor("SharePoint", "Sharing and access").Select(x => x.Label));
    }

    [Fact]
    public void A_result_reads_as_its_sentence()
    {
        var c = Make();
        var row = new AuditRow { SourceKey = "SharePoint", Operation = "FileDownloaded", UserId = "ann@contoso.com", ItemName = "Budget.xlsx" };
        Assert.Equal("ann@contoso.com downloaded Budget.xlsx", c.Sentence(row));
        var share = new AuditRow { SourceKey = "PowerBI", Operation = "ShareReport", UserId = "ann@contoso.com", ItemName = "Sales",
                                   AuditData = """{"SharingInformation":[{"RecipientEmail":"ben@contoso.com"}]}""" };
        Assert.Equal("ann@contoso.com shared the report Sales with ben@contoso.com", c.Sentence(share));
        Assert.Equal("Someone used an anyone link", Plain.Render("Someone used an anyone link {Item}", _ => "x")[..27]);
        var other = new AuditRow { SourceKey = "SharePoint", Operation = "FileAccessed", UserId = "ann@contoso.com", ObjectId = "https://contoso.sharepoint.com/sites/x/Plan%20A.docx" };
        Assert.Equal("ann@contoso.com: file accessed · Plan A.docx", c.Sentence(other));
    }

    [Theory]
    [InlineData("{User} did {Item}", null)]
    [InlineData("{field:A.B[].C}", null)]
    [InlineData("{Who}", "not something")]
    [InlineData("{User", "no }")]
    public void A_sentence_names_only_what_it_can(string sentence, string? problem)
    {
        var p = InteractionsModel.SentenceProblem(sentence);
        if (problem is null) Assert.Null(p); else Assert.Contains(problem, p);
    }
}

public class CriteriaTests
{
    [Fact]
    public void A_kind_brings_its_service_and_empty_rows_are_dropped()
    {
        var q = new SearchCriteria { Kind = "SharePoint|Sharing and access", F = [new() { Field = " SiteUrl ", Op = "STARTS", Value = "https://x" }, new()] }.Normalized();
        Assert.Equal("SharePoint", q.Source);
        Assert.Equal("Sharing and access", q.Category);
        var f = Assert.Single(q.F);
        Assert.Equal(("SiteUrl", "starts"), (f.Field, f.Op));
        Assert.Contains("\"field\":\"SiteUrl\"", q.FiltersJson());
    }

    [Fact]
    public void A_kind_of_another_service_is_dropped()
    {
        var q = new SearchCriteria { Source = "PowerBI", Kind = "SharePoint|Lists" }.Normalized();
        Assert.Null(q.Kind);
        Assert.Equal("PowerBI", q.Source);
    }

    [Fact]
    public void An_old_field_link_reads_as_a_refine_row()
    {
        var q = new SearchCriteria { Source = "SharePoint", Field = "UserAgent", FieldValue = "Mozilla*" }.Normalized();
        var f = Assert.Single(q.F);
        Assert.Equal(("UserAgent", "starts", "Mozilla"), (f.Field, f.Op, f.Value));
    }

    [Fact]
    public void The_route_repeats_lists_and_rows_by_index()
    {
        var d = new SearchCriteria { Range = "7d", Ops = ["A", "B"], F = [new() { Field = "X", Op = "is", Value = "1" }] }.RouteValues();
        Assert.Equal("7d", d["Range"]);
        Assert.Equal("B", d["Ops[1]"]);
        Assert.Equal("X", d["F[0].Field"]);
        Assert.False(d.ContainsKey("From"));
    }
}

public class QuestionTests
{
    /// <summary>The shipped catalog's activities, read from the SQL script's seed rows: (source, operation, kind).</summary>
    static List<(string Source, string Operation, string Kind)> Shipped()
    {
        var dir = AppContext.BaseDirectory;
        while (dir is not null && !File.Exists(Path.Combine(dir, "sql", "Create-AuditSearchCatalog.sql"))) dir = Path.GetDirectoryName(dir);
        Assert.NotNull(dir);
        var sql = File.ReadAllText(Path.Combine(dir!, "sql", "Create-AuditSearchCatalog.sql"));
        return System.Text.RegularExpressions.Regex.Matches(sql, @"^\('([A-Za-z]+)', '([^']+)', N'([^']+)', N'", System.Text.RegularExpressions.RegexOptions.Multiline)
            .Select(m => (m.Groups[1].Value, m.Groups[2].Value, m.Groups[3].Value)).ToList();
    }

    [Fact]
    public void Every_common_question_names_shipped_activities_of_its_kind()
    {
        var shipped = Shipped();
        Assert.True(shipped.Count >= 200);
        foreach (var q in Questions.All)
        {
            var s = q.Search.Normalized();
            Assert.NotNull(s.Source);
            Assert.True(s.Ops.Count > 0 || s.Category is not null, q.Title);
            foreach (var op in s.Ops)
            {
                var row = shipped.Where(x => x.Source == s.Source && x.Operation == op).ToList();
                Assert.True(row.Count == 1, $"{q.Title}: {s.Source}/{op} is not in the catalog");
                if (s.Category is not null) Assert.True(row[0].Kind == s.Category, $"{q.Title}: {op} is not of the kind {s.Category}");
            }
            if (s.Category is not null) Assert.Contains(shipped, x => x.Source == s.Source && x.Kind == s.Category);
            Assert.Contains(s.RouteValues(), kv => kv.Key == "Range");
        }
    }
}
