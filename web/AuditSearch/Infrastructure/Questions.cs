namespace AuditSearch.Infrastructure;

/// <summary>A question people often ask of these records, as the search that answers it.</summary>
public sealed record Question(string Title, string Why, SearchCriteria Search);

/// <summary>
/// The common questions the search page offers as one-click starting points. Each is an ordinary search: it opens
/// filled in, and everything about it can be changed before or after it runs. Operations a tenant does not have
/// simply match nothing.
/// </summary>
public static class Questions
{
    static SearchCriteria S(string range, string source, string? kind, string[] ops, params FilterInput[] filters) => new()
    {
        Range = range, Source = source, Kind = kind is null ? null : $"{source}|{kind}", Ops = [.. ops], F = [.. filters],
    };

    public static readonly IReadOnlyList<Question> All =
    [
        new("Files shared with guests", "Sharing with people outside the organization, last 7 days",
            S("7d", "SharePoint", "Sharing and access", ["SharingSet", "SharingInvitationCreated", "AddedToSecureLink"],
              new FilterInput { Field = "TargetUserOrGroupType", Op = "is", Value = "Guest" })),
        new("\"Anyone\" links created", "Links that open a file without signing in, last 30 days",
            S("30d", "SharePoint", "Sharing and access", ["AnonymousLinkCreated", "AnonymousLinkUpdated"])),
        new("Files downloaded or synced", "Copies taken out of SharePoint, last 24 hours",
            S("24h", "SharePoint", null, ["FileDownloaded", "FileSyncDownloadedFull"])),
        new("Files deleted for good", "Past the second-stage recycle bin, last 30 days",
            S("30d", "SharePoint", null, ["FileDeletedSecondStageRecycleBin", "SitePermanentlyDeleted"])),
        new("Site admins and permissions changed", "Who gained control of a site, last 30 days",
            S("30d", "SharePoint", "Sites and permissions", ["SiteCollectionAdminAdded", "SitePermissionsModified", "SharingInheritanceBroken"])),
        new("Sensitivity labels removed", "Protection taken off files, last 30 days",
            S("30d", "SharePoint", "Labels and policy", ["FileSensitivityLabelRemoved", "SensitivityLabelRemoved"])),
        new("Malware found in files", "Files SharePoint flagged, last 30 days",
            S("30d", "SharePoint", "Files and folders", ["FileMalwareDetected"])),
        new("Power BI data exported", "Exports, Analyze in Excel and outside tools, last 7 days",
            S("7d", "PowerBI", "Exports", [])),
        new("Power BI reports made public", "Publish to web, last 180 days",
            S("180d", "PowerBI", "Sharing and access", ["PublishToWebReport"])),
        new("Data loss prevention matches", "Power BI items a DLP rule matched, last 30 days",
            S("30d", "PowerBI", "Labels and policy", ["DLPRuleMatch"])),
    ];
}
