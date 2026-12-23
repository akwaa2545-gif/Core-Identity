-- Run in CoreIdentity. One row per address. A computer with no address still has one row.
-- The source reports its last observed login. Use SSO for authentication.
IF DB_NAME() <> N'CoreIdentity' THROW 51220, 'Select CoreIdentity.', 1;

-- Set the site values from config.local.json. For an application, remove
-- these declarations and bind the three typed parameters in the SQL driver.
DECLARE @SourceInstance nvarchar(255) = N'bigfix.example.org',
        @ComputerPrefix nvarchar(32) = N'LAB',
        @AddressBytes varbinary(16) = NULL; -- NULL for all, 0xC0000201 for 192.0.2.1

;WITH Ranked AS (
    SELECT o.*, ROW_NUMBER() OVER (
        PARTITION BY o.ComputerId
        ORDER BY o.ReportedAtUtc DESC, o.CollectedAtUtc DESC, o.ObservationId DESC
    ) AS Position
    FROM dbo.IdentiflyObservation AS o
    JOIN dbo.IdentiflyComputer AS c ON c.ComputerId = o.ComputerId
    JOIN dbo.IdentiflySyncRun AS r ON r.RunId = o.RunId
    WHERE c.SourceInstance = @SourceInstance AND r.RunStatus = 'Succeeded'
), Latest AS (
    SELECT o.ComputerId, o.ComputerName, o.ReportedLogin, o.LoginState, o.AccountId,
           o.ReportedAtUtc, o.CollectedAtUtc, ip.AddressBytes,
           CONVERT(varchar(32), ip.AddressBytes, 2) AS HexIP,
           COUNT(ip.AddressBytes) OVER (PARTITION BY ip.AddressBytes) AS ComputersReportingIP
    FROM Ranked AS o
    LEFT JOIN dbo.IdentiflyObservationIP AS ip ON ip.ObservationId = o.ObservationId
    WHERE o.Position = 1
      AND LEFT(o.ComputerName, LEN(@ComputerPrefix)) COLLATE Latin1_General_100_CI_AS = @ComputerPrefix
)
SELECT l.ComputerName,
       CASE DATALENGTH(l.AddressBytes)
           WHEN 4 THEN CONCAT(CONVERT(tinyint,SUBSTRING(l.AddressBytes,1,1)),'.',
                              CONVERT(tinyint,SUBSTRING(l.AddressBytes,2,1)),'.',
                              CONVERT(tinyint,SUBSTRING(l.AddressBytes,3,1)),'.',
                              CONVERT(tinyint,SUBSTRING(l.AddressBytes,4,1)))
           WHEN 16 THEN LOWER(CONCAT(SUBSTRING(l.HexIP,1,4),':',SUBSTRING(l.HexIP,5,4),':',
                                    SUBSTRING(l.HexIP,9,4),':',SUBSTRING(l.HexIP,13,4),':',
                                    SUBSTRING(l.HexIP,17,4),':',SUBSTRING(l.HexIP,21,4),':',
                                    SUBSTRING(l.HexIP,25,4),':',SUBSTRING(l.HexIP,29,4)))
       END AS IPAddress,
       l.ComputersReportingIP, l.ReportedLogin, l.LoginState,
       a.DomainName + N'\' + a.AccountName AS DomainLogin,
       a.EmployeeId, a.EmployeeNumber, a.DisplayName, a.IsEnabled,
       l.ReportedAtUtc, DATEDIFF(MINUTE,l.ReportedAtUtc,SYSUTCDATETIME()) AS ReportAgeMinutes,
       l.CollectedAtUtc, a.DirectoryCheckedAtUtc
FROM Latest AS l
LEFT JOIN dbo.IdentiflyDirectoryAccount AS a ON a.AccountId = l.AccountId
WHERE @AddressBytes IS NULL OR l.AddressBytes = @AddressBytes
ORDER BY l.ComputerName, l.ComputerId, l.AddressBytes;
