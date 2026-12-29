/*
    Check-SearchLimit.sql

    When the day's audit searches free up. The limit (MaxSubmissionsPer24h in audit.PipelineSetting) is a rolling
    24 hours: each search stops counting 24 hours after it was submitted, so there is no single reset time.
    Run it in SSMS, in the application's database. It only reads, and is safe while a load runs.

    FreesUpUtc       the hour (UTC) by whose end that row's searches have all stopped counting
    Searches         how many free up in that hour
    StillUsedBefore  how many are still counted until that hour; the top row is the current total

    A search submitted twice in the running load is counted once here, so the total can be a few lower than the
    "of the day's searches used" in the load's log.
*/
SELECT DATEADD(HOUR, DATEDIFF(HOUR, 0, s.SubmittedUtc) + 24, 0) AS FreesUpUtc,
       COUNT(*) AS Searches,
       SUM(COUNT(*)) OVER (ORDER BY DATEADD(HOUR, DATEDIFF(HOUR, 0, s.SubmittedUtc) + 24, 0) DESC) AS StillUsedBefore
FROM (SELECT SubmittedUtc FROM audit.SearchSubmission
      UNION ALL
      SELECT SubmittedUtc FROM audit.LoadWindow WHERE SubmittedUtc IS NOT NULL) AS s
WHERE s.SubmittedUtc >= DATEADD(HOUR, -24, SYSUTCDATETIME())
GROUP BY DATEADD(HOUR, DATEDIFF(HOUR, 0, s.SubmittedUtc) + 24, 0)
ORDER BY FreesUpUtc;
