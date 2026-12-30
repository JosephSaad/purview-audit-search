/*
    Purview Audit Search - the catalog: Purview's terms in plain language
    ------------------------------------------------------------------------
    Idempotent. Run after Create-AuditSearchSchema.sql and before
    Create-AuditSearchAppSchema.sql (which grants the site its use).

      app.Interaction        each Purview operation of each source as people
                             say it: FileAccessed is "Opened a file", in the
                             category "Files and folders", and a sentence for
                             a result row: "{User} opened {Item} in {Location}".
      app.InteractionFilter  the filters each category offers, in plain
                             language ("Shared with"), each the shredded value
                             it reads (TargetUserOrGroupName).
      app.FieldLabel         a plain name for a shredded value (ClientIP is
                             "IP address"). A value with none is named from
                             its path by the site (AppAccessContext.ClientAppName
                             reads "App access context › Client app name").
      app.SavedSearch        a person's saved searches, by their SID.

    The rows below are the shipped catalog. A run adds the rows it does not
    have and refreshes the ones nobody has edited; a row an administrator
    changed in Admin > Interactions (Edited = 1) is kept as it is. Rows are
    never deleted here.

    The operation names come from Microsoft's published activity lists. A row
    marked Confirmed = 0 could not be matched to one and is a hypothesis: the
    first loads show which operations really arrive (Admin > Interactions
    lists every operation held, catalogued or not).

    A row marked Hidden = 1 names an activity the site's lists leave out: it
    is not offered to tick or to narrow by, and its records are still found,
    shown under its name and searched by operation name. Shipped so for the
    web calls of Power Platform connectors.
*/
SET NOCOUNT ON;

IF SCHEMA_ID(N'app') IS NULL
    EXEC (N'CREATE SCHEMA app AUTHORIZATION dbo;');
GO

IF OBJECT_ID(N'app.Interaction', N'U') IS NULL
    CREATE TABLE app.Interaction
    (
        SourceKey  VARCHAR(32)     NOT NULL,
        Operation  VARCHAR(128)    NOT NULL,   -- as Purview writes it, matched exactly
        Category   NVARCHAR(100)   NOT NULL,
        Name       NVARCHAR(200)   NOT NULL,   -- "Opened a file"
        Sentence   NVARCHAR(400)   NULL,       -- {User} {Item} {Location} {field:Element}
        Confirmed  BIT             NOT NULL CONSTRAINT DF_Interaction_Confirmed DEFAULT (1),
        Edited     BIT             NOT NULL CONSTRAINT DF_Interaction_Edited DEFAULT (0),
        UpdatedUtc DATETIME2(0)    NOT NULL CONSTRAINT DF_Interaction_Updated DEFAULT (SYSUTCDATETIME()),
        UpdatedBy  NVARCHAR(256)   NOT NULL CONSTRAINT DF_Interaction_By DEFAULT (N'catalog'),
        CONSTRAINT PK_Interaction PRIMARY KEY (SourceKey, Operation)
    );
GO
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE object_id = OBJECT_ID(N'app.Interaction') AND name = N'IX_Interaction_Category')
    CREATE INDEX IX_Interaction_Category ON app.Interaction (SourceKey, Category) INCLUDE (Name);
GO
/*  Left out of the lists the site offers (the activities of a kind to tick, the activities to narrow results by):
    for an activity that is a machine's, in numbers that push people's activities off the list. The records are
    untouched: they are found by any search that matches them, read under the activity's name, and can be searched
    by operation name. To leave the records themselves out, use an exclusion rule (Admin > Sources). */
IF COL_LENGTH(N'app.Interaction', N'Hidden') IS NULL
    ALTER TABLE app.Interaction ADD Hidden BIT NOT NULL CONSTRAINT DF_Interaction_Hidden DEFAULT (0);
GO

IF OBJECT_ID(N'app.InteractionFilter', N'U') IS NULL
    CREATE TABLE app.InteractionFilter
    (
        FilterId   INT IDENTITY(1,1) NOT NULL CONSTRAINT PK_InteractionFilter PRIMARY KEY,
        SourceKey  VARCHAR(32)     NOT NULL,
        Category   NVARCHAR(100)   NOT NULL,   -- '' offers it for every category of the source
        Label      NVARCHAR(100)   NOT NULL,   -- "Shared with"
        Element    NVARCHAR(1200)  COLLATE Latin1_General_100_BIN2 NOT NULL,   -- the shredded value it reads (audit.ShredField.Element)
        Match      VARCHAR(16)     NOT NULL CONSTRAINT CK_InteractionFilter_Match CHECK (Match IN ('exact', 'prefix', 'contains', 'number', 'date')),
        SortOrder  INT             NOT NULL CONSTRAINT DF_InteractionFilter_Sort DEFAULT (100),
        Confirmed  BIT             NOT NULL CONSTRAINT DF_InteractionFilter_Confirmed DEFAULT (1),
        Edited     BIT             NOT NULL CONSTRAINT DF_InteractionFilter_Edited DEFAULT (0),
        Hidden     BIT             NOT NULL CONSTRAINT DF_InteractionFilter_Hidden DEFAULT (0),   -- taken off the form by an admin: kept, so a re-run does not bring it back
        CONSTRAINT UX_InteractionFilter UNIQUE (SourceKey, Category, Label)
    );
GO

IF OBJECT_ID(N'app.FieldLabel', N'U') IS NULL
    CREATE TABLE app.FieldLabel
    (
        SourceKey   VARCHAR(32)     NOT NULL,   -- '' for every source
        Element     NVARCHAR(1200)  COLLATE Latin1_General_100_BIN2 NOT NULL,
        ElementHash AS CAST(HASHBYTES('SHA2_256', Element) AS BINARY(32)) PERSISTED,
        Label       NVARCHAR(200)   NOT NULL,
        Edited      BIT             NOT NULL CONSTRAINT DF_FieldLabel_Edited DEFAULT (0),
        CONSTRAINT PK_FieldLabel PRIMARY KEY (SourceKey, ElementHash)
    );
GO

/* A coded value in plain language: UserType 2 is "Admin", ItemType Web is "Subsite". */
IF OBJECT_ID(N'app.ValueLabel', N'U') IS NULL
    CREATE TABLE app.ValueLabel
    (
        SourceKey   VARCHAR(32)     NOT NULL,   -- '' for every source
        Element     NVARCHAR(1200)  COLLATE Latin1_General_100_BIN2 NOT NULL,
        ElementHash AS CAST(HASHBYTES('SHA2_256', Element) AS BINARY(32)) PERSISTED,
        Value       NVARCHAR(200)   COLLATE Latin1_General_100_BIN2 NOT NULL,
        Label       NVARCHAR(200)   NOT NULL,
        Edited      BIT             NOT NULL CONSTRAINT DF_ValueLabel_Edited DEFAULT (0),
        CONSTRAINT PK_ValueLabel PRIMARY KEY (SourceKey, ElementHash, Value)
    );
GO

IF OBJECT_ID(N'app.SavedSearch', N'U') IS NULL
    CREATE TABLE app.SavedSearch
    (
        SavedSearchId INT IDENTITY(1,1) NOT NULL CONSTRAINT PK_SavedSearch PRIMARY KEY,
        OwnerSid      VARCHAR(184)    NOT NULL,   -- the person's SID: a saved search is theirs alone
        Name          NVARCHAR(100)   NOT NULL,
        Query         NVARCHAR(4000)  NOT NULL,   -- the search's query string, as its link carries it
        CreatedUtc    DATETIME2(0)    NOT NULL CONSTRAINT DF_SavedSearch_Created DEFAULT (SYSUTCDATETIME()),
        CONSTRAINT UX_SavedSearch UNIQUE (OwnerSid, Name)
    );
GO

/* ---- The shipped catalog ------------------------------------------------- */

DECLARE @interaction TABLE (SourceKey VARCHAR(32) NOT NULL, Operation VARCHAR(128) NOT NULL, Category NVARCHAR(100) NOT NULL,
                            Name NVARCHAR(200) NOT NULL, Sentence NVARCHAR(400) NULL, Confirmed BIT NOT NULL,
                            PRIMARY KEY (SourceKey, Operation));
INSERT INTO @interaction (SourceKey, Operation, Category, Name, Sentence, Confirmed) VALUES
('SharePoint', 'FileAccessed', N'Files and folders', N'Opened a file', N'{User} opened {Item} in {Location}', 1),
('SharePoint', 'FileAccessedExtended', N'Files and folders', N'Kept a file open', N'{User} kept working in {Item}', 1),
('SharePoint', 'FilePreviewed', N'Files and folders', N'Previewed a file', N'{User} previewed {Item}', 1),
('SharePoint', 'FileDownloaded', N'Files and folders', N'Downloaded a file', N'{User} downloaded {Item} from {Location}', 1),
('SharePoint', 'FileUploaded', N'Files and folders', N'Uploaded a file', N'{User} uploaded {Item} to {field:SourceRelativeUrl}', 1),
('SharePoint', 'FileModified', N'Files and folders', N'Edited a file', N'{User} edited {Item}', 1),
('SharePoint', 'FileModifiedExtended', N'Files and folders', N'Kept editing a file', N'{User} kept editing {Item}', 1),
('SharePoint', 'FileDeleted', N'Files and folders', N'Deleted a file', N'{User} deleted {Item} from {field:SourceRelativeUrl}', 1),
('SharePoint', 'FileRecycled', N'Files and folders', N'Sent a file to the recycle bin', N'{User} sent {Item} to the recycle bin', 1),
('SharePoint', 'FileDeletedFirstStageRecycleBin', N'Files and folders', N'Deleted a file from the recycle bin', N'{User} deleted {Item} from the recycle bin', 1),
('SharePoint', 'FileDeletedSecondStageRecycleBin', N'Files and folders', N'Permanently deleted a file', N'{User} permanently deleted {Item}', 1),
('SharePoint', 'FileRestored', N'Files and folders', N'Restored a file', N'{User} restored {Item}', 1),
('SharePoint', 'FileMoved', N'Files and folders', N'Moved a file', N'{User} moved {Item} to {field:DestinationRelativeUrl}', 1),
('SharePoint', 'FileRenamed', N'Files and folders', N'Renamed a file', N'{User} renamed {Item} to {field:DestinationFileName}', 1),
('SharePoint', 'FileCopied', N'Files and folders', N'Copied a file', N'{User} copied {Item} to {field:DestinationRelativeUrl}', 1),
('SharePoint', 'FileCheckedOut', N'Files and folders', N'Checked out a file', N'{User} checked out {Item}', 1),
('SharePoint', 'FileCheckedIn', N'Files and folders', N'Checked in a file', N'{User} checked in {Item}', 1),
('SharePoint', 'FileCheckOutDiscarded', N'Files and folders', N'Discarded a checkout', N'{User} discarded the checkout of {Item}', 1),
('SharePoint', 'FileMalwareDetected', N'Files and folders', N'Malware found in a file', N'Malware was detected in {Item} in {Location}', 1),
('SharePoint', 'FolderCreated', N'Files and folders', N'Created a folder', N'{User} created the folder {Item}', 1),
('SharePoint', 'FolderModified', N'Files and folders', N'Changed a folder', N'{User} changed the folder {Item}', 1),
('SharePoint', 'FolderRenamed', N'Files and folders', N'Renamed a folder', N'{User} renamed the folder {Item} to {field:DestinationFileName}', 1),
('SharePoint', 'FolderMoved', N'Files and folders', N'Moved a folder', N'{User} moved the folder {Item} to {field:DestinationRelativeUrl}', 1),
('SharePoint', 'FolderCopied', N'Files and folders', N'Copied a folder', N'{User} copied the folder {Item} to {field:DestinationRelativeUrl}', 1),
('SharePoint', 'FolderDeleted', N'Files and folders', N'Deleted a folder', N'{User} deleted the folder {Item}', 1),
('SharePoint', 'FolderRecycled', N'Files and folders', N'Sent a folder to the recycle bin', N'{User} sent the folder {Item} to the recycle bin', 1),
('SharePoint', 'FolderRestored', N'Files and folders', N'Restored a folder', N'{User} restored the folder {Item}', 1),
('SharePoint', 'SharingSet', N'Sharing and access', N'Shared a file, folder or site', N'{User} shared {Item} with {field:TargetUserOrGroupName}', 1),
('SharePoint', 'SharingRevoked', N'Sharing and access', N'Stopped sharing', N'{User} stopped sharing {Item} with {field:TargetUserOrGroupName}', 1),
('SharePoint', 'SharingInvitationCreated', N'Sharing and access', N'Invited an outside person', N'{User} invited {field:TargetUserOrGroupName} to {Item}', 1),
('SharePoint', 'SharingInvitationAccepted', N'Sharing and access', N'Accepted a sharing invitation', N'{User} accepted an invitation to {Item}', 1),
('SharePoint', 'SharingInvitationRevoked', N'Sharing and access', N'Withdrew a sharing invitation', N'{User} withdrew an invitation to {Item}', 1),
('SharePoint', 'SharingInvitationBlocked', N'Sharing and access', N'Sharing invitation blocked', N'An invitation from {User} to {Item} was blocked', 1),
('SharePoint', 'AnonymousLinkCreated', N'Sharing and access', N'Created an "anyone" link', N'{User} created an anyone-with-the-link link to {Item}', 1),
('SharePoint', 'AnonymousLinkUsed', N'Sharing and access', N'Used an "anyone" link', N'Someone used an anyone link to open {Item}', 1),
('SharePoint', 'AnonymousLinkUpdated', N'Sharing and access', N'Changed an "anyone" link', N'{User} changed the anyone link to {Item}', 1),
('SharePoint', 'AnonymousLinkRemoved', N'Sharing and access', N'Removed an "anyone" link', N'{User} removed the anyone link to {Item}', 1),
('SharePoint', 'CompanyLinkCreated', N'Sharing and access', N'Created an organization-wide link', N'{User} created a people-in-your-organization link to {Item}', 1),
('SharePoint', 'CompanyLinkUsed', N'Sharing and access', N'Used an organization-wide link', N'{User} used an organization link to open {Item}', 1),
('SharePoint', 'CompanyLinkRemoved', N'Sharing and access', N'Removed an organization-wide link', N'{User} removed the organization link to {Item}', 1),
('SharePoint', 'SecureLinkCreated', N'Sharing and access', N'Created a specific-people link', N'{User} created a specific-people link to {Item}', 1),
('SharePoint', 'AddedToSecureLink', N'Sharing and access', N'Added a person to a link', N'{User} added {field:TargetUserOrGroupName} to a link to {Item}', 1),
('SharePoint', 'RemovedFromSecureLink', N'Sharing and access', N'Removed a person from a link', N'{User} removed {field:TargetUserOrGroupName} from a link to {Item}', 1),
('SharePoint', 'SecureLinkUsed', N'Sharing and access', N'Used a specific-people link', N'{User} used a specific-people link to open {Item}', 1),
('SharePoint', 'SecureLinkDeleted', N'Sharing and access', N'Deleted a specific-people link', N'{User} deleted a specific-people link to {Item}', 1),
('SharePoint', 'AccessRequestCreated', N'Sharing and access', N'Asked for access', N'{User} asked for access to {Item}', 1),
('SharePoint', 'AccessRequestAccepted', N'Sharing and access', N'Approved an access request', N'{User} approved a request for access to {Item}', 1),
('SharePoint', 'AccessRequestApproved', N'Sharing and access', N'Approved an access request (older name)', N'{User} approved a request for access to {Item}', 0),
('SharePoint', 'AccessRequestDenied', N'Sharing and access', N'Denied an access request', N'{User} denied a request for access to {Item}', 1),
('SharePoint', 'ListCreated', N'Lists', N'Created a list', N'{User} created a list in {Location}', 1),
('SharePoint', 'ListUpdated', N'Lists', N'Changed a list', N'{User} changed a list in {Location}', 1),
('SharePoint', 'ListDeleted', N'Lists', N'Deleted a list', N'{User} deleted a list in {Location}', 1),
('SharePoint', 'ListRestored', N'Lists', N'Restored a list', N'{User} restored a list in {Location}', 1),
('SharePoint', 'ListViewed', N'Lists', N'Viewed a list', N'{User} viewed a list in {Location}', 0),
('SharePoint', 'ListColumnCreated', N'Lists', N'Added a list column', N'{User} added a column to a list in {Location}', 1),
('SharePoint', 'ListItemCreated', N'Lists', N'Added a list item', N'{User} added an item to a list in {Location}', 1),
('SharePoint', 'ListItemUpdated', N'Lists', N'Changed a list item', N'{User} changed a list item in {Location}', 1),
('SharePoint', 'ListItemViewed', N'Lists', N'Viewed a list item', N'{User} viewed a list item in {Location}', 0),
('SharePoint', 'ListItemDeleted', N'Lists', N'Deleted a list item', N'{User} deleted a list item in {Location}', 0),
('SharePoint', 'ListItemRecycled', N'Lists', N'Sent a list item to the recycle bin', N'{User} sent a list item to the recycle bin in {Location}', 1),
('SharePoint', 'ListItemRestored', N'Lists', N'Restored a list item', N'{User} restored a list item in {Location}', 1),
('SharePoint', 'PageViewed', N'Pages and search', N'Viewed a page', N'{User} viewed the page {Item} on {Location}', 1),
('SharePoint', 'PageViewedExtended', N'Pages and search', N'Kept viewing a page', N'{User} kept viewing the page {Item}', 1),
('SharePoint', 'PagePrefetched', N'Pages and search', N'Page loaded ahead by the app', N'{User}''s app pre-loaded the page {Item}', 1),
('SharePoint', 'ClientViewSignaled', N'Pages and search', N'View reported by the app', N'{User}''s app reported a view of {Item}', 1),
('SharePoint', 'SearchQueryPerformed', N'Pages and search', N'Searched', N'{User} searched {Location} for {field:SearchQueryText}', 1),
('SharePoint', 'SiteCollectionCreated', N'Sites and permissions', N'Created a site', N'{User} created the site {Location}', 1),
('SharePoint', 'SiteDeleted', N'Sites and permissions', N'Deleted a site', N'{User} deleted the site {Location}', 1),
('SharePoint', 'SitePermanentlyDeleted', N'Sites and permissions', N'Permanently deleted a site', N'{User} permanently deleted the site {Location}', 1),
('SharePoint', 'SiteRestored', N'Sites and permissions', N'Restored a site', N'{User} restored the site {Location}', 1),
('SharePoint', 'SiteRenamed', N'Sites and permissions', N'Renamed a site', N'{User} renamed the site {Location}', 1),
('SharePoint', 'HubSiteJoined', N'Sites and permissions', N'Joined a site to a hub', N'{User} joined {Location} to a hub site', 1),
('SharePoint', 'SharingPolicyChanged', N'Sites and permissions', N'Changed a sharing policy', N'{User} changed a sharing policy', 1),
('SharePoint', 'SiteCollectionAdminAdded', N'Sites and permissions', N'Added a site admin', N'{User} made {field:TargetUserOrGroupName} a site admin of {Location}', 1),
('SharePoint', 'SiteCollectionAdminRemoved', N'Sites and permissions', N'Removed a site admin', N'{User} removed {field:TargetUserOrGroupName} as a site admin of {Location}', 1),
('SharePoint', 'SiteAdminChangeRequest', N'Sites and permissions', N'Asked to become site admin', N'{User} asked for site admin rights on {Location}', 1),
('SharePoint', 'SitePermissionsModified', N'Sites and permissions', N'Changed site permissions', N'{User} changed permissions on {Location}', 1),
('SharePoint', 'PermissionLevelAdded', N'Sites and permissions', N'Added a permission level', N'{User} added a permission level on {Location}', 1),
('SharePoint', 'PermissionLevelModified', N'Sites and permissions', N'Changed a permission level', N'{User} changed a permission level on {Location}', 1),
('SharePoint', 'PermissionLevelRemoved', N'Sites and permissions', N'Removed a permission level', N'{User} removed a permission level on {Location}', 1),
('SharePoint', 'PermissionLevelsInheritanceBroken', N'Sites and permissions', N'Gave an item its own permission levels', N'{User} stopped {Item} inheriting permission levels', 1),
('SharePoint', 'SharingInheritanceBroken', N'Sites and permissions', N'Gave an item its own permissions', N'{User} stopped {Item} inheriting sharing permissions', 1),
('SharePoint', 'SharingInheritanceReset', N'Sites and permissions', N'Restored inherited permissions', N'{User} restored inherited permissions on {Item}', 1),
('SharePoint', 'GroupAdded', N'Sites and permissions', N'Created a SharePoint group', N'{User} created a group on {Location}', 1),
('SharePoint', 'GroupUpdated', N'Sites and permissions', N'Changed a SharePoint group', N'{User} changed a group on {Location}', 1),
('SharePoint', 'GroupRemoved', N'Sites and permissions', N'Deleted a SharePoint group', N'{User} deleted a group on {Location}', 1),
('SharePoint', 'AddedToGroup', N'Sites and permissions', N'Added someone to a SharePoint group', N'{User} added {field:TargetUserOrGroupName} to a group on {Location}', 1),
('SharePoint', 'RemovedFromGroup', N'Sites and permissions', N'Removed someone from a SharePoint group', N'{User} removed {field:TargetUserOrGroupName} from a group on {Location}', 1),
('SharePoint', 'WebMembersCanShareModified', N'Sites and permissions', N'Changed "members can share"', N'{User} changed whether members can share on {Location}', 1),
('SharePoint', 'WebRequestAccessModified', N'Sites and permissions', N'Changed access request settings', N'{User} changed access request settings on {Location}', 1),
('SharePoint', 'FileSyncDownloadedFull', N'Sync', N'Synced a file down to a computer', N'{User} synced {Item} to a computer', 1),
('SharePoint', 'FileSyncDownloadedPartial', N'Sync', N'Synced file changes down', N'{User} synced changes to {Item} to a computer', 1),
('SharePoint', 'FileSyncUploadedFull', N'Sync', N'Synced a file up from a computer', N'{User} synced {Item} up from a computer', 1),
('SharePoint', 'FileSyncUploadedPartial', N'Sync', N'Synced file changes up', N'{User} synced changes to {Item} up from a computer', 1),
('SharePoint', 'ManagedSyncClientAllowed', N'Sync', N'Computer allowed to sync', N'{User}''s computer was allowed to sync with {Location}', 1),
('SharePoint', 'UnmanagedSyncClientBlocked', N'Sync', N'Computer blocked from syncing', N'{User}''s computer was blocked from syncing with {Location}', 1),
('SharePoint', 'FileSensitivityLabelApplied', N'Labels and policy', N'Sensitivity label applied to a file', N'{User} applied a sensitivity label to {Item}', 1),
('SharePoint', 'SensitivityLabelApplied', N'Labels and policy', N'Sensitivity label applied', N'{User} applied a sensitivity label to {Item}', 1),
('SharePoint', 'FileSensitivityLabelChanged', N'Labels and policy', N'Sensitivity label changed on a file', N'{User} changed the sensitivity label on {Item}', 1),
('SharePoint', 'SensitivityLabelUpdated', N'Labels and policy', N'Sensitivity label changed', N'{User} changed the sensitivity label on {Item}', 1),
('SharePoint', 'FileSensitivityLabelRemoved', N'Labels and policy', N'Sensitivity label removed from a file', N'{User} removed the sensitivity label from {Item}', 1),
('SharePoint', 'SensitivityLabelRemoved', N'Labels and policy', N'Sensitivity label removed', N'{User} removed the sensitivity label from {Item}', 1),
('SharePoint', 'SiteSensitivityLabelApplied', N'Labels and policy', N'Sensitivity label applied to a site', N'{User} applied a sensitivity label to the site {Location}', 1),
('SharePoint', 'ComplianceSettingChanged', N'Labels and policy', N'Retention label changed', N'{User} changed the retention label on {Item}', 1),
('SharePoint', 'DocumentSensitivityMismatchDetected', N'Labels and policy', N'Label mismatch detected', N'{Item} has a higher sensitivity label than its site {Location}', 1),
('PowerBI', 'ViewReport', N'Reports and dashboards', N'Viewed a report', N'{User} viewed the report {Item} in {Location}', 1),
('PowerBI', 'ViewDashboard', N'Reports and dashboards', N'Viewed a dashboard', N'{User} viewed the dashboard {Item} in {Location}', 1),
('PowerBI', 'ViewTile', N'Reports and dashboards', N'Viewed a dashboard tile', N'{User} viewed a tile on {Item}', 1),
('PowerBI', 'CreateReport', N'Reports and dashboards', N'Created a report', N'{User} created the report {Item} in {Location}', 1),
('PowerBI', 'EditReport', N'Reports and dashboards', N'Edited a report', N'{User} edited the report {Item}', 1),
('PowerBI', 'RenameReport', N'Reports and dashboards', N'Renamed a report', N'{User} renamed the report {Item}', 1),
('PowerBI', 'CopyReport', N'Reports and dashboards', N'Copied a report', N'{User} copied the report {Item}', 1),
('PowerBI', 'DeleteReport', N'Reports and dashboards', N'Deleted a report', N'{User} deleted the report {Item} from {Location}', 1),
('PowerBI', 'CreateDashboard', N'Reports and dashboards', N'Created a dashboard', N'{User} created the dashboard {Item}', 1),
('PowerBI', 'DeleteDashboard', N'Reports and dashboards', N'Deleted a dashboard', N'{User} deleted the dashboard {Item}', 1),
('PowerBI', 'PrintReport', N'Reports and dashboards', N'Printed a report page', N'{User} printed the report {Item}', 1),
('PowerBI', 'PrintDashboard', N'Reports and dashboards', N'Printed a dashboard', N'{User} printed the dashboard {Item}', 1),
('PowerBI', 'PostComment', N'Reports and dashboards', N'Posted a comment', N'{User} commented on {Item}', 1),
('PowerBI', 'CreateEmailSubscription', N'Reports and dashboards', N'Subscribed to emails', N'{User} set up an email subscription to {Item}', 1),
('PowerBI', 'ExportReport', N'Exports', N'Exported a report or its data', N'{User} exported {Item} from {Location}', 1),
('PowerBI', 'ExportArtifact', N'Exports', N'Exported an item to a file', N'{User} exported {Item} to a file', 1),
('PowerBI', 'DownloadReport', N'Exports', N'Downloaded a report file', N'{User} downloaded the report {Item}', 1),
('PowerBI', 'ExportTile', N'Exports', N'Exported tile data', N'{User} exported tile data from {Item}', 1),
('PowerBI', 'ExportDataflow', N'Exports', N'Exported a dataflow', N'{User} exported a dataflow from {Location}', 1),
('PowerBI', 'AnalyzeInExcel', N'Exports', N'Opened in Excel', N'{User} opened {Item} in Excel', 1),
('PowerBI', 'AnalyzedByExternalApplication', N'Exports', N'Queried from an outside tool', N'{User} queried {Item} from an external application', 1),
('PowerBI', 'ConnectFromExternalApplication', N'Exports', N'Connected from an outside tool', N'{User} connected to {Item} from an external application', 1),
('PowerBI', 'GenerateEmbedToken', N'Exports', N'Generated an embed token', N'{User} generated an embed token for {Item}', 1),
('PowerBI', 'ExportActivityEvents', N'Exports', N'Exported the activity log', N'{User} exported Power BI activity events', 1),
('PowerBI', 'ShareReport', N'Sharing and access', N'Shared a report', N'{User} shared the report {Item} with {field:SharingInformation[].RecipientEmail}', 1),
('PowerBI', 'ShareDashboard', N'Sharing and access', N'Shared a dashboard', N'{User} shared the dashboard {Item} with {field:SharingInformation[].RecipientEmail}', 1),
('PowerBI', 'ShareDataset', N'Sharing and access', N'Shared a semantic model', N'{User} shared the dataset {Item} with {field:SharingInformation[].RecipientEmail}', 1),
('PowerBI', 'PublishToWebReport', N'Sharing and access', N'Published a report to the public web', N'{User} published {Item} to the public web', 1),
('PowerBI', 'CreateFolder', N'Workspaces', N'Created a workspace', N'{User} created the workspace {Location}', 1),
('PowerBI', 'UpdateFolder', N'Workspaces', N'Changed a workspace', N'{User} changed the workspace {Location}', 1),
('PowerBI', 'DeleteFolder', N'Workspaces', N'Deleted a workspace', N'{User} deleted the workspace {Location}', 1),
('PowerBI', 'UpdateFolderAccess', N'Workspaces', N'Changed workspace access', N'{User} changed who has access to {Location}', 1),
('PowerBI', 'AddGroupMembers', N'Workspaces', N'Added workspace members', N'{User} added {field:MembershipInformation[].MemberEmail} to {Location}', 1),
('PowerBI', 'DeleteGroupMembers', N'Workspaces', N'Removed workspace members', N'{User} removed {field:MembershipInformation[].MemberEmail} from {Location}', 1),
('PowerBI', 'MigrateWorkspaceIntoCapacity', N'Workspaces', N'Moved a workspace to a capacity', N'{User} moved {Location} to another capacity', 1),
('PowerBI', 'CreateApp', N'Workspaces', N'Created a Power BI app', N'{User} created the app {Item}', 1),
('PowerBI', 'UpdateApp', N'Workspaces', N'Updated a Power BI app', N'{User} updated the app {Item}', 1),
('PowerBI', 'InstallApp', N'Workspaces', N'Installed a Power BI app', N'{User} installed the app {Item}', 1),
('PowerBI', 'UnpublishApp', N'Workspaces', N'Unpublished a Power BI app', N'{User} unpublished the app {Item}', 1),
('PowerBI', 'CreateDataset', N'Datasets and refresh', N'Created a semantic model', N'{User} created the dataset {Item} in {Location}', 1),
('PowerBI', 'EditDataset', N'Datasets and refresh', N'Edited a semantic model', N'{User} edited the dataset {Item}', 1),
('PowerBI', 'DeleteDataset', N'Datasets and refresh', N'Deleted a semantic model', N'{User} deleted the dataset {Item}', 1),
('PowerBI', 'RefreshDataset', N'Datasets and refresh', N'Refreshed a semantic model', N'{User} refreshed the dataset {Item}', 1),
('PowerBI', 'SetScheduledRefresh', N'Datasets and refresh', N'Scheduled a refresh', N'{User} scheduled refresh for the dataset {Item}', 1),
('PowerBI', 'TakeOverDataset', N'Datasets and refresh', N'Took over a semantic model', N'{User} took over the dataset {Item}', 1),
('PowerBI', 'UpdateDatasources', N'Datasets and refresh', N'Changed data sources', N'{User} changed the data sources of {Item}', 1),
('PowerBI', 'BindToGateway', N'Datasets and refresh', N'Bound a model to a gateway', N'{User} bound {Item} to a gateway', 1),
('PowerBI', 'Import', N'Datasets and refresh', N'Imported a file', N'{User} imported a file into {Location}', 1),
('PowerBI', 'CreateDataflow', N'Datasets and refresh', N'Created a dataflow', N'{User} created a dataflow in {Location}', 1),
('PowerBI', 'RequestDataflowRefresh', N'Datasets and refresh', N'Refreshed a dataflow', N'{User} started a dataflow refresh in {Location}', 1),
('PowerBI', 'CreateGateway', N'Admin and gateways', N'Created a gateway', N'{User} created a gateway', 1),
('PowerBI', 'DeleteGateway', N'Admin and gateways', N'Deleted a gateway', N'{User} deleted a gateway', 1),
('PowerBI', 'AddDatasourceToGateway', N'Admin and gateways', N'Added a data source to a gateway', N'{User} added a data source to a gateway', 1),
('PowerBI', 'ChangeGatewayAdministrators', N'Admin and gateways', N'Changed gateway admins', N'{User} changed a gateway''s administrators', 1),
('PowerBI', 'UpdatedAdminFeatureSwitch', N'Admin and gateways', N'Changed a tenant setting', N'{User} changed a Power BI tenant setting', 1),
('PowerBI', 'ChangeCapacityState', N'Admin and gateways', N'Changed a capacity''s state', N'{User} changed a capacity''s state', 1),
('PowerBI', 'SensitivityLabelApplied', N'Labels and policy', N'Sensitivity label applied', N'{User} applied a sensitivity label to {Item}', 1),
('PowerBI', 'SensitivityLabelChanged', N'Labels and policy', N'Sensitivity label changed', N'{User} changed the sensitivity label on {Item}', 1),
('PowerBI', 'SensitivityLabelRemoved', N'Labels and policy', N'Sensitivity label removed', N'{User} removed the sensitivity label from {Item}', 1),
('PowerBI', 'DLPRuleMatch', N'Labels and policy', N'Data loss prevention rule matched', N'A DLP rule matched {Item} in {Location}', 1),
('PowerPlatform', 'LaunchPowerApp', N'Apps', N'Opened an app', N'{User} opened the app {field:PropertyCollection[Name=powerplatform.analytics.resource.power_app.display_name].Value}', 0),
('PowerPlatform', 'CreatePowerApp', N'Apps', N'Created an app', N'{User} created the app {field:PropertyCollection[Name=powerplatform.analytics.resource.power_app.display_name].Value}', 0),
('PowerPlatform', 'UpdatePowerApp', N'Apps', N'Edited an app', N'{User} edited the app {field:PropertyCollection[Name=powerplatform.analytics.resource.power_app.display_name].Value}', 0),
('PowerPlatform', 'PublishPowerApp', N'Apps', N'Published an app', N'{User} published the app {field:PropertyCollection[Name=powerplatform.analytics.resource.power_app.display_name].Value}', 0),
('PowerPlatform', 'DeletePowerApp', N'Apps', N'Deleted an app', N'{User} deleted the app {field:PropertyCollection[Name=powerplatform.analytics.resource.power_app.display_name].Value}', 0),
('PowerPlatform', 'PowerAppPermissionEdited', N'Apps', N'Changed who can use an app', N'{User} changed permissions on the app {field:PropertyCollection[Name=powerplatform.analytics.resource.power_app.display_name].Value}', 0),
('PowerPlatform', 'DeletePowerAppPermission', N'Apps', N'Removed someone''s access to an app', N'{User} removed a permission on the app {field:PropertyCollection[Name=powerplatform.analytics.resource.power_app.display_name].Value}', 0),
('PowerPlatform', 'MarkPowerAppAsFeatured', N'Apps', N'Marked an app as featured', N'{User} featured the app {field:PropertyCollection[Name=powerplatform.analytics.resource.power_app.display_name].Value}', 0),
('PowerPlatform', 'RestorePowerAppVersion', N'Apps', N'Restored an app version', N'{User} restored a version of the app {field:PropertyCollection[Name=powerplatform.analytics.resource.power_app.display_name].Value}', 0),
('PowerPlatform', 'AdminDeleteApp', N'Apps', N'Admin deleted an app', N'{User} deleted the app {field:PropertyCollection[Name=powerplatform.analytics.resource.power_app.display_name].Value} as an admin', 0),
('PowerPlatform', 'CreateFlow', N'Flows', N'Created a flow', N'{User} created the flow {Item}', 0),
('PowerPlatform', 'EditFlow', N'Flows', N'Edited a flow', N'{User} edited the flow {Item}', 0),
('PowerPlatform', 'DeleteFlow', N'Flows', N'Deleted a flow', N'{User} deleted the flow {Item}', 0),
('PowerPlatform', 'PutPermissions', N'Flows', N'Changed who can use a flow', N'{User} gave {field:RecipientUPN} access to the flow {Item}', 0),
('PowerPlatform', 'DeletePermissions', N'Flows', N'Removed someone''s access to a flow', N'{User} removed {field:RecipientUPN} from the flow {Item}', 0),
('PowerPlatform', 'StartAPaidTrial', N'Flows', N'Started a paid trial', N'{User} started a trial of {field:LicenseDisplayName}', 0),
('PowerPlatform', 'RenewTrial', N'Flows', N'Renewed a paid trial', N'{User} renewed a trial of {field:LicenseDisplayName}', 0),
('PowerPlatform', 'SiteCreated', N'Power Pages sites', N'Created a website', N'{User} created a Power Pages site', 1),
('PowerPlatform', 'SiteDeleted', N'Power Pages sites', N'Deleted a website', N'{User} deleted a Power Pages site', 1),
('PowerPlatform', 'SiteVisibilityUpdated', N'Power Pages sites', N'Made a website public or private', N'{User} changed a Power Pages site''s visibility', 1),
('PowerPlatform', 'SiteVisibilityPermissionsUpdated', N'Power Pages sites', N'Changed who can make a website public', N'{User} changed who can change a site''s visibility', 1),
('PowerPlatform', 'OwnershipTransferred', N'Power Pages sites', N'Transferred website ownership', N'{User} transferred ownership of a Power Pages site', 1),
('PowerPlatform', 'CustomDomainConnected', N'Power Pages sites', N'Added a custom domain', N'{User} connected a custom domain to a Power Pages site', 1),
('PowerPlatform', 'IPRestrictionsAdded', N'Power Pages sites', N'Added an allowed IP range', N'{User} added an IP restriction to a Power Pages site', 1),
('PowerPlatform', 'IPRestrictionsDeleted', N'Power Pages sites', N'Removed an allowed IP range', N'{User} removed an IP restriction from a Power Pages site', 1),
('PowerPlatform', 'WAFDisabled', N'Power Pages sites', N'Turned off the web firewall', N'{User} turned off the web application firewall on a Power Pages site', 1),
('PowerPlatform', 'SiteShutDown', N'Power Pages sites', N'Shut down a website', N'{User} shut down a Power Pages site', 1),
('PowerPlatform', 'AnonymousSettingExceptionListChanged', N'Power Pages sites', N'Changed anonymous access exceptions', N'{User} changed the anonymous access exception list', 1),
('PowerPlatform', 'GovernanceApiPolicyOperation', N'Environments and policies', N'Changed a data policy', N'{User} ran {field:PropertyCollection[Name=powerplatform.analytics.resource.tenant.governance.api_policy.operation_name].Value} on the data policy {field:PropertyCollection[Name=powerplatform.analytics.resource.display_name].Value}', 1),
('PowerPlatform', 'NewEnvironmentGroup', N'Environments and policies', N'Created an environment group', N'{User} created an environment group', 1),
('PowerPlatform', 'UpdateEnvironmentGroup', N'Environments and policies', N'Changed an environment group', N'{User} changed an environment group', 1),
('PowerPlatform', 'DeleteEnvironmentGroup', N'Environments and policies', N'Deleted an environment group', N'{User} deleted an environment group', 1),
('PowerPlatform', 'EnvironmentAddedToEnvironmentGroup', N'Environments and policies', N'Added an environment to a group', N'{User} added an environment to an environment group', 1),
('PowerPlatform', 'EnvironmentRemovedFromEnvironmentGroup', N'Environments and policies', N'Removed an environment from a group', N'{User} removed an environment from an environment group', 1),
('PowerPlatform', 'CreateRuleSetOperation', N'Environments and policies', N'Added an environment group rule', N'{User} added a rule to an environment group', 1),
('PowerPlatform', 'UpdateRuleSetOperation', N'Environments and policies', N'Changed an environment group rule', N'{User} changed a rule in an environment group', 1),
('PowerPlatform', 'ApplyAdminRole', N'Environments and policies', N'Took the system administrator role', N'{User} requested the system administrator role in an environment', 1),
('PowerPlatform', 'LockboxRequestOperation', N'Environments and policies', N'Lockbox request', N'A lockbox request was {field:PropertyCollection[Name=powerplatform.analytics.resource.tenant.lockbox.request.state].Value}', 1),
('PowerPlatform', 'BillingPolicyCreate', N'Environments and policies', N'Created a billing policy', N'{User} created a billing policy', 1),
('PowerPlatform', 'BillingPolicyUpdate', N'Environments and policies', N'Changed a billing policy', N'{User} changed a billing policy''s environments', 1),
('PowerPlatform', 'EnvironmentDisabledByMiser', N'Environments and policies', N'Environment disabled for lack of capacity', N'An environment was disabled because database capacity ran out', 1),
('Dataverse', 'Create', N'Records (Dataverse)', N'Created a record', N'{User} created a {field:EntityName} record in {Location}', 1),
('Dataverse', 'Update', N'Records (Dataverse)', N'Changed a record', N'{User} changed a {field:EntityName} record in {Location}', 1),
('Dataverse', 'Delete', N'Records (Dataverse)', N'Deleted a record', N'{User} deleted a {field:EntityName} record in {Location}', 1),
('Dataverse', 'Retrieve', N'Records (Dataverse)', N'Opened a record', N'{User} opened a {field:EntityName} record in {Location}', 1),
('Dataverse', 'RetrieveMultiple', N'Records (Dataverse)', N'Viewed a list of records', N'{User} viewed a list of {field:EntityName} records in {Location}', 1),
('Dataverse', 'ExportToExcel', N'Records (Dataverse)', N'Exported records to Excel', N'{User} exported {field:EntityName} records to Excel from {Location}', 1),
('Dataverse', 'ExportToWord', N'Records (Dataverse)', N'Exported a record to Word', N'{User} exported to Word from {Location}', 1),
('Dataverse', 'Assign', N'Records (Dataverse)', N'Assigned a record', N'{User} assigned a {field:EntityName} record', 0),
('Dataverse', 'Associate', N'Records (Dataverse)', N'Linked two records', N'{User} linked a {field:EntityName} record to another', 0),
('CopilotStudio', 'BotCreate', N'Agents', N'Created an agent', N'{User} created the agent {Item}', 0),
('CopilotStudio', 'BotDelete', N'Agents', N'Deleted an agent', N'{User} deleted the agent {Item}', 0),
('CopilotStudio', 'BotDeleteCleanup', N'Agents', N'Agent clean-up after deletion', N'The deleted agent {Item} was cleaned up', 0),
('CopilotStudio', 'BotUpdateOperation-BotPublish', N'Agents', N'Published an agent', N'{User} published the agent {Item}', 0),
('CopilotStudio', 'BotUpdateOperation-BotShare', N'Agents', N'Shared an agent', N'{User} shared the agent {Item}', 0),
('CopilotStudio', 'BotUpdateOperation-BotNameUpdate', N'Agents', N'Renamed an agent', N'{User} renamed the agent {Item}', 0),
('CopilotStudio', 'BotUpdateOperation-BotAuthUpdate', N'Agents', N'Changed an agent''s sign-in settings', N'{User} changed authentication on the agent {Item}', 0),
('CopilotStudio', 'BotUpdateOperation-BotIconUpdate', N'Agents', N'Changed an agent''s icon', N'{User} changed the icon of the agent {Item}', 0),
('CopilotStudio', 'BotAppInsightsUpdate', N'Agents', N'Changed an agent''s telemetry settings', N'{User} changed Application Insights settings on the agent {Item}', 0),
('CopilotStudio', 'BotComponentCreate', N'Agent building blocks', N'Added a topic, tool or knowledge source', N'{User} added a component to the agent {Item}', 0),
('CopilotStudio', 'BotComponentUpdate', N'Agent building blocks', N'Changed a topic, tool or knowledge source', N'{User} changed a component of the agent {Item}', 0),
('CopilotStudio', 'BotComponentDelete', N'Agent building blocks', N'Removed a topic, tool or knowledge source', N'{User} removed a component from the agent {Item}', 0),
('CopilotStudio', 'BotComponentCollectionCreate', N'Agent building blocks', N'Created a component collection', N'{User} created a component collection', 0),
('CopilotStudio', 'BotComponentCollectionDelete', N'Agent building blocks', N'Deleted a component collection', N'{User} deleted a component collection', 0),
('PowerPlatform', 'ApiEndpointCallEvent', N'Web calls by connectors', N'Web call made by a connector', NULL, 1),
('Teams', 'TeamCreated', N'Teams and channels', N'Created a team', NULL, 0),
('Teams', 'TeamDeleted', N'Teams and channels', N'Deleted a team', NULL, 0),
('Teams', 'TeamSettingChanged', N'Teams and channels', N'Changed a team''s settings', NULL, 0),
('Teams', 'MemberAdded', N'Teams and channels', N'Added a member', NULL, 0),
('Teams', 'MemberRemoved', N'Teams and channels', N'Removed a member', NULL, 0),
('Teams', 'MemberRoleChanged', N'Teams and channels', N'Changed a member''s role', NULL, 0),
('Teams', 'ChannelAdded', N'Teams and channels', N'Added a channel', NULL, 0),
('Teams', 'ChannelDeleted', N'Teams and channels', N'Deleted a channel', NULL, 0),
('Teams', 'ChannelSettingChanged', N'Teams and channels', N'Changed a channel''s settings', NULL, 0),
('Teams', 'TeamsSessionStarted', N'Meetings and sign-ins', N'Signed in to Teams', NULL, 0),
('Teams', 'MessagesListed', N'Chats and messages', N'Listed messages through an app or script', NULL, 0),
('Teams', 'MessageRead', N'Chats and messages', N'Read a message through an app or script', NULL, 0),
('Teams', 'MessageReadReceiptReceived', N'Chats and messages', N'Got a read receipt', NULL, 0),
('Teams', 'ReactedToMessage', N'Chats and messages', N'Reacted to a message', NULL, 0),
('Teams', 'MeetingDetail', N'Meetings and sign-ins', N'Meeting held', NULL, 0),
('Teams', 'MeetingParticipantDetail', N'Meetings and sign-ins', N'Took part in a meeting', NULL, 0),
('Teams', 'ChatCreated', N'Chats and messages', N'Started a chat', NULL, 0),
('Teams', 'MessageSent', N'Chats and messages', N'Sent a message', NULL, 0),
('Teams', 'MessageUpdated', N'Chats and messages', N'Edited a message', NULL, 0),
('Teams', 'MessageDeleted', N'Chats and messages', N'Deleted a message', NULL, 0),
('Teams', 'MessageCreatedHasLink', N'Chats and messages', N'Sent a message with a link', NULL, 0),
('Teams', 'AppInstalled', N'Apps, tabs and connectors', N'Installed an app', NULL, 0),
('Teams', 'BotAddedToTeam', N'Apps, tabs and connectors', N'Added a bot to a team', NULL, 0),
('Teams', 'TabAdded', N'Apps, tabs and connectors', N'Added a tab', NULL, 0),
('Teams', 'ConnectorAdded', N'Apps, tabs and connectors', N'Added a connector', NULL, 0),
('Exchange', 'MailItemsAccessed', N'Mail read', N'Mail read or synchronized', NULL, 0),
('Exchange', 'Send', N'Mail sent and changed', N'Sent a message', NULL, 0),
('Exchange', 'SendAs', N'Mail sent and changed', N'Sent a message as another mailbox', NULL, 0),
('Exchange', 'SendOnBehalf', N'Mail sent and changed', N'Sent a message on behalf of another mailbox', NULL, 0),
('Exchange', 'Create', N'Mail sent and changed', N'Created an item', NULL, 0),
('Exchange', 'Update', N'Mail sent and changed', N'Changed an item', NULL, 0),
('Exchange', 'Copy', N'Mail sent and changed', N'Copied an item to another folder', NULL, 0),
('Exchange', 'Move', N'Mail sent and changed', N'Moved an item to another folder', NULL, 0),
('Exchange', 'MoveToDeletedItems', N'Mail sent and changed', N'Moved an item to Deleted Items', NULL, 0),
('Exchange', 'SoftDelete', N'Mail sent and changed', N'Deleted an item from Deleted Items', NULL, 0),
('Exchange', 'HardDelete', N'Mail sent and changed', N'Purged an item', NULL, 0),
('Exchange', 'MailboxLogin', N'Mailbox access and rules', N'Signed in to a mailbox', NULL, 0),
('Exchange', 'New-InboxRule', N'Mailbox access and rules', N'Created an inbox rule', NULL, 0),
('Exchange', 'Set-InboxRule', N'Mailbox access and rules', N'Changed an inbox rule', NULL, 0),
('Exchange', 'Remove-InboxRule', N'Mailbox access and rules', N'Removed an inbox rule', NULL, 0),
('Exchange', 'UpdateInboxRules', N'Mailbox access and rules', N'Changed inbox rules from a mail app', NULL, 0),
('Exchange', 'Add-MailboxPermission', N'Mailbox access and rules', N'Gave someone access to a mailbox', NULL, 0),
('Exchange', 'Remove-MailboxPermission', N'Mailbox access and rules', N'Removed someone''s access to a mailbox', NULL, 0),
('Exchange', 'AddFolderPermissions', N'Mailbox access and rules', N'Gave someone access to a folder', NULL, 0),
('Exchange', 'Set-Mailbox', N'Mailbox access and rules', N'Changed a mailbox''s settings', NULL, 0),
('Entra', 'UserLoggedIn', N'Sign-ins', N'Signed in', NULL, 0),
('Entra', 'UserLoginFailed', N'Sign-ins', N'Sign-in failed', NULL, 0),
('Entra', 'Add user.', N'Users and groups', N'Created a user', NULL, 0),
('Entra', 'Update user.', N'Users and groups', N'Changed a user', NULL, 0),
('Entra', 'Delete user.', N'Users and groups', N'Deleted a user', NULL, 0),
('Entra', 'Reset user password.', N'Users and groups', N'Reset a user''s password', NULL, 0),
('Entra', 'Change user password.', N'Users and groups', N'Changed their password', NULL, 0),
('Entra', 'Change user license.', N'Users and groups', N'Changed a user''s licenses', NULL, 0),
('Entra', 'Add group.', N'Users and groups', N'Created a group', NULL, 0),
('Entra', 'Delete group.', N'Users and groups', N'Deleted a group', NULL, 0),
('Entra', 'Add member to group.', N'Users and groups', N'Added a member to a group', NULL, 0),
('Entra', 'Remove member from group.', N'Users and groups', N'Removed a member from a group', NULL, 0),
('Entra', 'Add member to role.', N'Roles and applications', N'Gave someone a directory role', NULL, 0),
('Entra', 'Remove member from role.', N'Roles and applications', N'Took a directory role away', NULL, 0),
('Entra', 'Add application.', N'Roles and applications', N'Registered an application', NULL, 0),
('Entra', 'Update application.', N'Roles and applications', N'Changed an application', NULL, 0),
('Entra', 'Add service principal.', N'Roles and applications', N'Added an enterprise application', NULL, 0),
('Entra', 'Consent to application.', N'Roles and applications', N'Consented to an application', NULL, 0),
('Entra', 'Add delegated permission grant.', N'Roles and applications', N'Granted an application delegated permissions', NULL, 0),
('Entra', 'Add app role assignment to service principal.', N'Roles and applications', N'Granted an application its own permissions', NULL, 0)
;

/*  OneDrive records carry the operations of SharePoint's files, sharing, sync and labels: the same names, on a
    personal site. The OneDrive source reads them with SharePoint's wording. */
INSERT INTO @interaction (SourceKey, Operation, Category, Name, Sentence, Confirmed)
SELECT 'OneDrive', i.Operation, i.Category, i.Name, i.Sentence, i.Confirmed
FROM @interaction AS i
WHERE i.SourceKey = 'SharePoint' AND i.Category IN (N'Files and folders', N'Sharing and access', N'Sync', N'Labels and policy');

MERGE app.Interaction AS t
USING @interaction AS s ON t.SourceKey = s.SourceKey AND t.Operation = s.Operation
WHEN MATCHED AND t.Edited = 0 AND (t.Category <> s.Category OR t.Name <> s.Name OR ISNULL(t.Sentence, N'') <> ISNULL(s.Sentence, N'') OR t.Confirmed <> s.Confirmed)
    THEN UPDATE SET Category = s.Category, Name = s.Name, Sentence = s.Sentence, Confirmed = s.Confirmed, UpdatedUtc = SYSUTCDATETIME(), UpdatedBy = N'catalog'
WHEN NOT MATCHED BY TARGET
    THEN INSERT (SourceKey, Operation, Category, Name, Sentence, Confirmed) VALUES (s.SourceKey, s.Operation, s.Category, s.Name, s.Sentence, s.Confirmed);

/*  The activities the site's lists leave out. A row nobody has edited is marked; one an administrator named or
    changed (Edited = 1) is left as they set it. To offer one again:
    UPDATE app.Interaction SET Hidden = 0, Edited = 1 WHERE SourceKey = 'PowerPlatform' AND Operation = 'ApiEndpointCallEvent'; */
UPDATE i SET Hidden = 1
FROM app.Interaction AS i
WHERE i.Edited = 0 AND i.Hidden = 0
  AND ((i.SourceKey = 'PowerPlatform' AND i.Operation = 'ApiEndpointCallEvent'));

DECLARE @filter TABLE (SourceKey VARCHAR(32) NOT NULL, Category NVARCHAR(100) NOT NULL, Label NVARCHAR(100) NOT NULL,
                       Element NVARCHAR(1200) COLLATE Latin1_General_100_BIN2 NOT NULL, Match VARCHAR(16) NOT NULL,
                       SortOrder INT NOT NULL, Confirmed BIT NOT NULL, PRIMARY KEY (SourceKey, Category, Label));
INSERT INTO @filter (SourceKey, Category, Label, Element, Match, SortOrder, Confirmed) VALUES
('SharePoint', N'Files and folders', N'File name', N'SourceFileName', 'prefix', 10, 1),
('SharePoint', N'Files and folders', N'File type', N'SourceFileExtension', 'exact', 20, 1),
('SharePoint', N'Files and folders', N'Folder', N'SourceRelativeUrl', 'prefix', 30, 1),
('SharePoint', N'Files and folders', N'Site', N'SiteUrl', 'prefix', 40, 1),
('SharePoint', N'Files and folders', N'Moved or copied to', N'DestinationRelativeUrl', 'prefix', 50, 1),
('SharePoint', N'Files and folders', N'New name', N'DestinationFileName', 'prefix', 60, 1),
('SharePoint', N'Sharing and access', N'Shared with', N'TargetUserOrGroupName', 'prefix', 10, 1),
('SharePoint', N'Sharing and access', N'Shared with a guest or member', N'TargetUserOrGroupType', 'exact', 20, 1),
('SharePoint', N'Sharing and access', N'File or folder name', N'SourceFileName', 'prefix', 30, 1),
('SharePoint', N'Sharing and access', N'Site', N'SiteUrl', 'prefix', 40, 1),
('SharePoint', N'Sharing and access', N'Sharing details (permission granted, link settings)', N'EventData', 'contains', 50, 1),
('SharePoint', N'Sharing and access', N'Sharing id (ties related events together)', N'UniqueSharingId', 'exact', 60, 1),
('SharePoint', N'Sites and permissions', N'Site', N'SiteUrl', 'prefix', 10, 1),
('SharePoint', N'Sites and permissions', N'Person or group affected', N'TargetUserOrGroupName', 'prefix', 20, 1),
('SharePoint', N'Sites and permissions', N'Setting changed', N'ModifiedProperties[].Name', 'exact', 30, 0),
('SharePoint', N'Sites and permissions', N'New value', N'ModifiedProperties[].NewValue', 'contains', 40, 0),
('SharePoint', N'Sites and permissions', N'Change details', N'EventData', 'contains', 50, 1),
('SharePoint', N'Lists', N'Site', N'SiteUrl', 'prefix', 10, 1),
('SharePoint', N'Lists', N'List id', N'ListId', 'exact', 20, 1),
('SharePoint', N'Lists', N'List item id', N'ListItemUniqueId', 'exact', 30, 1),
('SharePoint', N'Lists', N'List name', N'ListTitle', 'prefix', 40, 0),
('SharePoint', N'Lists', N'Kind of item', N'ItemType', 'exact', 50, 1),
('SharePoint', N'Pages and search', N'Page name', N'SourceFileName', 'prefix', 10, 1),
('SharePoint', N'Pages and search', N'Site', N'SiteUrl', 'prefix', 20, 1),
('SharePoint', N'Pages and search', N'Search text', N'SearchQueryText', 'contains', 30, 0),
('SharePoint', N'Pages and search', N'Browser or app', N'UserAgent', 'contains', 40, 1),
('SharePoint', N'Sync', N'File name', N'SourceFileName', 'prefix', 10, 1),
('SharePoint', N'Sync', N'Computer', N'MachineId', 'exact', 20, 1),
('SharePoint', N'Sync', N'Computer''s domain', N'MachineDomainInfo', 'exact', 30, 1),
('SharePoint', N'Sync', N'Site', N'SiteUrl', 'prefix', 40, 1),
('SharePoint', N'Labels and policy', N'File name', N'SourceFileName', 'prefix', 10, 1),
('SharePoint', N'Labels and policy', N'Label now', N'SensitivityLabelId', 'exact', 20, 1),
('SharePoint', N'Labels and policy', N'Label before', N'SourceLabel', 'exact', 30, 1),
('SharePoint', N'Labels and policy', N'Label after', N'DestinationLabel', 'exact', 40, 1),
('SharePoint', N'Labels and policy', N'Label owner', N'SensitivityLabelOwnerEmail', 'prefix', 50, 1),
('PowerBI', N'Reports and dashboards', N'Report name', N'ReportName', 'prefix', 10, 1),
('PowerBI', N'Reports and dashboards', N'Dashboard name', N'DashboardName', 'prefix', 20, 1),
('PowerBI', N'Reports and dashboards', N'Workspace', N'WorkSpaceName', 'prefix', 30, 1),
('PowerBI', N'Reports and dashboards', N'Dataset', N'DatasetName', 'prefix', 40, 1),
('PowerBI', N'Reports and dashboards', N'How it was viewed (web, mobile, Teams, embedded)', N'ConsumptionMethod', 'exact', 50, 0),
('PowerBI', N'Reports and dashboards', N'How it was reached (shared, app, workspace)', N'DistributionMethod', 'exact', 60, 1),
('PowerBI', N'Exports', N'Report name', N'ReportName', 'prefix', 10, 1),
('PowerBI', N'Exports', N'Item name', N'ItemName', 'prefix', 20, 1),
('PowerBI', N'Exports', N'Workspace', N'WorkSpaceName', 'prefix', 30, 1),
('PowerBI', N'Exports', N'Dataset', N'DatasetName', 'prefix', 40, 1),
('PowerBI', N'Exports', N'Export format', N'ExportedArtifactInfo.ExportType', 'exact', 50, 0),
('PowerBI', N'Exports', N'Export started', N'ExportEventStartDateTimeUTC', 'date', 60, 0),
('PowerBI', N'Sharing and access', N'Shared with (email)', N'SharingInformation[].RecipientEmail', 'prefix', 10, 1),
('PowerBI', N'Sharing and access', N'Shared with (name)', N'SharingInformation[].RecipientName', 'prefix', 20, 1),
('PowerBI', N'Sharing and access', N'Permission given', N'SharingInformation[].ResharePermission', 'exact', 30, 1),
('PowerBI', N'Sharing and access', N'Report name', N'ReportName', 'prefix', 40, 1),
('PowerBI', N'Sharing and access', N'Workspace', N'WorkSpaceName', 'prefix', 50, 1),
('PowerBI', N'Workspaces', N'Workspace', N'WorkSpaceName', 'prefix', 10, 1),
('PowerBI', N'Workspaces', N'Member added or removed', N'MembershipInformation[].MemberEmail', 'prefix', 20, 1),
('PowerBI', N'Workspaces', N'App name', N'AppName', 'prefix', 30, 1),
('PowerBI', N'Workspaces', N'App permissions', N'OrgAppPermission', 'contains', 40, 1),
('PowerBI', N'Workspaces', N'Capacity', N'CapacityName', 'prefix', 50, 0),
('PowerBI', N'Datasets and refresh', N'Dataset', N'DatasetName', 'prefix', 10, 1),
('PowerBI', N'Datasets and refresh', N'Workspace', N'WorkSpaceName', 'prefix', 20, 1),
('PowerBI', N'Datasets and refresh', N'Dataflow', N'DataflowName', 'prefix', 30, 0),
('PowerBI', N'Datasets and refresh', N'Refresh type', N'RefreshType', 'exact', 40, 0),
('PowerBI', N'Datasets and refresh', N'Succeeded', N'IsSuccess', 'exact', 50, 1),
('PowerBI', N'Admin and gateways', N'Setting state', N'SwitchState', 'contains', 10, 1),
('PowerBI', N'Admin and gateways', N'Gateway', N'GatewayName', 'prefix', 20, 0),
('PowerBI', N'Admin and gateways', N'Data source type', N'DatasourceType', 'exact', 30, 0),
('PowerBI', N'Labels and policy', N'Item name', N'ItemName', 'prefix', 10, 1),
('PowerBI', N'Labels and policy', N'Label', N'SensitivityLabelId', 'exact', 20, 0),
('PowerBI', N'Labels and policy', N'Data classification', N'DataClassification', 'exact', 30, 1),
('PowerPlatform', N'Apps', N'App name', N'PropertyCollection[Name=powerplatform.analytics.resource.power_app.display_name].Value', 'prefix', 10, 1),
('PowerPlatform', N'Apps', N'App id', N'PropertyCollection[Name=powerplatform.analytics.resource.power_app.id].Value', 'exact', 20, 1),
('PowerPlatform', N'Apps', N'Environment', N'PropertyCollection[Name=powerplatform.analytics.resource.environment.name].Value', 'prefix', 30, 1),
('PowerPlatform', N'Apps', N'Succeeded', N'PropertyCollection[Name=powerplatform.analytics.operation.is_successful].Value', 'exact', 40, 1),
('PowerPlatform', N'Apps', N'Acting as (admin or maker)', N'PropertyCollection[Name=enduser.role].Value', 'exact', 50, 1),
('PowerPlatform', N'Apps', N'Browser or app', N'PropertyCollection[Name=user_agent.original].Value', 'contains', 60, 1),
('PowerPlatform', N'Flows', N'Flow name', N'FlowDisplayName', 'prefix', 10, 0),
('PowerPlatform', N'Flows', N'Connectors used', N'FlowConnectorNames', 'contains', 20, 1),
('PowerPlatform', N'Flows', N'Shared with', N'RecipientUPN', 'prefix', 30, 1),
('PowerPlatform', N'Flows', N'Permission given (2 run-only, 3 owner)', N'SharingPermission', 'exact', 40, 1),
('PowerPlatform', N'Flows', N'Done by user or admin (1 user, 2 admin)', N'UserTypeInitiated', 'exact', 50, 1),
('PowerPlatform', N'Flows', N'Licence', N'LicenseDisplayName', 'prefix', 60, 1),
('PowerPlatform', N'Power Pages sites', N'Site name', N'PropertyCollection[Name=powerplatform.analytics.resource.display_name].Value', 'prefix', 10, 0),
('PowerPlatform', N'Power Pages sites', N'Environment', N'PropertyCollection[Name=powerplatform.analytics.resource.environment.id].Value', 'exact', 20, 0),
('PowerPlatform', N'Power Pages sites', N'Any detail', N'PropertyCollection[].Value', 'contains', 30, 0),
('PowerPlatform', N'Environments and policies', N'Environment id', N'PropertyCollection[Name=powerplatform.analytics.resource.environment.id].Value', 'exact', 10, 1),
('PowerPlatform', N'Environments and policies', N'Policy name', N'PropertyCollection[Name=powerplatform.analytics.resource.display_name].Value', 'prefix', 20, 1),
('PowerPlatform', N'Environments and policies', N'Policy action', N'PropertyCollection[Name=powerplatform.analytics.resource.tenant.governance.api_policy.operation_name].Value', 'exact', 30, 1),
('PowerPlatform', N'Environments and policies', N'Lockbox state', N'PropertyCollection[Name=powerplatform.analytics.resource.tenant.lockbox.request.state].Value', 'exact', 40, 1),
('PowerPlatform', N'Environments and policies', N'Done by', N'PropertyCollection[Name=enduser.principal_name].Value', 'prefix', 50, 1),
('Dataverse', N'Records (Dataverse)', N'Table', N'EntityName', 'exact', 10, 1),
('Dataverse', N'Records (Dataverse)', N'Record id', N'EntityId', 'exact', 20, 1),
('Dataverse', N'Records (Dataverse)', N'Record''s name', N'PrimaryFieldValue', 'prefix', 30, 1),
('Dataverse', N'Records (Dataverse)', N'Environment', N'CrmOrganizationUniqueName', 'exact', 40, 1),
('Dataverse', N'Records (Dataverse)', N'Environment address', N'InstanceUrl', 'prefix', 50, 1),
('Dataverse', N'Records (Dataverse)', N'Columns touched', N'Fields', 'contains', 60, 1),
('Dataverse', N'Records (Dataverse)', N'Query used', N'Query', 'contains', 70, 1),
('CopilotStudio', N'Agents', N'Agent name', N'BotSchemaName', 'prefix', 10, 0),
('CopilotStudio', N'Agents', N'Agent id', N'BotId', 'exact', 20, 0),
('CopilotStudio', N'Agents', N'Environment', N'BotUdpEnvironmentId', 'exact', 30, 0),
('CopilotStudio', N'Agent building blocks', N'Agent name', N'BotSchemaName', 'prefix', 10, 0),
('CopilotStudio', N'Agent building blocks', N'Component name', N'BotComponentSchemaName', 'prefix', 20, 0),
('CopilotStudio', N'Agent building blocks', N'Component type', N'BotComponentType', 'exact', 30, 0),
('SharePoint', N'', N'Browser or app', N'UserAgent', 'contains', 900, 1),
('SharePoint', N'', N'App used', N'AppAccessContext.ClientAppName', 'prefix', 900, 1),
('PowerBI', N'', N'Browser or app', N'UserAgent', 'contains', 900, 1),
('PowerBI', N'', N'Workspace', N'WorkSpaceName', 'prefix', 900, 1),
('PowerPlatform', N'', N'Any detail', N'PropertyCollection[].Value', 'contains', 900, 1),
('Dataverse', N'', N'Table', N'EntityName', 'exact', 900, 1),
('Teams', N'', N'Team', N'TeamName', 'prefix', 900, 0),
('Teams', N'', N'Channel', N'ChannelName', 'prefix', 910, 0),
('Exchange', N'', N'Mailbox', N'MailboxOwnerUPN', 'prefix', 900, 0),
('Exchange', N'', N'Mail app', N'ClientInfoString', 'contains', 910, 0)
;

/* OneDrive's filters are SharePoint's, for the kinds of activity the two share and for every kind. */
INSERT INTO @filter (SourceKey, Category, Label, Element, Match, SortOrder, Confirmed)
SELECT 'OneDrive', f.Category, f.Label, f.Element, f.Match, f.SortOrder, f.Confirmed
FROM @filter AS f
WHERE f.SourceKey = 'SharePoint' AND f.Category IN (N'', N'Files and folders', N'Sharing and access', N'Sync', N'Labels and policy');

MERGE app.InteractionFilter AS t
USING @filter AS s ON t.SourceKey = s.SourceKey AND t.Category = s.Category AND t.Label = s.Label
WHEN MATCHED AND t.Edited = 0 AND (t.Element <> s.Element OR t.Match <> s.Match OR t.SortOrder <> s.SortOrder OR t.Confirmed <> s.Confirmed)
    THEN UPDATE SET Element = s.Element, Match = s.Match, SortOrder = s.SortOrder, Confirmed = s.Confirmed
WHEN NOT MATCHED BY TARGET
    THEN INSERT (SourceKey, Category, Label, Element, Match, SortOrder, Confirmed) VALUES (s.SourceKey, s.Category, s.Label, s.Element, s.Match, s.SortOrder, s.Confirmed);

DECLARE @label TABLE (SourceKey VARCHAR(32) NOT NULL, Element NVARCHAR(1200) COLLATE Latin1_General_100_BIN2 NOT NULL, Label NVARCHAR(200) NOT NULL);
INSERT INTO @label (SourceKey, Element, Label) VALUES
('', N'CreationTime', N'When'),
('', N'UserId', N'Person'),
('', N'UserKey', N'Person''s directory id'),
('', N'UserType', N'Kind of account'),
('', N'UserUPN', N'Person (sign-in name)'),
('', N'UserUpn', N'Person (sign-in name)'),
('', N'ClientIP', N'IP address'),
('', N'UserAgent', N'Browser or app'),
('', N'Workload', N'Service'),
('', N'RecordType', N'Record type'),
('', N'Operation', N'What happened'),
('', N'ResultStatus', N'Outcome'),
('', N'ObjectId', N'Full address of the item'),
('', N'OrganizationId', N'Tenant id'),
('', N'Id', N'Record id'),
('', N'Scope', N'Cloud or on-premises'),
('', N'CorrelationId', N'Related-events id'),
('', N'AppAccessContext.ClientAppName', N'App used'),
('', N'AppAccessContext.ClientAppId', N'App id'),
('', N'ApplicationDisplayName', N'App used'),
('', N'ApplicationId', N'App id'),
('', N'Site', N'Site id'),
('', N'SiteUrl', N'Site'),
('', N'SourceRelativeUrl', N'Folder'),
('', N'SourceFileName', N'File name'),
('', N'SourceFileExtension', N'File type'),
('', N'DestinationRelativeUrl', N'Destination folder'),
('', N'DestinationFileName', N'New file name'),
('', N'DestinationFileExtension', N'New file type'),
('', N'ItemType', N'Kind of item'),
('', N'EventSource', N'Raised by'),
('', N'SourceName', N'Triggered by'),
('', N'ListId', N'List id'),
('', N'ListItemUniqueId', N'List item id'),
('', N'ListTitle', N'List name'),
('', N'IsWorkflow', N'Done by a workflow'),
('', N'MachineId', N'Computer'),
('', N'MachineDomainInfo', N'Computer''s domain'),
('', N'TargetUserOrGroupName', N'Shared with'),
('', N'TargetUserOrGroupType', N'Shared with (guest, member or group)'),
('', N'UserSharedWith', N'Shared with'),
('', N'SharingType', N'Permission given'),
('', N'UniqueSharingId', N'Sharing id'),
('', N'EventData', N'Details'),
('', N'ModifiedProperties[].Name', N'Setting changed'),
('', N'ModifiedProperties[].NewValue', N'New value'),
('', N'ModifiedProperties[].OldValue', N'Previous value'),
('', N'SensitivityLabelId', N'Sensitivity label'),
('', N'SourceLabel', N'Label before'),
('', N'DestinationLabel', N'Label after'),
('', N'SensitivityLabelOwnerEmail', N'Label owner'),
('', N'ReportName', N'Report name'),
('', N'DashboardName', N'Dashboard name'),
('', N'DatasetName', N'Dataset'),
('', N'WorkSpaceName', N'Workspace'),
('', N'ItemName', N'Item name'),
('', N'AppName', N'App name'),
('', N'CapacityName', N'Capacity'),
('', N'DataClassification', N'Data classification'),
('', N'DistributionMethod', N'How it was reached'),
('', N'ConsumptionMethod', N'How it was viewed'),
('', N'IsSuccess', N'Succeeded'),
('', N'SwitchState', N'Setting state'),
('', N'SharingInformation[].RecipientEmail', N'Shared with (email)'),
('', N'SharingInformation[].RecipientName', N'Shared with (name)'),
('', N'SharingInformation[].ResharePermission', N'Permission given'),
('', N'MembershipInformation[].MemberEmail', N'Member'),
('', N'OrgAppPermission', N'App permissions'),
('', N'FlowDisplayName', N'Flow name'),
('', N'FlowDetailsUrl', N'Link to the flow'),
('', N'FlowConnectorNames', N'Connectors used'),
('', N'SharingPermission', N'Permission given'),
('', N'RecipientUPN', N'Shared with'),
('', N'LicenseDisplayName', N'Licence'),
('', N'UserTypeInitiated', N'Done by user or admin'),
('', N'PropertyCollection[].Name', N'Detail name'),
('', N'PropertyCollection[].Value', N'Detail value'),
('', N'EntityName', N'Table'),
('', N'EntityId', N'Record id'),
('', N'PrimaryFieldValue', N'Record''s name'),
('', N'Message', N'Action'),
('', N'Fields', N'Columns touched'),
('', N'Query', N'Query used'),
('', N'QueryResults', N'Records returned'),
('', N'CrmOrganizationUniqueName', N'Environment'),
('', N'InstanceUrl', N'Environment address'),
('', N'ItemUrl', N'Link to the record'),
('', N'ServiceName', N'Service that logged it'),
('', N'SystemUserId', N'Dataverse user id'),
('', N'BotSchemaName', N'Agent name'),
('', N'BotId', N'Agent id')
;

MERGE app.FieldLabel AS t
USING (SELECT SourceKey, Element, Label, CAST(HASHBYTES('SHA2_256', Element) AS BINARY(32)) AS ElementHash FROM @label) AS s
    ON t.SourceKey = s.SourceKey AND t.ElementHash = s.ElementHash
WHEN MATCHED AND t.Edited = 0 AND t.Label <> s.Label THEN UPDATE SET Label = s.Label
WHEN NOT MATCHED BY TARGET THEN INSERT (SourceKey, Element, Label) VALUES (s.SourceKey, s.Element, s.Label);

DECLARE @value TABLE (SourceKey VARCHAR(32) NOT NULL, Element NVARCHAR(1200) COLLATE Latin1_General_100_BIN2 NOT NULL,
                      Value NVARCHAR(200) COLLATE Latin1_General_100_BIN2 NOT NULL, Label NVARCHAR(200) NOT NULL);
INSERT INTO @value (SourceKey, Element, Value, Label) VALUES
('', N'ItemType', N'File', N'File'), ('', N'ItemType', N'Folder', N'Folder'), ('', N'ItemType', N'Web', N'Subsite'),
('', N'ItemType', N'Site', N'Site'), ('', N'ItemType', N'Tenant', N'The whole organization'),
('', N'ItemType', N'DocumentLibrary', N'Document library'), ('', N'ItemType', N'Page', N'Page'), ('', N'ItemType', N'List', N'List'),
('', N'ItemType', N'ListItem', N'List item'),
('', N'TargetUserOrGroupType', N'Member', N'Person in your organization'), ('', N'TargetUserOrGroupType', N'Guest', N'Guest from outside'),
('', N'TargetUserOrGroupType', N'SharePointGroup', N'SharePoint group'), ('', N'TargetUserOrGroupType', N'SecurityGroup', N'Security group'),
('', N'TargetUserOrGroupType', N'Partner', N'Partner'),
('', N'SharingPermission', N'2', N'Can run only'), ('', N'SharingPermission', N'3', N'Owner'),
('', N'UserTypeInitiated', N'1', N'A user'), ('', N'UserTypeInitiated', N'2', N'An admin'),
('', N'UserType', N'0', N'Regular user'), ('', N'UserType', N'1', N'Mailbox owner'), ('', N'UserType', N'2', N'Admin'),
('', N'UserType', N'3', N'Microsoft datacenter admin'), ('', N'UserType', N'4', N'System account'), ('', N'UserType', N'5', N'App'),
('', N'UserType', N'6', N'Service principal'), ('', N'UserType', N'7', N'Custom policy'), ('', N'UserType', N'8', N'System policy'),
('', N'IsSuccess', N'true', N'Yes'), ('', N'IsSuccess', N'false', N'No'),
('', N'IsWorkflow', N'true', N'Yes'), ('', N'IsWorkflow', N'false', N'No'),
('', N'ResultStatus', N'Succeeded', N'Succeeded'), ('', N'ResultStatus', N'Failed', N'Failed'), ('', N'ResultStatus', N'PartiallySucceeded', N'Partly succeeded');

MERGE app.ValueLabel AS t
USING (SELECT SourceKey, Element, Value, Label, CAST(HASHBYTES('SHA2_256', Element) AS BINARY(32)) AS ElementHash FROM @value) AS s
    ON t.SourceKey = s.SourceKey AND t.ElementHash = s.ElementHash AND t.Value = s.Value
WHEN MATCHED AND t.Edited = 0 AND t.Label <> s.Label THEN UPDATE SET Label = s.Label
WHEN NOT MATCHED BY TARGET THEN INSERT (SourceKey, Element, Value, Label) VALUES (s.SourceKey, s.Element, s.Value, s.Label);
GO
