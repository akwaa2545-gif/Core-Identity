-- SQL Server 2014+. Select CoreIdentity. Run as one batch, without GO.
-- Rehearse in an outer transaction and roll it back. For deployment, verify
-- the catalog before committing that transaction. Forward-only after commit.
IF DB_NAME() <> N'CoreIdentity'
    THROW 51010, 'Wrong database. Select CoreIdentity.', 1;

SET XACT_ABORT ON;
DECLARE @ownTransaction bit = CASE WHEN @@TRANCOUNT = 0 THEN 1 ELSE 0 END;
BEGIN TRY
    IF @ownTransaction = 1 BEGIN TRANSACTION;

    DECLARE @lockResult int;
    EXEC @lockResult = sys.sp_getapplock
        @Resource = 'Identifly:001', @LockMode = 'Exclusive',
        @LockOwner = 'Transaction', @LockTimeout = 5000;
    IF @lockResult < 0 THROW 51011, 'Could not acquire Identifly migration lock.', 1;

    DECLARE @existing int = (
        SELECT COUNT(*) FROM sys.objects WHERE schema_id = SCHEMA_ID(N'dbo')
        AND name IN (N'IdentiflyDirectoryAccount', N'IdentiflyComputer', N'IdentiflySyncRun',
                      N'IdentiflyObservation', N'IdentiflyObservationIP')
    );
    IF @existing > 0 AND (
        @existing <> 5 OR OBJECT_ID(N'dbo.PK_IdentiflyDirectoryAccount', 'PK') IS NULL
        OR OBJECT_ID(N'dbo.PK_IdentiflyComputer', 'PK') IS NULL
        OR OBJECT_ID(N'dbo.PK_IdentiflySyncRun', 'PK') IS NULL
        OR OBJECT_ID(N'dbo.PK_IdentiflyObservation', 'PK') IS NULL
        OR OBJECT_ID(N'dbo.PK_IdentiflyObservationIP', 'PK') IS NULL
    )
        THROW 51012, 'Partial or conflicting installation. Check the catalog before continuing.', 1;

    IF @existing = 0
    BEGIN
        -- AD objectGUID identifies the account. Keep HR fields separate from the login.
        CREATE TABLE dbo.IdentiflyDirectoryAccount (
            AccountId bigint IDENTITY(1,1) NOT NULL CONSTRAINT PK_IdentiflyDirectoryAccount PRIMARY KEY,
            DirectoryGuid uniqueidentifier NOT NULL,
            DomainName nvarchar(255) NOT NULL,
            AccountName nvarchar(256) NOT NULL,
            EmployeeId nvarchar(128) NULL,
            EmployeeNumber nvarchar(128) NULL,
            DisplayName nvarchar(400) NULL,
            IsEnabled bit NOT NULL,
            DirectoryCheckedAtUtc datetime2(3) NOT NULL,
            CONSTRAINT UQ_IdentiflyDirectoryAccount_Guid UNIQUE (DirectoryGuid),
            CONSTRAINT CK_IdentiflyDirectoryAccount_Name CHECK (LEN(DomainName) > 0 AND LEN(AccountName) > 0)
        );

        -- BigFix HWKEY is scoped to its Remote Control instance. Preserve it as text.
        CREATE TABLE dbo.IdentiflyComputer (
            ComputerId bigint IDENTITY(1,1) NOT NULL CONSTRAINT PK_IdentiflyComputer PRIMARY KEY,
            SourceInstance nvarchar(255) NOT NULL,
            HardwareKey nvarchar(128) NOT NULL,
            CONSTRAINT UQ_IdentiflyComputer_Source UNIQUE (SourceInstance, HardwareKey),
            CONSTRAINT CK_IdentiflyComputer_Source CHECK (LEN(SourceInstance) > 0 AND LEN(HardwareKey) > 0)
        );

        -- A caller retrying the same RunId cannot publish a completed batch twice.
        CREATE TABLE dbo.IdentiflySyncRun (
            RunId uniqueidentifier NOT NULL CONSTRAINT PK_IdentiflySyncRun PRIMARY KEY,
            StartedAtUtc datetime2(3) NOT NULL CONSTRAINT DF_IdentiflySyncRun_Start DEFAULT SYSUTCDATETIME(),
            FinishedAtUtc datetime2(3) NULL,
            RunStatus varchar(12) NOT NULL CONSTRAINT DF_IdentiflySyncRun_Status DEFAULT 'Running',
            CONSTRAINT CK_IdentiflySyncRun_Status CHECK (
                (RunStatus = 'Running' AND FinishedAtUtc IS NULL)
                OR (RunStatus IN ('Succeeded', 'Failed') AND FinishedAtUtc IS NOT NULL
                    AND FinishedAtUtc >= StartedAtUtc)
            )
        );

        -- Append one report per computer and run. A blank LOGGED_USER means Unknown
        -- unless the source explicitly confirms a sign-out. Normalize source time to UTC.
        CREATE TABLE dbo.IdentiflyObservation (
            ObservationId bigint IDENTITY(1,1) NOT NULL CONSTRAINT PK_IdentiflyObservation PRIMARY KEY,
            RunId uniqueidentifier NOT NULL,
            ComputerId bigint NOT NULL,
            ComputerName nvarchar(255) NOT NULL,
            ReportedAtUtc datetime2(3) NOT NULL,
            CollectedAtUtc datetime2(3) NOT NULL CONSTRAINT DF_IdentiflyObservation_Collected DEFAULT SYSUTCDATETIME(),
            ReportedLogin nvarchar(512) NULL,
            AccountId bigint NULL,
            LoginState varchar(12) NOT NULL,
            CONSTRAINT FK_IdentiflyObservation_Run FOREIGN KEY (RunId) REFERENCES dbo.IdentiflySyncRun (RunId),
            CONSTRAINT FK_IdentiflyObservation_Computer FOREIGN KEY (ComputerId) REFERENCES dbo.IdentiflyComputer (ComputerId),
            CONSTRAINT FK_IdentiflyObservation_Account FOREIGN KEY (AccountId) REFERENCES dbo.IdentiflyDirectoryAccount (AccountId),
            CONSTRAINT UQ_IdentiflyObservation_RunComputer UNIQUE (RunId, ComputerId),
            CONSTRAINT CK_IdentiflyObservation_Name CHECK (LEN(ComputerName) > 0),
            CONSTRAINT CK_IdentiflyObservation_State CHECK (
                (LoginState IN ('Unknown','SignedOut') AND AccountId IS NULL AND ReportedLogin IS NULL)
                OR (ReportedLogin IS NOT NULL AND LEN(ReportedLogin) > 0 AND (
                    (LoginState = 'Unresolved' AND AccountId IS NULL)
                    OR (LoginState = 'Matched' AND AccountId IS NOT NULL)
                ))
            )
        );
        CREATE INDEX IX_IdentiflyObservation_Latest ON dbo.IdentiflyObservation
            (ComputerId, ReportedAtUtc DESC, CollectedAtUtc DESC, ObservationId DESC)
            INCLUDE (RunId, AccountId, LoginState);
        CREATE INDEX IX_IdentiflyObservation_Account ON dbo.IdentiflyObservation
            (AccountId, ReportedAtUtc DESC) INCLUDE (ComputerId, RunId);

        -- Network byte order, e.g. IPAddress.GetAddressBytes(). Normalize IPv4-mapped
        -- IPv6 to IPv4 on input and lookup. An address can appear on many reports.
        CREATE TABLE dbo.IdentiflyObservationIP (
            ObservationId bigint NOT NULL,
            AddressBytes varbinary(16) NOT NULL,
            CONSTRAINT PK_IdentiflyObservationIP PRIMARY KEY (ObservationId, AddressBytes),
            CONSTRAINT FK_IdentiflyObservationIP_Report FOREIGN KEY (ObservationId)
                REFERENCES dbo.IdentiflyObservation (ObservationId),
            CONSTRAINT CK_IdentiflyObservationIP_Length CHECK (DATALENGTH(AddressBytes) IN (4, 16))
        );
        CREATE INDEX IX_IdentiflyObservationIP_Address ON dbo.IdentiflyObservationIP (AddressBytes, ObservationId);
    END;
    IF @ownTransaction = 1 COMMIT TRANSACTION;
END TRY
BEGIN CATCH
    IF @ownTransaction = 1 AND XACT_STATE() <> 0 ROLLBACK TRANSACTION;
    THROW;
END CATCH;
