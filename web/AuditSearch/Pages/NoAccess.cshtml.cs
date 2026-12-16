namespace AuditSearch.Pages;

/// <summary>Where a refused viewer lands. Answers 403. The refusal itself was logged by the page that refused.</summary>
public sealed class NoAccessModel : AppPage
{
    protected override bool OpenToAll => true;
    public void OnGet() => Response.StatusCode = StatusCodes.Status403Forbidden;
}
