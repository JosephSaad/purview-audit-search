using Microsoft.AspNetCore.DataProtection;
using AuditSearch.Infrastructure;
using Microsoft.AspNetCore.Authentication.Negotiate;
using Microsoft.AspNetCore.Authorization;

var builder = WebApplication.CreateBuilder(args);

builder.Services.Configure<AppOptions>(builder.Configuration.GetSection(AppOptions.Section));

/* Windows sign-in. Under IIS the handler defers to IIS Windows authentication; under Kestrel on Windows it
   negotiates itself. Every page needs a signed-in user: there is no anonymous page. */
builder.Services.AddAuthentication(NegotiateDefaults.AuthenticationScheme).AddNegotiate();
builder.Services.AddAuthorization(o => o.FallbackPolicy = new AuthorizationPolicyBuilder().RequireAuthenticatedUser().Build());

builder.Services.AddHttpContextAccessor();
builder.Services.AddSingleton<Db>();
builder.Services.AddScoped<ViewerService>();
/* Who reports to whom, from Active Directory: asked only when an organization has been granted. */
builder.Services.AddSingleton<IDirectorySource, ActiveDirectorySource>();
builder.Services.AddSingleton<OrgDirectory>();
builder.Services.AddScoped<AccessLog>();
builder.Services.AddScoped<SearchService>();
builder.Services.AddScoped<AdminData>();
builder.Services.AddScoped<CatalogService>();
builder.Services.AddSingleton<CatalogCache>();
builder.Services.AddScoped<ExportJobs>();
/* Background exports (My exports): one at a time on each web server. */
builder.Services.AddHostedService<ExportWorker>();
/* The keys behind the anti-forgery tokens are kept in the database, so a recycle or a second web server does not
   make every open page's form fail. */
builder.Services.AddDataProtection().SetApplicationName("PurviewAuditSearch");
builder.Services.AddOptions<Microsoft.AspNetCore.DataProtection.KeyManagement.KeyManagementOptions>()
    .Configure<IServiceProvider>((o, sp) => o.XmlRepository = new SqlKeyStore(sp.GetRequiredService<Db>()));
/* Every form post is checked for its anti-forgery token. */
builder.Services.AddRazorPages(o => o.Conventions.ConfigureFilter(new Microsoft.AspNetCore.Mvc.AutoValidateAntiforgeryTokenAttribute()));

var app = builder.Build();

if (!app.Environment.IsDevelopment())
{
    app.UseExceptionHandler("/Error");
    app.UseHsts();
}

/* Everything the pages need comes from this site: no CDN, no script at all, no inline style. Nothing is cached by
   a browser or a proxy: every page names people and what they did. */
app.Use(async (context, next) =>
{
    var h = context.Response.Headers;
    h.ContentSecurityPolicy = "default-src 'self'; script-src 'none'; style-src 'self'; img-src 'self' data:; frame-ancestors 'none'; base-uri 'self'; form-action 'self'";
    h.XContentTypeOptions = "nosniff";
    h["Referrer-Policy"] = "no-referrer";
    h["X-Frame-Options"] = "DENY";
    h.CacheControl = "no-store";
    await next();
});

app.UseHttpsRedirection();
app.UseStaticFiles();
/* A page or an export whose access-log row could not be written is not served (AccessLog): 503, and why. */
app.Use(async (ctx, next) =>
{
    try { await next(); }
    catch (AccessLogUnavailableException) when (!ctx.Response.HasStarted)
    {
        ctx.Response.Headers.Remove("Content-Disposition");
        ctx.Response.StatusCode = StatusCodes.Status503ServiceUnavailable;
        ctx.Response.ContentType = "text/plain; charset=utf-8";
        await ctx.Response.WriteAsync(AccessLogUnavailableException.Message503);
    }
});
app.UseRouting();
app.UseAuthentication();
app.UseAuthorization();
app.MapRazorPages();
app.MapGet("/admin", () => Results.Redirect("~/Admin/Health"));

app.Run();

/// <summary>For the tests.</summary>
public partial class Program;
