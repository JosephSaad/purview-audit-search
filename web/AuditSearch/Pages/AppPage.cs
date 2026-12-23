using AuditSearch.Infrastructure;
using Microsoft.AspNetCore.Mvc;
using Microsoft.AspNetCore.Mvc.Filters;
using Microsoft.AspNetCore.Mvc.RazorPages;

namespace AuditSearch.Pages;

/// <summary>
/// Every page derives from this. Before any handler runs it resolves the viewer and applies the page's rule
/// (<see cref="AdminOnly"/>, else may-search); a viewer it refuses is logged as Denied and sent to the page that says
/// so. Handlers therefore never run for someone who may not see the page, GET or POST.
/// </summary>
public abstract class AppPage : PageModel
{
    /// <summary>An Admin page. Otherwise the page is for anyone who may search.</summary>
    protected virtual bool AdminOnly => false;
    /// <summary>The refusal page itself, open to anyone signed in.</summary>
    protected virtual bool OpenToAll => false;

    public Viewer Viewer { get; private set; } = null!;
    public ReportingZone Zone { get; private set; } = ReportingZone.From(null);

    protected T Service<T>() where T : notnull => HttpContext.RequestServices.GetRequiredService<T>();
    protected AccessLog Log => Service<AccessLog>();
    protected string PathAndQuery => HttpContext.Request.Path + HttpContext.Request.QueryString;

    public override async Task OnPageHandlerExecutionAsync(PageHandlerExecutingContext context, PageHandlerExecutionDelegate next)
    {
        Viewer = await Service<ViewerService>().GetAsync();
        ViewData["Viewer"] = Viewer;
        var allowed = OpenToAll || (AdminOnly ? AccessRules.MayAdminister(Viewer.Roles) : AccessRules.MaySearch(Viewer.Roles));
        if (!allowed)
        {
            await Log.WriteAsync(Viewer, AccessLog.Denied, PathAndQuery, (AdminOnly ? "needs Admin" : "needs Searcher, Researcher or Admin")
                + (Viewer.LineIncomplete ? "; Active Directory did not give everyone above this person, so a grant to an organization may be missed" : ""));
            context.Result = new RedirectToPageResult("/NoAccess");
            return;
        }
        if (!OpenToAll && CrossSiteSubrequest(HttpContext.Request))
        {
            /* Windows sign-in goes with any request the browser sends, so another site's <img> or script could make a
               reviewer run a search or an export, logged under their name. The browser says where a request came from. */
            await Log.WriteAsync(Viewer, AccessLog.Denied, PathAndQuery, "request from another site");
            context.Result = new ContentResult { StatusCode = 403, ContentType = "text/plain", Content = "Refused: this request came from another site. Open Purview Audit Search and run it there." };
            return;
        }
        if (!OpenToAll) Zone = await Service<AdminData>().ZoneAsync();
        await next();
    }

    /// <summary>
    /// A request another site made: an image, script, frame or fetch, or any export. A person following a link from
    /// mail or another site to a search or a record (a top-level navigation) still gets the page. Browsers that send
    /// no Sec-Fetch headers are let through.
    /// </summary>
    public static bool CrossSiteSubrequest(HttpRequest request)
    {
        var site = request.Headers["Sec-Fetch-Site"].ToString();
        if (site is not ("cross-site" or "same-site")) return false;
        if (request.Query["handler"].ToString() is { } h && (h.Equals("Export", StringComparison.OrdinalIgnoreCase) || h.Equals("Download", StringComparison.OrdinalIgnoreCase))) return true;
        return request.Headers["Sec-Fetch-Mode"].ToString() != "navigate" || request.Headers["Sec-Fetch-Dest"].ToString() is not ("document" or "");
    }
}
