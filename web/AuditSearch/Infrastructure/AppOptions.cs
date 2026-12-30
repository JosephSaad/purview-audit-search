namespace AuditSearch.Infrastructure;

/// <summary>The site's configuration file (appsettings.json, section AuditSearch). Everything else is a row in the database.</summary>
public sealed class AppOptions
{
    public const string Section = "AuditSearch";

    public string ConnectionString { get; set; } = "";

    /// <summary>
    /// The first administrators, as DOMAIN\name: the way in before any grant exists, and the way back in when grants
    /// go wrong. They hold Admin whatever the database says.
    /// </summary>
    public string[] BootstrapAdmins { get; set; } = [];

    /// <summary>How long one search may run before the page says to narrow it.</summary>
    public int SearchTimeoutSeconds { get; set; } = 60;

    /// <summary>The most rows one CSV export holds (1 to 1,000,000). The export says so when it stops there.</summary>
    public int MaxExportRows { get; set; } = 1_000_000;

    /// <summary>
    /// The most rows one CSV export with the raw JSON holds (1 to 25,000, and never more than MaxExportRows). A row
    /// with its JSON is several kilobytes, so the file is many times larger than the summary's.
    /// </summary>
    public int MaxExportRawRows { get; set; } = 25_000;

    /// <summary>
    /// A search for text anywhere in the address, or with a refine row, reads every record of its time range. When
    /// the range holds this many records or more, the page says so first and offers to run it in the background,
    /// in place of running it and timing out. 0: never; the search always runs on the page.
    /// </summary>
    public long BackgroundSearchRecords { get; set; } = 150_000_000;

    /// <summary>
    /// A search that found this many records or more is exported in the background: the page offers that in place of
    /// the direct download, which holds the page's request for as long as the file takes to write. 0: never; the
    /// direct download is always offered. The results page counts up to this number (between 10,000 and 500,000), so
    /// over 500,000 it acts at 500,001.
    /// </summary>
    public long BackgroundExportRows { get; set; } = 100_000;

    /// <summary>
    /// The longest time range a keyword search may have, in days (1 to 180). A keyword is looked for in the whole of
    /// every record of the time range that the other filters leave, which no index helps, so it runs only as a
    /// background export and only over a time range this long or shorter.
    /// </summary>
    public int KeywordSearchMaxDays { get; set; } = 31;

    /// <summary>How long one background export may run (My exports). The page's own limit does not apply to it.</summary>
    public int BackgroundExportTimeoutSeconds { get; set; } = 3600;

    /// <summary>How many hours a background export's file is kept for its owner to download.</summary>
    public int ExportKeepHours { get; set; } = 24;
}
