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
            await Log.WriteAsync(Viewer, AccessLog.Denied, PathAndQuery, AdminOnly ? "needs Admin" : "needs Searcher or Admin");
            context.Result = new RedirectToPageResult("/NoAccess");
            return;
        }
        if (!OpenToAll) Zone = await Service<AdminData>().ZoneAsync();
        await next();
    }
}
