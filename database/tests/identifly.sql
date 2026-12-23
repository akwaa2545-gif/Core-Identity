-- Run on a fresh schema in a caller-owned transaction that will be rolled back.
-- Rehearse migration + migration + this file in the same transaction.
IF @@TRANCOUNT = 0 OR DB_NAME() <> N'CoreIdentity'
    THROW 51100, 'Tests require an open rehearsal transaction in CoreIdentity.', 1;
IF OBJECT_ID(N'dbo.IdentiflyObservation', 'U') IS NULL
    THROW 51101, 'Identifly has not been installed.', 1;
IF EXISTS (SELECT 1 FROM dbo.IdentiflySyncRun)
    THROW 51102, 'The test database must be empty.', 1;
IF NOT EXISTS (
    SELECT 1 FROM sys.indexes i WHERE i.object_id = OBJECT_ID('dbo.IdentiflyObservation')
      AND INDEX_COL('dbo.IdentiflyObservation', i.index_id, 1) = 'AccountId'
)
    THROW 51114, 'Account history lookup needs a leading account key.', 1;

DECLARE @first uniqueidentifier = NEWID(), @second uniqueidentifier = NEWID(),
        @late uniqueidentifier = NEWID(), @failed uniqueidentifier = NEWID(),
        @time datetime2(3) = '2025-01-01T00:00:00', @account bigint,
        @a bigint, @b bigint, @silent bigint, @old bigint, @current bigint;
INSERT dbo.IdentiflySyncRun (RunId, StartedAtUtc, FinishedAtUtc, RunStatus)
VALUES (@first, @time, @time, 'Succeeded'), (@second, @time, @time, 'Succeeded'),
       (@late, @time, @time, 'Succeeded'), (@failed, @time, @time, 'Failed');
INSERT dbo.IdentiflyDirectoryAccount
    (DirectoryGuid, DomainName, AccountName, EmployeeId, EmployeeNumber, DisplayName, IsEnabled, DirectoryCheckedAtUtc)
VALUES (NEWID(), N'TEST', N'000012', N'001', N'002', N'Synthetic User', 1, @time);
SET @account = SCOPE_IDENTITY();
INSERT dbo.IdentiflyComputer (SourceInstance, HardwareKey) VALUES (N'test', N'pc-a');
SET @a = SCOPE_IDENTITY();
INSERT dbo.IdentiflyComputer (SourceInstance, HardwareKey) VALUES (N'test', N'pc-b');
SET @b = SCOPE_IDENTITY();
INSERT dbo.IdentiflyComputer (SourceInstance, HardwareKey) VALUES (N'test', N'pc-offline');
SET @silent = SCOPE_IDENTITY();

INSERT dbo.IdentiflyObservation (RunId, ComputerId, ComputerName, ReportedAtUtc, ReportedLogin, AccountId, LoginState)
VALUES (@first, @a, N'OLD-PC', @time, N'TEST\000012', @account, 'Matched');
SET @old = SCOPE_IDENTITY();
INSERT dbo.IdentiflyObservationIP (ObservationId, AddressBytes)
VALUES (@old, 0xC0000201), (@old, 0x20010DB8000000000000000000000001);
INSERT dbo.IdentiflyObservation (RunId, ComputerId, ComputerName, ReportedAtUtc, ReportedLogin, AccountId, LoginState)
VALUES (@first, @b, N'PC-B', @time, NULL, NULL, 'Unknown'),
       (@first, @silent, N'PC-OFFLINE', @time, N'TEST\000012', @account, 'Matched'),
       (@second, @a, N'NEW-PC', DATEADD(minute, 2, @time), NULL, NULL, 'SignedOut'),
       (@late, @a, N'OLD-PC', DATEADD(minute, 1, @time), N'TEST\other', NULL, 'Unresolved'),
       (@failed, @a, N'NEW-PC', DATEADD(minute, 3, @time), N'TEST\000012', @account, 'Matched'),
       (@second, @b, N'PC-B', DATEADD(minute, 2, @time), N'TEST\000012', @account, 'Matched');
SET @current = (SELECT ObservationId FROM dbo.IdentiflyObservation WHERE RunId = @second AND ComputerId = @b);
INSERT dbo.IdentiflyObservationIP (ObservationId, AddressBytes) VALUES (@current, 0xC0000201);
INSERT dbo.IdentiflyObservationIP (ObservationId, AddressBytes)
SELECT ObservationId, 0xC0000201 FROM dbo.IdentiflyObservation WHERE ComputerId = @silent;
IF (SELECT COUNT(*) FROM dbo.IdentiflyObservationIP WHERE ObservationId = @old) <> 2
    THROW 51103, 'Original addresses were lost.', 1;

-- Choose the latest successful report before filtering for a specific login or address.
;WITH Reports AS (
    SELECT o.*, ROW_NUMBER() OVER (PARTITION BY o.ComputerId
        ORDER BY o.ReportedAtUtc DESC, o.CollectedAtUtc DESC, o.ObservationId DESC) AS seq
    FROM dbo.IdentiflyObservation o
    JOIN dbo.IdentiflySyncRun r ON r.RunId = o.RunId AND r.RunStatus = 'Succeeded'
)
SELECT r.ComputerId, r.ComputerName, r.LoginState, r.AccountId, r.ReportedAtUtc, i.AddressBytes
INTO #IdentiflyLatest FROM Reports r
LEFT JOIN dbo.IdentiflyObservationIP i ON i.ObservationId = r.ObservationId
WHERE r.seq = 1;
IF (SELECT COUNT(*) FROM #IdentiflyLatest) <> 3
   OR NOT EXISTS (SELECT 1 FROM #IdentiflyLatest WHERE ComputerId = @a AND ComputerName = 'NEW-PC'
        AND LoginState = 'SignedOut' AND AccountId IS NULL AND AddressBytes IS NULL)
   OR NOT EXISTS (SELECT 1 FROM #IdentiflyLatest WHERE ComputerId = @b
        AND AccountId = @account AND AddressBytes = 0xC0000201)
    THROW 51104, 'Latest login, reassignment, late report or sign-out check failed.', 1;
-- The backend supplies the freshness window. Old reports remain available for history.
DECLARE @freshSinceUtc datetime2(3) = DATEADD(minute, 1, @time);
IF (SELECT COUNT(*) FROM #IdentiflyLatest WHERE AddressBytes = 0xC0000201) <> 2
   OR (SELECT COUNT(*) FROM #IdentiflyLatest WHERE AddressBytes = 0xC0000201
        AND ReportedAtUtc >= @freshSinceUtc) <> 1
   OR EXISTS (SELECT 1 FROM #IdentiflyLatest WHERE ComputerId = @silent AND ReportedAtUtc >= @freshSinceUtc)
    THROW 51113, 'An offline computer was treated as a fresh IP match.', 1;
DROP TABLE #IdentiflyLatest;

-- Deliberate constraint violations must fail without aborting the outer rehearsal.
SET XACT_ABORT OFF;
BEGIN TRY
    INSERT dbo.IdentiflyComputer (SourceInstance, HardwareKey) VALUES (N'test', N'pc-b');
    THROW 51105, 'Accepted a duplicate source computer.', 1;
END TRY BEGIN CATCH
    IF ERROR_NUMBER() NOT IN (2601, 2627) THROW;
END CATCH;
BEGIN TRY
    INSERT dbo.IdentiflyObservation (RunId, ComputerId, ComputerName, ReportedAtUtc, LoginState)
    VALUES (@first, @a, N'PC', @time, 'Unknown');
    THROW 51106, 'Accepted duplicate snapshot.', 1;
END TRY BEGIN CATCH
    IF ERROR_NUMBER() NOT IN (2601, 2627) THROW;
END CATCH;
BEGIN TRY
    INSERT dbo.IdentiflyObservationIP (ObservationId, AddressBytes) VALUES (@old, 0xC0000201);
    THROW 51107, 'Accepted a duplicate address.', 1;
END TRY BEGIN CATCH
    IF ERROR_NUMBER() NOT IN (2601, 2627) THROW;
END CATCH;
BEGIN TRY
    INSERT dbo.IdentiflyObservationIP (ObservationId, AddressBytes) VALUES (@old, 0x010203);
    THROW 51108, 'Accepted a malformed address.', 1;
END TRY BEGIN CATCH
    IF ERROR_NUMBER() <> 547 THROW;
END CATCH;
BEGIN TRY
    INSERT dbo.IdentiflyObservationIP (ObservationId, AddressBytes) VALUES (-1, 0xC0000201);
    THROW 51109, 'Accepted an orphan address.', 1;
END TRY BEGIN CATCH
    IF ERROR_NUMBER() <> 547 THROW;
END CATCH;
BEGIN TRY
    INSERT dbo.IdentiflyObservation (RunId, ComputerId, ComputerName, ReportedAtUtc, LoginState)
    VALUES (@late, @b, N'PC', @time, 'Matched');
    THROW 51110, 'Accepted a matched session without an account.', 1;
END TRY BEGIN CATCH
    IF ERROR_NUMBER() <> 547 THROW;
END CATCH;
BEGIN TRY
    INSERT dbo.IdentiflyObservation (RunId, ComputerId, ComputerName, ReportedAtUtc, LoginState)
    VALUES (@late, @b, N'PC', NULL, 'Unknown');
    THROW 51111, 'Accepted a missing source timestamp.', 1;
END TRY BEGIN CATCH
    IF ERROR_NUMBER() <> 515 THROW;
END CATCH;
SET XACT_ABORT ON;
IF XACT_STATE() <> 1 THROW 51112, 'Rehearsal transaction state is invalid.', 1;
SELECT 'Identifly mapping checks passed' AS Result;
