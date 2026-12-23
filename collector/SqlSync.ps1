#requires -Version 5.1

function Assert-IdentiflySqlText {
    param($Value, [int]$Length, [string]$Field, [switch]$Optional)
    if ($Optional -and $null -eq $Value) { return }
    if ($Value -isnot [string] -or $Value.Length -gt $Length -or
        (!$Optional -and [string]::IsNullOrWhiteSpace($Value))) {
        throw "Invalid $Field in snapshot. Expected text of at most $Length characters."
    }
}

function Assert-IdentiflySqlReport {
    param($Report)
    Assert-IdentiflySqlText $Report.HardwareKey 128 HardwareKey
    Assert-IdentiflySqlText $Report.ComputerName 255 ComputerName
    $matched = $Report.LoginState -ceq 'Matched'
    $unknown = $Report.LoginState -ceq 'Unknown'
    if ((!$matched -and !$unknown -and $Report.LoginState -cne 'Unresolved') -or
        $matched -ne ($null -ne $Report.Account) -or $unknown -ne ($null -eq $Report.ReportedLogin)) {
        throw 'Invalid login state, reported login or directory account combination.'
    }
    if (!$unknown) { Assert-IdentiflySqlText $Report.ReportedLogin 512 ReportedLogin }
    $timestamps = @($Report.ReportedAtUtc, $Report.CollectedAtUtc)
    if ($matched) {
        $account = $Report.Account
        if ($account.DirectoryGuid -isnot [guid] -or $account.DirectoryGuid -eq [guid]::Empty -or
            $account.IsEnabled -isnot [bool]) { throw 'Invalid directory identity or enabled status.' }
        Assert-IdentiflySqlText $account.DomainName 255 DomainName
        Assert-IdentiflySqlText $account.AccountName 256 AccountName
        Assert-IdentiflySqlText $account.EmployeeId 128 EmployeeId -Optional
        Assert-IdentiflySqlText $account.EmployeeNumber 128 EmployeeNumber -Optional
        Assert-IdentiflySqlText $account.DisplayName 400 DisplayName -Optional
        $timestamps += $account.DirectoryCheckedAtUtc
    }
    foreach ($timestamp in $timestamps) {
        if ($timestamp -isnot [datetime] -or $timestamp.Kind -ne [DateTimeKind]::Utc) {
            throw 'Snapshot timestamps must be UTC DateTime values.'
        }
    }
}

function ConvertTo-IdentiflyStage {
    param([object[]]$Rows)
    $reports = [Data.DataTable]::new('#IdentiflyReports')
    $addresses = [Data.DataTable]::new('#IdentiflyAddresses')
    $fields = [ordered]@{
        RowNo = [int]; HardwareKey = [string]; ComputerName = [string]
        ReportedAtUtc = [datetime]; CollectedAtUtc = [datetime]
        ReportedLogin = [string]; LoginState = [string]; DirectoryGuid = [guid]
        DomainName = [string]; AccountName = [string]; EmployeeId = [string]
        EmployeeNumber = [string]; DisplayName = [string]; IsEnabled = [bool]
        DirectoryCheckedAtUtc = [datetime]
    }
    foreach ($name in $fields.Keys) {
        $column = $reports.Columns.Add($name, $fields[$name])
        if ($fields[$name] -eq [datetime]) { $column.DateTimeMode = [Data.DataSetDateTime]::Utc }
    }
    $null = $addresses.Columns.Add('RowNo', [int])
    $null = $addresses.Columns.Add('AddressBytes', [byte[]])
    foreach ($report in $Rows) {
        Assert-IdentiflySqlReport $report
        $rowNo = $reports.Rows.Count
        $values = @($rowNo, $report.HardwareKey, $report.ComputerName, $report.ReportedAtUtc,
            $report.CollectedAtUtc, $report.ReportedLogin, $report.LoginState)
        if ($null -ne $report.Account) {
            $a = $report.Account
            $values += @($a.DirectoryGuid, $a.DomainName, $a.AccountName, $a.EmployeeId,
                $a.EmployeeNumber, $a.DisplayName, $a.IsEnabled, $a.DirectoryCheckedAtUtc)
        }
        $null = $reports.Rows.Add($values)
        $seen = [Collections.Generic.HashSet[string]]::new()
        foreach ($ip in $report.Addresses) {
            if ($ip -isnot [ipaddress]) { throw 'Snapshot addresses must be IPAddress objects.' }
            $bytes = if ($ip.IsIPv4MappedToIPv6) { $ip.MapToIPv4() } else { $ip }
            $network = $bytes.GetAddressBytes()
            if ($seen.Add([BitConverter]::ToString($network))) {
                $null = $addresses.Rows.Add(@($rowNo, $network))
            }
        }
    }
    [pscustomobject]@{ Reports = $reports; Addresses = $addresses }
}

function Copy-IdentiflyStage {
    param($Transaction, [Data.DataTable]$Table)
    if (!$Table.Rows.Count) { return }
    $bulk = [Data.SqlClient.SqlBulkCopy]::new(
        $Transaction.Connection, [Data.SqlClient.SqlBulkCopyOptions]::Default, $Transaction)
    try {
        $bulk.DestinationTableName = $Table.TableName
        foreach ($column in $Table.Columns) {
            $null = $bulk.ColumnMappings.Add($column.ColumnName, $column.ColumnName)
        }
        $bulk.WriteToServer($Table)
    } finally { $bulk.Close() }
}

function Invoke-IdentiflyPublication {
    param($Transaction, $Stage, $RunId, $SourceInstance)
    $command = $Transaction.Connection.CreateCommand()
    try {
        $command.Transaction = $Transaction
        # Create the session temp tables in an unparameterized batch so they
        # remain visible to both bulk copies on this same connection.
        $command.CommandText = [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'sql\Stage.sql'))
        $null = $command.ExecuteNonQuery()
        Copy-IdentiflyStage $Transaction $Stage.Reports
        Copy-IdentiflyStage $Transaction $Stage.Addresses
        $command.CommandText = [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'sql\Publish.sql'))
        $command.Parameters.Add('@RunId', [Data.SqlDbType]::UniqueIdentifier).Value = $RunId
        $command.Parameters.Add('@SourceInstance', [Data.SqlDbType]::NVarChar, 255).Value = $SourceInstance
        $reader = $command.ExecuteReader()
        try {
            if (!$reader.Read()) { throw 'Missing snapshot publication summary.' }
            [pscustomobject]@{
                RunId = $RunId
                InputRows = $Stage.Reports.Rows.Count
                ComputersInserted = $reader['ComputersInserted']
                AccountsInserted = $reader['AccountsInserted']
                AccountsUpdated = $reader['AccountsUpdated']
                ObservationsInserted = $reader['ObservationsInserted']
                AddressesInserted = $reader['AddressesInserted']
                RowsSkipped = $Stage.Reports.Rows.Count - $reader['ObservationsInserted']
                AlreadySucceeded = $reader['AlreadySucceeded']
            }
        } finally { $reader.Dispose() }
    } finally { $command.Dispose() }
}

function Write-IdentiflySnapshot {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][Data.SqlClient.SqlConnection]$Connection,
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Rows,
        [Parameter(Mandatory)][guid]$RunId,
        [Parameter(Mandatory)][string]$SourceInstance,
        [switch]$RollbackOnly
    )
    $ErrorActionPreference = 'Stop'
    if ($Connection.State -ne 'Open' -or $Connection.Database -ne 'CoreIdentity') {
        throw 'An open connection to CoreIdentity is required.'
    }
    if ($RunId -eq [guid]::Empty) { throw 'A nonempty run ID is required.' }
    if ($Rows.Count -eq 0) { throw 'Empty snapshot cannot be published.' }
    Assert-IdentiflySqlText $SourceInstance 255 SourceInstance
    $stage = ConvertTo-IdentiflyStage $Rows
    $transaction = $Connection.BeginTransaction()
    try {
        $summary = Invoke-IdentiflyPublication $transaction $stage $RunId $SourceInstance
        if ($RollbackOnly) { $transaction.Rollback() } else { $transaction.Commit() }
        $summary | Add-Member -NotePropertyName RolledBack -NotePropertyValue ([bool]$RollbackOnly) -PassThru
    } catch {
        # XACT_ABORT can already have ended this transaction on the server.
        if ($null -ne $transaction.Connection) { $transaction.Rollback() }
        throw
    } finally {
        $transaction.Dispose()
        $stage.Reports.Dispose()
        $stage.Addresses.Dispose()
    }
}
