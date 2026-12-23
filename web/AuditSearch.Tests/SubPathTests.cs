using System.Net;
using System.Text.RegularExpressions;
using AuditSearch.Preview;
using Microsoft.AspNetCore.Builder;
using Microsoft.AspNetCore.Hosting;
using Microsoft.AspNetCore.TestHost;
using Microsoft.Extensions.DependencyInjection;
using Xunit;

namespace AuditSearch.Tests;

/// <summary>The site as an application under another IIS site, at /auditsearch: nothing it links or redirects to may leave that path.</summary>
public class SubPathTests
{
    const string Base = "/auditsearch";

    sealed class UnderBase : IStartupFilter
    {
        public Action<IApplicationBuilder> Configure(Action<IApplicationBuilder> next) => app => { app.UsePathBase(Base); next(app); };
    }

    static async Task<string> StaysAsync(HttpClient c, string path)
    {
        var page = await c.GetAsync(Base + path);
        Assert.Equal(path == "/NoAccess" ? HttpStatusCode.Forbidden : HttpStatusCode.OK, page.StatusCode);   // that page answers 403 on purpose
        var html = await page.Content.ReadAsStringAsync();
        foreach (Match m in Regex.Matches(html, @"\b(?:href|src|action)=""([^""]*)"""))
        {
            var to = WebUtility.HtmlDecode(m.Groups[1].Value);
            Assert.True(to.Length == 0 || to[0] is '?' or '#' || to == Base || to.StartsWith(Base + "/") || to.StartsWith(Base + "?"), $"{path} links to {to}");
        }
        return html;
    }

    [Fact]
    public async Task Every_link_form_and_redirect_stays_under_the_sites_own_path()
    {
        using var preview = new PreviewFactory();
        using var site = preview.WithWebHostBuilder(b => b.ConfigureTestServices(s => s.AddTransient<IStartupFilter, UnderBase>()));
        var c = site.CreateClient(new() { AllowAutoRedirect = false });

        var results = await StaysAsync(c, "/?run=1&Range=7d&Source=SharePoint");
        foreach (var page in new[] { "/", "/Exports", "/NoAccess", "/Admin/Health", "/Admin/Sources", "/Admin/Interactions", "/Admin/Fields", "/Admin/Access", "/Admin/Log" })
            await StaysAsync(c, page);
        var record = WebUtility.HtmlDecode(Regex.Match(results, @"href=""([^""]*/Record\?[^""]*)""").Groups[1].Value);
        await StaysAsync(c, record[Base.Length..]);
        Assert.Equal(Base + "/Admin/Health", (await c.GetAsync(Base + "/admin")).Headers.Location?.ToString());

        // Save the search, land on it, open it from the list, delete it.
        var token = Regex.Match(results, @"name=""__RequestVerificationToken"" type=""hidden"" value=""([^""]+)""").Groups[1].Value;
        async Task<string> Post(string handler, params (string, string)[] fields)
        {
            var r = await c.PostAsync($"{Base}/?handler={handler}", new FormUrlEncodedContent(
                fields.Append(("__RequestVerificationToken", token)).Select(f => new KeyValuePair<string, string>(f.Item1, f.Item2))));
            Assert.Equal(HttpStatusCode.Redirect, r.StatusCode);
            return r.Headers.Location!.ToString();
        }
        const string query = "?run=1&Range=7d&Source=SharePoint";
        Assert.Equal($"{Base}/{query}", await Post("Save", ("name", "Under a path"), ("query", query)));
        var saved = await StaysAsync(c, "/");
        var link = WebUtility.HtmlDecode(Regex.Match(saved, @"href=""([^""]*)"">Under a path</a>").Groups[1].Value);
        Assert.Equal($"{Base}/{query}", link);
        Assert.Equal(HttpStatusCode.OK, (await c.GetAsync(link)).StatusCode);
        Assert.StartsWith(Base, await Post("DeleteSaved", ("id", "1")));
    }
}
