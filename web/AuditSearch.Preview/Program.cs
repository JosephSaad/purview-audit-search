using Microsoft.AspNetCore.DataProtection;
using System.Security.Claims;
using System.Text.Encodings.Web;
using AuditSearch.Infrastructure;
using AuditSearch.Preview;
using Microsoft.AspNetCore.Authentication;
using Microsoft.AspNetCore.Hosting;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.Logging;
using Microsoft.AspNetCore.Mvc.Testing;
using Microsoft.AspNetCore.TestHost;
using Microsoft.Extensions.Options;

namespace AuditSearch.Preview
{
    static class PreviewHost
    {
        static async Task Main(string[] args)
        {
            var port = args.Length > 0 && int.TryParse(args[0], out var p) ? p : 5199;
            using var factory = new PreviewFactory();
            factory.UseKestrel(port);
            factory.StartServer();
            Console.WriteLine($"Preview: http://localhost:{port}/  (sample data, signed in as {PreviewAuth.Name}, Admin). Ctrl+C stops it.");
            await Task.Delay(Timeout.Infinite);
        }
    }

    /// <summary>The site with sample data and a signed-in sample administrator. The page tests use it too.</summary>
    public sealed class PreviewFactory : WebApplicationFactory<Program>
    {
        public PreviewFactory()
        {
            /* The site's own folder, for its wwwroot: found by walking up to the repository. */
            var dir = AppContext.BaseDirectory;
            while (dir is not null && !File.Exists(Path.Combine(dir, "web", "AuditSearch", "AuditSearch.csproj"))) dir = Path.GetDirectoryName(dir);
            if (dir is null) throw new InvalidOperationException("Run the preview from inside the repository.");
            Environment.SetEnvironmentVariable("ASPNETCORE_TEST_CONTENTROOT_AUDITSEARCH", Path.Combine(dir, "web", "AuditSearch"));
        }

        protected override void ConfigureWebHost(IWebHostBuilder builder)
        {
            builder.UseEnvironment("Development");
            builder.UseSetting("AuditSearch:ConnectionString", "Server=preview;Database=none");
            builder.ConfigureTestServices(services =>
            {
                var data = PreviewData.Load();
                services.AddSingleton(data);
                services.AddSingleton<Db>(sp => new PreviewDb(data, sp.GetRequiredService<IOptions<AppOptions>>()));
                services.AddSingleton<IDirectorySource, PreviewDirectory>();
                services.AddScoped<SearchService>(sp => new PreviewSearch(data, sp.GetRequiredService<Db>(), sp.GetRequiredService<IOptions<AppOptions>>()));
                /* No database for the form keys: kept in memory for the preview's life. */
                services.AddDataProtection().UseEphemeralDataProtectionProvider();
                /* No database for background exports either: the worker is not run. */
                var worker = services.FirstOrDefault(d => d.ImplementationType == typeof(ExportWorker));
                if (worker is not null) services.Remove(worker);
                /* Signed in as one sample administrator, in place of Windows sign-in. */
                services.AddAuthentication().AddScheme<AuthenticationSchemeOptions, PreviewAuth>(PreviewAuth.SchemeName, _ => { });
                /* Windows sign-in needs Kestrel or IIS; the in-memory test server has neither, so its handler is left out of every request. */
                services.AddSingleton<IAuthenticationSchemeProvider, PreviewSchemes>();
                services.PostConfigure<AuthenticationOptions>(o =>
                {
                    o.DefaultScheme = PreviewAuth.SchemeName;
                    o.DefaultAuthenticateScheme = PreviewAuth.SchemeName;
                    o.DefaultChallengeScheme = PreviewAuth.SchemeName;
                });
            });
        }
    }

    sealed class PreviewSchemes(IOptions<AuthenticationOptions> options) : AuthenticationSchemeProvider(options)
    {
        public override async Task<IEnumerable<AuthenticationScheme>> GetRequestHandlerSchemesAsync() =>
            (await base.GetRequestHandlerSchemesAsync()).Where(s => s.Name != "Negotiate");
    }

    sealed class PreviewAuth(IOptionsMonitor<AuthenticationSchemeOptions> o, ILoggerFactory l, UrlEncoder e) : AuthenticationHandler<AuthenticationSchemeOptions>(o, l, e)
    {
        public const string SchemeName = "Preview", Name = @"CONTOSO\avery", Sid = "S-1-5-21-1-2-3-1001";

        protected override Task<AuthenticateResult> HandleAuthenticateAsync()
        {
            var id = new ClaimsIdentity([new Claim(ClaimTypes.Name, Name), new Claim(ClaimTypes.PrimarySid, Sid)], SchemeName);
            return Task.FromResult(AuthenticateResult.Success(new AuthenticationTicket(new ClaimsPrincipal(id), SchemeName)));
        }
    }
}
