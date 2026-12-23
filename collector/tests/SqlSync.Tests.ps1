param([string]$SqlLocalDb)

$writer = Join-Path $PSScriptRoot '..\SqlSync.ps1'
$migration = Join-Path $PSScriptRoot '..\..\database\migrations\001_identifly.sql'

function New-SyntheticReport {
    param([string]$Key = '0007', [int]$Minute = 0)
    $reported = [datetime]::new(2025, 1, 1, 0, 0, 0, [DateTimeKind]::Utc).AddMinutes($Minute)
    [pscustomobject]@{
        HardwareKey = $Key
        ComputerName = "PC-$Key"
        ReportedAtUtc = $reported
        CollectedAtUtc = $reported.AddHours(1)
        ReportedLogin = "TEST\O'Neil"
        LoginState = 'Matched'
        Account = [pscustomobject]@{
            DirectoryGuid = [guid]'f2200c97-26d9-4493-9f13-80b2a13281a6'
            DomainName = 'TEST'
            AccountName = "O'Neil"
            EmployeeId = '0001'
            EmployeeNumber = '0002'
            DisplayName = $null
            IsEnabled = $false
            DirectoryCheckedAtUtc = $reported.AddHours(1)
        }
        Addresses = [ipaddress[]]@('192.0.2.1', '::ffff:192.0.2.1', '2001:db8::1')
    }
}

Describe 'SQL snapshot preparation' {
    . $writer
    It 'keeps strings, nulls, false and UTC values typed and stages unique normalized addresses' {
        $report = New-SyntheticReport
        $stage = ConvertTo-IdentiflyStage @($report)
        $row = $stage.Reports.Rows[0]
        $row.HardwareKey | Should Be '0007'
        $row.DisplayName | Should Be ([DBNull]::Value)
        $row.IsEnabled | Should Be $false
        $row.ReportedAtUtc.Kind | Should Be 'Utc'
        $stage.Addresses.Rows.Count | Should Be 2
        [BitConverter]::ToString($stage.Addresses.Rows[0].AddressBytes) | Should Be 'C0-00-02-01'
        $stage.Addresses.Rows[1].AddressBytes.Length | Should Be 16
    }
    It 'accepts Unknown with no login, account or addresses' {
        $report = New-SyntheticReport
        $report.Account = $report.ReportedLogin = $null
        $report.LoginState = 'Unknown'
        $report.Addresses = @()
        $stage = ConvertTo-IdentiflyStage @($report)
        $stage.Addresses.Rows.Count | Should Be 0
        $stage.Reports.Rows[0].DirectoryGuid | Should Be ([DBNull]::Value)
        $stage.Reports.Rows[0].ReportedLogin | Should Be ([DBNull]::Value)
    }
    It 'rejects inconsistent states and missing keys' {
        $report = New-SyntheticReport
        $report.LoginState = 'Unresolved'
        { ConvertTo-IdentiflyStage @($report) } | Should Throw
        $report.Account = $null
        $report.LoginState = 'Matched'
        { ConvertTo-IdentiflyStage @($report) } | Should Throw
        $report.LoginState = 'SignedOut'
        { ConvertTo-IdentiflyStage @($report) } | Should Throw
        $report.LoginState = 'Unknown'
        { ConvertTo-IdentiflyStage @($report) } | Should Throw
        $report.HardwareKey = ''
        $report.ReportedLogin = $null
        { ConvertTo-IdentiflyStage @($report) } | Should Throw
    }
    It 'rejects truncation, ambiguous timestamps, bad addresses and malformed directory data' {
        $report = New-SyntheticReport
        $report.HardwareKey = 'k' * 129
        { ConvertTo-IdentiflyStage @($report) } | Should Throw
        $report = New-SyntheticReport
        $report.CollectedAtUtc = [datetime]::Now
        { ConvertTo-IdentiflyStage @($report) } | Should Throw
        $report = New-SyntheticReport
        $report.Addresses = @('not-an-address')
        { ConvertTo-IdentiflyStage @($report) } | Should Throw
        $report = New-SyntheticReport
        $report.Account.DirectoryGuid = [guid]::Empty
        { ConvertTo-IdentiflyStage @($report) } | Should Throw
        $report = New-SyntheticReport
        $report.Account.IsEnabled = 'false'
        { ConvertTo-IdentiflyStage @($report) } | Should Throw
    }
    It 'does not open a closed connection' {
        $closed = [System.Data.SqlClient.SqlConnection]::new()
        { Write-IdentiflySnapshot $closed @() ([guid]::NewGuid()) 'test.invalid' } | Should Throw 'CoreIdentity'
        $closed.State | Should Be 'Closed'
    }
}

if (!$SqlLocalDb) { return }

# Opt in with the path to SqlLocalDB.exe. Never use a pre-existing instance or database.
Describe 'Transactional sync on a disposable LocalDB instance' {
    . $writer
    $instance = 'IdentiflyTest' + [guid]::NewGuid().ToString('N')
    $connection = [System.Data.SqlClient.SqlConnection]::new(
        "Data Source=(localdb)\$instance;Integrated Security=True;Pooling=False;Initial Catalog=master")
    function Invoke-TestSql ([string]$Sql) {
        $command = $connection.CreateCommand()
        try {
            $command.CommandText = $Sql
            $command.ExecuteScalar()
        } finally { $command.Dispose() }
    }
    function Write-TestReport {
        param([object[]]$Rows, [string]$Source = 'test.invalid', [guid]$Run = [guid]::NewGuid(), [switch]$Rollback)
        Write-IdentiflySnapshot -Connection $connection -Rows $Rows -RunId $Run -SourceInstance $Source -RollbackOnly:$Rollback
    }
    $created = $false
    & $SqlLocalDb create $instance -s | Out-Null
    if ($LASTEXITCODE) { throw 'Cannot create isolated SQL instance' }
    try {
        $connection.Open()
        It 'rejects the wrong database' {
            { Write-TestReport @(New-SyntheticReport) } | Should Throw 'CoreIdentity'
        }
        Invoke-TestSql 'CREATE DATABASE CoreIdentity COLLATE Latin1_General_100_CS_AS'
        $created = $true
        Invoke-TestSql 'ALTER DATABASE CoreIdentity SET COMPATIBILITY_LEVEL = 120'
        $connection.ChangeDatabase('CoreIdentity')
        Invoke-TestSql ([IO.File]::ReadAllText((Resolve-Path $migration).Path))

        It 'accepts a second migration and passes catalog and mapping checks' {
            Invoke-TestSql ([IO.File]::ReadAllText((Resolve-Path $migration).Path))
            $tests = Join-Path $PSScriptRoot '..\..\database\tests'
            $null = Invoke-TestSql ([IO.File]::ReadAllText((Join-Path $tests 'verify.sql')))
            Invoke-TestSql 'BEGIN TRANSACTION'
            try {
                Invoke-TestSql ([IO.File]::ReadAllText((Join-Path $tests 'identifly.sql'))) | Should Be 'Identifly mapping checks passed'
            } finally { Invoke-TestSql 'IF @@TRANCOUNT > 0 ROLLBACK' }
        }

        It 'never publishes a zero-row run' {
            { Write-TestReport @() -Rollback } | Should Throw 'Empty snapshot'
        }
        It 'executes the full write in rollback mode without persisting any rows' {
            $result = Write-TestReport @(New-SyntheticReport) -Rollback
            $result.RolledBack | Should Be $true
            $result.ObservationsInserted | Should Be 1
            $result.AddressesInserted | Should Be 2
            Invoke-TestSql 'SELECT COUNT(*) FROM dbo.IdentiflySyncRun' | Should Be 0
            Invoke-TestSql 'SELECT COUNT(*) FROM dbo.IdentiflyDirectoryAccount' | Should Be 0
            Invoke-TestSql 'SELECT COUNT(*) FROM dbo.IdentiflyComputer' | Should Be 0
        }
        It 'deduplicates by source and key, retaining the latest source report and its IPs' {
            $old = New-SyntheticReport 'a' 1
            $old.CollectedAtUtc = $old.CollectedAtUtc.AddDays(1)
            $old.Addresses = @()
            $new = New-SyntheticReport 'a' 3
            $result = Write-TestReport @($new, $old, $new)
            $result.InputRows | Should Be 3
            $result.RowsSkipped | Should Be 2
            $result.AccountsInserted | Should Be 1
            $result.ComputersInserted | Should Be 1
            $result.ObservationsInserted | Should Be 1
            $result.AddressesInserted | Should Be 2
            Invoke-TestSql "SELECT DATEPART(minute, ReportedAtUtc) FROM dbo.IdentiflyObservation WHERE ComputerName = 'PC-a'" | Should Be 3
            (Write-TestReport @($old) -Run $result.RunId).AlreadySucceeded | Should Be $true
            (Write-TestReport @($new) -Source 'other.invalid').ComputersInserted | Should Be 1
        }
        It 'keeps late reports in history without replacing newer source or directory data' {
            $current = New-SyntheticReport 'late' 6
            $current.Account.DirectoryGuid = [guid]::NewGuid()
            $current.Account.DisplayName = 'Fresh'
            $late = New-SyntheticReport 'late' 5
            $late.Account.DirectoryGuid = $current.Account.DirectoryGuid
            $late.Account.DisplayName = 'Stale'
            $late.CollectedAtUtc = $late.CollectedAtUtc.AddDays(1)
            (Write-TestReport @($current)).ObservationsInserted | Should Be 1
            (Write-TestReport @($late)).ObservationsInserted | Should Be 1
            (Write-TestReport @($late)).ObservationsInserted | Should Be 0
            Invoke-TestSql "SELECT TOP (1) DATEPART(minute, ReportedAtUtc) FROM dbo.IdentiflyObservation WHERE ComputerName = 'PC-late' ORDER BY ReportedAtUtc DESC, CollectedAtUtc DESC, ObservationId DESC" | Should Be 6
            Invoke-TestSql "SELECT COUNT(*) FROM dbo.IdentiflyDirectoryAccount WHERE DisplayName = 'Fresh'" | Should Be 1
        }
        It 'refuses empty or failed run IDs and leaves the transaction closed' {
            { Write-TestReport @(New-SyntheticReport) -Run ([guid]::Empty) } | Should Throw 'run ID'
            $failed = Invoke-TestSql "INSERT dbo.IdentiflySyncRun (RunId, StartedAtUtc, RunStatus, FinishedAtUtc) OUTPUT inserted.RunId VALUES (NEWID(), '20250101', 'Failed', '20250101')"
            { Write-TestReport @(New-SyntheticReport) -Run $failed } | Should Throw 'failed run'
            Invoke-TestSql 'SELECT @@TRANCOUNT' | Should Be 0
        }
        It 'refreshes directory metadata independently, preserving IDs across a partial lookup' {
            $report = New-SyntheticReport 'b' 10
            $null = Write-TestReport @($report)
            $report.CollectedAtUtc = $report.CollectedAtUtc.AddDays(1)
            $report.Account.DirectoryCheckedAtUtc = $report.CollectedAtUtc
            $report.Account.DisplayName = 'New name'
            $report.Account.EmployeeId = $null
            $report.Account.EmployeeNumber = ''
            $report.Addresses = [ipaddress[]]@('2001:db8::1','192.0.2.1')
            $repeat = Write-TestReport @($report)
            $repeat.AccountsUpdated | Should Be 1
            $repeat.ObservationsInserted | Should Be 0
            Invoke-TestSql "SELECT COUNT(*) FROM dbo.IdentiflyDirectoryAccount WHERE DisplayName = 'New name' AND EmployeeId = '0001' AND EmployeeNumber = '0002'" | Should Be 1
            $report.Addresses = @()
            (Write-TestReport @($report)).ObservationsInserted | Should Be 1
            (Write-TestReport @($report)).ObservationsInserted | Should Be 0
        }
        It 'supports unresolved and unknown records and a later match without downgrading an identical report' {
            $report = New-SyntheticReport 'c'
            $report.LoginState = 'Unresolved'
            $report.Account = $null
            $unknown = New-SyntheticReport 'd'
            $unknown.Account = $unknown.ReportedLogin = $null
            $unknown.LoginState = 'Unknown'
            $unknown.Addresses = @()
            (Write-TestReport @($report, $unknown)).ObservationsInserted | Should Be 2
            $match = New-SyntheticReport 'c'
            (Write-TestReport @($match)).ObservationsInserted | Should Be 1
            (Write-TestReport @($report, $unknown)).ObservationsInserted | Should Be 0
            Invoke-TestSql "SELECT COUNT(*) FROM dbo.IdentiflyObservation WHERE ComputerName = 'PC-c'" | Should Be 2
        }
        It 'preserves an offline report when a login is reassigned to a new AD object' {
            $first = New-SyntheticReport 'reused'
            $first.Account.DirectoryGuid = [guid]::NewGuid()
            $second = New-SyntheticReport 'reused'
            $second.Account.DirectoryGuid = [guid]::NewGuid()
            $second.CollectedAtUtc = $first.CollectedAtUtc.AddDays(1)
            (Write-TestReport @($first)).ObservationsInserted | Should Be 1
            (Write-TestReport @($second)).ObservationsInserted | Should Be 0
            $missing = New-SyntheticReport 'reused'
            $missing.ReportedLogin = $first.ReportedLogin
            $missing.Account = $null
            $missing.LoginState = 'Unresolved'
            $missing.Addresses = [ipaddress[]]@('192.0.2.33')
            $missing.CollectedAtUtc = $second.CollectedAtUtc.AddMinutes(-1)
            (Write-TestReport @($missing)).ObservationsInserted | Should Be 1
            Invoke-TestSql "SELECT COUNT(*) FROM dbo.IdentiflyObservation WHERE ComputerName='PC-reused' AND AccountId IS NULL" | Should Be 0
            $second.Addresses = $missing.Addresses
            (Write-TestReport @($second)).ObservationsInserted | Should Be 0
            $second.ReportedAtUtc = $second.ReportedAtUtc.AddDays(1)
            (Write-TestReport @($second)).ObservationsInserted | Should Be 1
            Invoke-TestSql "SELECT COUNT(DISTINCT AccountId) FROM dbo.IdentiflyObservation WHERE ComputerName='PC-reused'" | Should Be 2
        }
        It 'aborts the entire transaction on a late write failure and permits retry' {
            Invoke-TestSql "CREATE TRIGGER dbo.SyntheticFailure ON dbo.IdentiflyObservationIP AFTER INSERT AS BEGIN THROW 51099, 'Test failure', 1; END;"
            $run = [guid]::NewGuid()
            $inputRow = New-SyntheticReport 'e'
            try {
                { Write-TestReport @($inputRow) -Run $run } | Should Throw 'Test failure'
                Invoke-TestSql "SELECT COUNT(*) FROM dbo.IdentiflyComputer WHERE HardwareKey = 'e'" | Should Be 0
                Invoke-TestSql 'SELECT @@TRANCOUNT' | Should Be 0
            } finally { Invoke-TestSql 'DROP TRIGGER dbo.SyntheticFailure' }
            (Write-TestReport @($inputRow) -Run $run).ObservationsInserted | Should Be 1
        }
        It 'ranks each computer before filtering the requested IP and counts shared addresses' {
            $first = New-SyntheticReport 'lookup1'
            $first.ComputerName = 'LAB-01'
            $second = New-SyntheticReport 'lookup2'
            $second.ComputerName = 'Lab-02'
            $source = 'bigfix.example.org'
            $null = Write-TestReport @($first,$second) -Source $source
            $query = [IO.File]::ReadAllText((Join-Path $PSScriptRoot '..\..\database\queries\Latest-Computers.sql'))
            $query | Should Match '@AddressBytes varbinary\(16\) = NULL'
            $command = $connection.CreateCommand()
            try {
                $command.CommandText = $query.Replace('@AddressBytes varbinary(16) = NULL','@AddressBytes varbinary(16) = 0xC0000201')
                $reader = $command.ExecuteReader()
                try {
                    foreach ($name in @('LAB-01','Lab-02')) {
                        $reader.Read() | Should Be $true
                        $reader['ComputerName'] | Should Be $name
                        $reader['IPAddress'] | Should Be '192.0.2.1'
                        $reader['ComputersReportingIP'] | Should Be 2
                    }
                    $reader.Read() | Should Be $false
                } finally { $reader.Dispose() }
                $first.Addresses = [ipaddress[]]@('192.0.2.2')
                $first.ReportedAtUtc = $first.ReportedAtUtc.AddMinutes(5)
                $null = Write-TestReport @($first) -Source $source
                $command.ExecuteScalar() | Should BeExactly 'Lab-02'
            } finally { $command.Dispose() }
        }
    } finally {
        try {
            if ($created) {
                $connection.ChangeDatabase('master')
                Invoke-TestSql 'DROP DATABASE CoreIdentity'
            }
        } finally {
            $connection.Dispose()
            & $SqlLocalDb stop $instance -k | Out-Null
            & $SqlLocalDb delete $instance | Out-Null
        }
    }
}
