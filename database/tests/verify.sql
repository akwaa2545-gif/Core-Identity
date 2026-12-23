-- Read-only catalog checks for the first Identifly migration. No employee data.
IF DB_NAME() <> N'CoreIdentity'
    THROW 51000, 'Select CoreIdentity first.', 1;

DECLARE @expected TABLE (TableName sysname PRIMARY KEY, ColumnCount int, CheckCount int);
INSERT @expected VALUES
    (N'IdentiflyDirectoryAccount', 9, 1),
    (N'IdentiflyComputer', 3, 1),
    (N'IdentiflySyncRun', 4, 1),
    (N'IdentiflyObservation', 9, 2),
    (N'IdentiflyObservationIP', 2, 1);

IF EXISTS (
    SELECT 1 FROM @expected e
    LEFT JOIN sys.tables t ON t.schema_id = SCHEMA_ID('dbo') AND t.name = e.TableName
    WHERE t.object_id IS NULL
       OR (SELECT COUNT(*) FROM sys.columns c WHERE c.object_id = t.object_id) <> e.ColumnCount
       OR (SELECT COUNT(*) FROM sys.check_constraints k WHERE k.parent_object_id = t.object_id
             AND k.is_disabled = 0 AND k.is_not_trusted = 0) <> e.CheckCount
       OR NOT EXISTS (SELECT 1 FROM sys.indexes i WHERE i.object_id = t.object_id
                         AND i.is_primary_key = 1 AND i.is_disabled = 0)
)
    THROW 51001, 'Missing Identifly table, column, primary key or trusted check.', 1;

-- max_length uses bytes for Unicode columns. Check all columns and generated values.
IF EXISTS (
    SELECT 1
    FROM (VALUES
        ('DirectoryAccount','AccountId','bigint',8,0,1,0),
        ('DirectoryAccount','DirectoryGuid','uniqueidentifier',16,0,0,0),
        ('DirectoryAccount','DomainName','nvarchar',510,0,0,0),
        ('DirectoryAccount','AccountName','nvarchar',512,0,0,0),
        ('DirectoryAccount','EmployeeId','nvarchar',256,1,0,0),
        ('DirectoryAccount','EmployeeNumber','nvarchar',256,1,0,0),
        ('DirectoryAccount','DisplayName','nvarchar',800,1,0,0),
        ('DirectoryAccount','IsEnabled','bit',1,0,0,0),
        ('DirectoryAccount','DirectoryCheckedAtUtc','datetime2',7,0,0,0),
        ('Computer','ComputerId','bigint',8,0,1,0),
        ('Computer','SourceInstance','nvarchar',510,0,0,0),
        ('Computer','HardwareKey','nvarchar',256,0,0,0),
        ('SyncRun','RunId','uniqueidentifier',16,0,0,0),
        ('SyncRun','StartedAtUtc','datetime2',7,0,0,1),
        ('SyncRun','FinishedAtUtc','datetime2',7,1,0,0),
        ('SyncRun','RunStatus','varchar',12,0,0,1),
        ('Observation','ObservationId','bigint',8,0,1,0),
        ('Observation','RunId','uniqueidentifier',16,0,0,0),
        ('Observation','ComputerId','bigint',8,0,0,0),
        ('Observation','ComputerName','nvarchar',510,0,0,0),
        ('Observation','ReportedAtUtc','datetime2',7,0,0,0),
        ('Observation','CollectedAtUtc','datetime2',7,0,0,1),
        ('Observation','ReportedLogin','nvarchar',1024,1,0,0),
        ('Observation','AccountId','bigint',8,1,0,0),
        ('Observation','LoginState','varchar',12,0,0,0),
        ('ObservationIP','ObservationId','bigint',8,0,0,0),
        ('ObservationIP','AddressBytes','varbinary',16,0,0,0)
    ) AS e(Suffix, FieldName, DataType, ByteLength, Nullable, IsIdentity, HasDefault)
    LEFT JOIN sys.columns c ON c.object_id = OBJECT_ID('dbo.Identifly' + e.Suffix)
        AND c.name = e.FieldName
    WHERE c.object_id IS NULL OR TYPE_NAME(c.user_type_id) <> e.DataType
       OR c.max_length <> e.ByteLength OR c.is_nullable <> e.Nullable
       OR c.is_identity <> e.IsIdentity OR (e.DataType = 'datetime2' AND c.scale <> 3)
       OR CASE WHEN c.default_object_id = 0 THEN 0 ELSE 1 END <> e.HasDefault
)
    THROW 51004, 'Column name, type, size, nullability, identity or default mismatch.', 1;

IF EXISTS (
    SELECT 1
    FROM (VALUES
        ('IdentiflyObservation', 'ComputerId', 'IdentiflyComputer'),
        ('IdentiflyObservation', 'RunId', 'IdentiflySyncRun'),
        ('IdentiflyObservation', 'AccountId', 'IdentiflyDirectoryAccount'),
        ('IdentiflyObservationIP', 'ObservationId', 'IdentiflyObservation')
    ) AS e(Child, FieldName, Parent)
    WHERE NOT EXISTS (
        SELECT 1 FROM sys.foreign_keys k
        INNER JOIN sys.foreign_key_columns c ON c.constraint_object_id = k.object_id
        WHERE k.parent_object_id = OBJECT_ID('dbo.' + e.Child)
          AND k.referenced_object_id = OBJECT_ID('dbo.' + e.Parent)
          AND COL_NAME(k.parent_object_id, c.parent_column_id) = e.FieldName
          AND COL_NAME(k.referenced_object_id, c.referenced_column_id) = e.FieldName
          AND k.is_disabled = 0 AND k.is_not_trusted = 0 AND k.delete_referential_action = 0
    )
)
    THROW 51002, 'Identifly foreign key verification failed.', 1;

IF EXISTS (
    SELECT 1
    FROM (VALUES
        ('IdentiflyDirectoryAccount', 'UQ_IdentiflyDirectoryAccount_Guid', 1),
        ('IdentiflyComputer', 'UQ_IdentiflyComputer_Source', 1),
        ('IdentiflyObservation', 'UQ_IdentiflyObservation_RunComputer', 1),
        ('IdentiflyObservation', 'IX_IdentiflyObservation_Latest', 0),
        ('IdentiflyObservation', 'IX_IdentiflyObservation_Account', 0),
        ('IdentiflyObservationIP', 'IX_IdentiflyObservationIP_Address', 0)
    ) AS e(TableName, IndexName, IsUnique)
    WHERE NOT EXISTS (
        SELECT 1 FROM sys.indexes i WHERE i.object_id = OBJECT_ID('dbo.' + e.TableName)
          AND i.name = e.IndexName AND i.is_unique = e.IsUnique AND i.is_disabled = 0
    )
)
    THROW 51003, 'Missing or disabled Identifly index.', 1;

SELECT DB_NAME() AS VerifiedDatabase, e.TableName, SUM(p.rows) AS ApproximateRows
FROM @expected e
JOIN sys.partitions p ON p.object_id = OBJECT_ID('dbo.' + e.TableName) AND p.index_id IN (0,1)
GROUP BY e.TableName ORDER BY e.TableName;
