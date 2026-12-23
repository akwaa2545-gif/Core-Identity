IF DB_NAME() <> N'CoreIdentity' OR @@TRANCOUNT = 0
    THROW 51200, 'Expected an open transaction in CoreIdentity.', 1;

SET NOCOUNT ON;
SET XACT_ABORT ON;
IF NOT EXISTS (SELECT 1 FROM #IdentiflyReports)
    THROW 51203, 'Refusing to publish an empty snapshot.', 1;
DECLARE @lock int, @status varchar(12),
        @computers int = 0, @accounts int = 0, @updated int = 0,
        @reports int = 0, @addresses int = 0;

-- Directory accounts can be shared by more than one source. Serialize the
-- short publication step only, after both bulk copies are finished.
EXEC @lock = sys.sp_getapplock @Resource = 'Identifly:publish',
    @LockMode = 'Exclusive', @LockOwner = 'Transaction', @LockTimeout = 10000;
IF @lock < 0 THROW 51201, 'Could not acquire the Identifly publication lock.', 1;

SELECT @status = RunStatus FROM dbo.IdentiflySyncRun WHERE RunId = @RunId;
IF @status IS NOT NULL AND @status <> 'Succeeded'
    THROW 51202, 'Run ID is already in use by an incomplete or failed run.', 1;

IF @status IS NULL
BEGIN
    INSERT dbo.IdentiflySyncRun (RunId) VALUES (@RunId);

    -- Fresh AD metadata is useful even when the source report is unchanged.
    SELECT *, ROW_NUMBER() OVER (PARTITION BY DirectoryGuid
        ORDER BY DirectoryCheckedAtUtc DESC, RowNo DESC) AS DirectoryRank
    INTO #AccountCandidates
    FROM #IdentiflyReports WHERE DirectoryGuid IS NOT NULL;

    UPDATE a SET DomainName = s.DomainName, AccountName = s.AccountName,
        EmployeeId = COALESCE(NULLIF(s.EmployeeId, N''), a.EmployeeId),
        EmployeeNumber = COALESCE(NULLIF(s.EmployeeNumber, N''), a.EmployeeNumber),
        DisplayName = COALESCE(NULLIF(s.DisplayName, N''), a.DisplayName),
        IsEnabled = s.IsEnabled, DirectoryCheckedAtUtc = s.DirectoryCheckedAtUtc
    FROM dbo.IdentiflyDirectoryAccount a
    JOIN #AccountCandidates s ON s.DirectoryGuid = a.DirectoryGuid AND s.DirectoryRank = 1
    WHERE s.DirectoryCheckedAtUtc > a.DirectoryCheckedAtUtc;
    SET @updated = @@ROWCOUNT;

    INSERT dbo.IdentiflyDirectoryAccount
        (DirectoryGuid, DomainName, AccountName, EmployeeId, EmployeeNumber, DisplayName,
         IsEnabled, DirectoryCheckedAtUtc)
    SELECT DirectoryGuid, DomainName, AccountName, NULLIF(EmployeeId, N''), NULLIF(EmployeeNumber, N''),
           NULLIF(DisplayName, N''), IsEnabled, DirectoryCheckedAtUtc
    FROM #AccountCandidates s
    WHERE DirectoryRank = 1 AND NOT EXISTS (
        SELECT 1 FROM dbo.IdentiflyDirectoryAccount a WHERE a.DirectoryGuid = s.DirectoryGuid
    );
    SET @accounts = @@ROWCOUNT;

    ;WITH Candidates AS (
        SELECT *, ROW_NUMBER() OVER (PARTITION BY HardwareKey
            ORDER BY ReportedAtUtc DESC, CollectedAtUtc DESC,
                     CASE WHEN DirectoryGuid IS NULL THEN 1 ELSE 0 END, RowNo DESC) AS ReportRank
        FROM #IdentiflyReports
    )
    SELECT * INTO #Snapshot FROM Candidates WHERE ReportRank = 1;

    INSERT dbo.IdentiflyComputer (SourceInstance, HardwareKey)
    SELECT @SourceInstance, s.HardwareKey FROM #Snapshot s
    WHERE NOT EXISTS (
        SELECT 1 FROM dbo.IdentiflyComputer c
        WHERE c.SourceInstance = @SourceInstance AND c.HardwareKey = s.HardwareKey
    );
    SET @computers = @@ROWCOUNT;

    -- Compare with the last successful version of this source timestamp.
    -- Ignore collection time and address order. Late reports can be retained
    -- for history without replacing a newer ReportedAtUtc.
    -- A reused domain login cannot reassign a previously resolved report.
    -- A new source timestamp or changed login may identify a different account.
    SELECT s.*, c.ComputerId, COALESCE(bound.AccountId, a.AccountId) AS AccountId,
           CASE WHEN bound.AccountId IS NOT NULL THEN 'Matched' ELSE s.LoginState END AS EffectiveState
    INTO #ToPublish
    FROM #Snapshot s
    JOIN dbo.IdentiflyComputer c ON c.SourceInstance = @SourceInstance AND c.HardwareKey = s.HardwareKey
    LEFT JOIN dbo.IdentiflyDirectoryAccount a ON a.DirectoryGuid = s.DirectoryGuid
    OUTER APPLY (
        SELECT TOP (1) o.ObservationId, o.ComputerName, o.ReportedLogin, o.LoginState, o.AccountId
        FROM dbo.IdentiflyObservation o
        JOIN dbo.IdentiflySyncRun r ON r.RunId = o.RunId AND r.RunStatus = 'Succeeded'
        WHERE o.ComputerId = c.ComputerId AND o.ReportedAtUtc = s.ReportedAtUtc
        ORDER BY o.CollectedAtUtc DESC, o.ObservationId DESC
    ) prior
    OUTER APPLY (
        SELECT TOP (1) o.AccountId
        FROM dbo.IdentiflyObservation o
        JOIN dbo.IdentiflySyncRun r ON r.RunId = o.RunId AND r.RunStatus = 'Succeeded'
        WHERE o.ComputerId = c.ComputerId AND o.ReportedAtUtc = s.ReportedAtUtc
          AND o.ReportedLogin = s.ReportedLogin AND o.AccountId IS NOT NULL
        ORDER BY o.CollectedAtUtc, o.ObservationId
    ) bound
    WHERE prior.ObservationId IS NULL OR prior.ComputerName <> s.ComputerName
       OR ISNULL(prior.ReportedLogin, N'') <> ISNULL(s.ReportedLogin, N'')
       OR (COALESCE(bound.AccountId, a.AccountId) IS NOT NULL AND prior.AccountId IS NULL)
       OR EXISTS (
           SELECT ip.AddressBytes FROM #IdentiflyAddresses ip WHERE ip.RowNo = s.RowNo
           EXCEPT
           SELECT ip.AddressBytes FROM dbo.IdentiflyObservationIP ip WHERE ip.ObservationId = prior.ObservationId
       )
       OR EXISTS (
           SELECT ip.AddressBytes FROM dbo.IdentiflyObservationIP ip WHERE ip.ObservationId = prior.ObservationId
           EXCEPT
           SELECT ip.AddressBytes FROM #IdentiflyAddresses ip WHERE ip.RowNo = s.RowNo
       );

    INSERT dbo.IdentiflyObservation
        (RunId, ComputerId, ComputerName, ReportedAtUtc, CollectedAtUtc, ReportedLogin, AccountId, LoginState)
    SELECT @RunId, ComputerId, ComputerName, ReportedAtUtc, CollectedAtUtc, ReportedLogin, AccountId, EffectiveState
    FROM #ToPublish;
    SET @reports = @@ROWCOUNT;

    INSERT dbo.IdentiflyObservationIP (ObservationId, AddressBytes)
    SELECT o.ObservationId, ip.AddressBytes
    FROM #ToPublish p
    JOIN dbo.IdentiflyObservation o ON o.RunId = @RunId AND o.ComputerId = p.ComputerId
    JOIN #IdentiflyAddresses ip ON ip.RowNo = p.RowNo;
    SET @addresses = @@ROWCOUNT;

    UPDATE dbo.IdentiflySyncRun SET FinishedAtUtc = SYSUTCDATETIME(), RunStatus = 'Succeeded'
    WHERE RunId = @RunId;
END;

DROP TABLE #IdentiflyAddresses, #IdentiflyReports;
SELECT @computers AS ComputersInserted, @accounts AS AccountsInserted, @updated AS AccountsUpdated,
       @reports AS ObservationsInserted, @addresses AS AddressesInserted,
       CONVERT(bit, CASE WHEN @status = 'Succeeded' THEN 1 ELSE 0 END) AS AlreadySucceeded;
