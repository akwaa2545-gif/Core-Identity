IF DB_NAME() <> N'CoreIdentity' OR @@TRANCOUNT = 0
    THROW 51200, 'Expected an open transaction in CoreIdentity.', 1;

CREATE TABLE #IdentiflyReports (
    RowNo int NOT NULL PRIMARY KEY,
    HardwareKey nvarchar(128) COLLATE DATABASE_DEFAULT NOT NULL,
    ComputerName nvarchar(255) COLLATE DATABASE_DEFAULT NOT NULL,
    ReportedAtUtc datetime2(3) NOT NULL,
    CollectedAtUtc datetime2(3) NOT NULL,
    ReportedLogin nvarchar(512) COLLATE DATABASE_DEFAULT NULL,
    LoginState varchar(12) COLLATE DATABASE_DEFAULT NOT NULL,
    DirectoryGuid uniqueidentifier NULL,
    DomainName nvarchar(255) COLLATE DATABASE_DEFAULT NULL,
    AccountName nvarchar(256) COLLATE DATABASE_DEFAULT NULL,
    EmployeeId nvarchar(128) COLLATE DATABASE_DEFAULT NULL,
    EmployeeNumber nvarchar(128) COLLATE DATABASE_DEFAULT NULL,
    DisplayName nvarchar(400) COLLATE DATABASE_DEFAULT NULL,
    IsEnabled bit NULL,
    DirectoryCheckedAtUtc datetime2(3) NULL
);

CREATE TABLE #IdentiflyAddresses (
    RowNo int NOT NULL,
    AddressBytes varbinary(16) NOT NULL,
    PRIMARY KEY (RowNo, AddressBytes)
);
