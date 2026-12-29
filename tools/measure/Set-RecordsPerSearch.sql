/*
    Set-RecordsPerSearch.sql

    How many records each audit search is sized to hold (RecordsPerSearch in audit.PipelineSetting). From 1.1.17,
    0 (or Auto, or no row) leaves it to the load, which chooses for each load from how busy the source has been
    and how many of the day's searches are left; before 1.1.17, not set means 1,000,000. A load runs up to 12 searches at once, so a smaller size means more searches side by
    side and a faster download for a load of a few million records, at the cost of more of the day's searches
    (MaxSubmissionsPer24h). Use the larger size while catching up on weeks of records and the daily searches
    are scarce; use a smaller one, such as 250,000, once the load keeps up and most of the day's searches are
    unused (Health shows how many are in use).

    Rough count of searches a day = records a day / RecordsPerSearch, for each source. 7 million records a day
    at 250,000 is about 28 searches.

    Run it in SSMS, in the application's database, as someone who may change audit.PipelineSetting. It is safe
    while a load runs: the running load keeps the size it started with, and the next load uses the new one.
    To go back, run it again with 1000000, or with 0 for the load to choose. Any other value under 10,000 or
    over 5,000,000 is brought into that range by the load.
*/
DECLARE @RecordsPerSearch INT = 250000;   -- the new size

SELECT 'before' AS [When], Name, Value, UpdatedUtc, UpdatedBy FROM audit.PipelineSetting WHERE Name = N'RecordsPerSearch';

IF EXISTS (SELECT 1 FROM audit.PipelineSetting WHERE Name = N'RecordsPerSearch')
    UPDATE audit.PipelineSetting
    SET Value = CONVERT(NVARCHAR(20), @RecordsPerSearch), UpdatedUtc = SYSUTCDATETIME(), UpdatedBy = SUSER_SNAME()
    WHERE Name = N'RecordsPerSearch';
ELSE
    INSERT INTO audit.PipelineSetting (Name, Value, UpdatedUtc, UpdatedBy)
    VALUES (N'RecordsPerSearch', CONVERT(NVARCHAR(20), @RecordsPerSearch), SYSUTCDATETIME(), SUSER_SNAME());

SELECT 'after' AS [When], Name, Value, UpdatedUtc, UpdatedBy FROM audit.PipelineSetting WHERE Name = N'RecordsPerSearch';
