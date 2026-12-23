#requires -Version 5.1
param([switch]$Commit)

function Read-CoreSettings ([string]$Path) {
    try {
        $file = (Resolve-Path -LiteralPath $Path -ErrorAction Stop).Path
        $json = [IO.File]::ReadAllText($file,[Text.UTF8Encoding]::new($false,$true))
        if (!$json.TrimStart().StartsWith('{')) { throw 'InvalidConfiguration' }
        $settings = ConvertFrom-Json -InputObject $json -ErrorAction Stop
        $fields = @('BigFixHost','ComputerPrefix','DomainFqdn','DomainName','SqlHost')
        $keys = @($settings.PSObject.Properties.Name)
        if ($keys.Count -ne $fields.Count) { throw 'InvalidConfiguration' }
        foreach ($field in $fields) {
            if ($keys -cnotcontains $field -or $settings.$field -isnot [string]) { throw 'InvalidConfiguration' }
        }
        $label = '[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?'
        foreach ($dns in @($settings.BigFixHost,$settings.DomainFqdn,$settings.SqlHost)) {
            if ($dns.Length -gt 253 -or $dns -cnotmatch "\A$label(?:\.$label)+\z" -or
                $dns -match '\.(?:[0-9]+|0x[0-9a-f]*)\z') { throw 'InvalidConfiguration' }
        }
        if ($settings.ComputerPrefix -cnotmatch '\A[a-zA-Z0-9]{1,32}\z' -or
            $settings.DomainName -cnotmatch '\A[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,13}[a-zA-Z0-9])?\z') {
            throw 'InvalidConfiguration'
        }
        [pscustomobject]@{
            BigFixHost = $settings.BigFixHost.ToLowerInvariant()
            ComputerPrefix = $settings.ComputerPrefix
            DomainFqdn = $settings.DomainFqdn.ToLowerInvariant()
            DomainName = $settings.DomainName
            SqlHost = $settings.SqlHost.ToLowerInvariant()
        }
    } catch { throw 'InvalidConfiguration' }
}

function New-CoreConnectionString ([string]$SqlHost) {
    $builder = [Data.SqlClient.SqlConnectionStringBuilder]::new(
        'Initial Catalog=CoreIdentity;Encrypt=True;TrustServerCertificate=False;Persist Security Info=False;Pooling=False;Connect Timeout=12;Application Name=Core Identity')
    $builder['Data Source'] = $SqlHost
    $builder.ConnectionString
}

function ConvertFrom-IdentiflyReport ([string]$Json) {
    try { $batch = ConvertFrom-Json -InputObject $Json -ErrorAction Stop }
    catch { throw 'ReportUnavailable' }
    if ($batch.status -cne 'Validated') {
        if ($batch.status -cin @('InvalidConfiguration','SignInRequired','InvalidRow','PartialReport','InvalidTime','InvalidColumns',
            'InvalidAddress','UnexpectedReport','InvalidHardwareKey','BrowserError')) { throw $batch.status }
        throw 'ReportUnavailable'
    }
    if (!$batch.collectedMs -or !$batch.records -or !$batch.records.Count) { throw 'PartialReport' }
    $records = foreach ($row in $batch.records) {
        if (!$row.ReportedMs) { throw 'InvalidTime' }
        [pscustomobject]@{
            HardwareKey = $row.HardwareKey
            ComputerName = $row.ComputerName
            ReportedAtUtc = [datetimeoffset]::FromUnixTimeMilliseconds($row.ReportedMs).UtcDateTime
            ReportedLogin = $row.ReportedLogin
            Addresses = @($row.Addresses)
        }
    }
    [pscustomobject]@{
        CollectedAtUtc = [datetimeoffset]::FromUnixTimeMilliseconds($batch.collectedMs).UtcDateTime
        Records = @($records)
    }
}

function Read-IdentiflyReport {
    $proc = [Diagnostics.Process]::new()
    $proc.StartInfo = [Diagnostics.ProcessStartInfo]::new('C:\Program Files\nodejs\node.exe','report.cjs')
    $proc.StartInfo.WorkingDirectory = $PSScriptRoot
    $proc.StartInfo.UseShellExecute = $false
    $proc.StartInfo.CreateNoWindow = $true
    $proc.StartInfo.RedirectStandardOutput = $true
    $proc.StartInfo.StandardOutputEncoding = [Text.Encoding]::UTF8
    try {
        $null = $proc.Start()
        $reader = $proc.StandardOutput.ReadToEndAsync()
        if (!$proc.WaitForExit(190000)) {
            $proc.Kill()
            throw 'BrowserTimeout'
        }
        $batch = ConvertFrom-IdentiflyReport $reader.GetAwaiter().GetResult()
        if ($proc.ExitCode -ne 0) { throw 'ReportUnavailable' }
        return $batch
    } finally { $proc.Dispose() }
}

function Open-IdentiflyDatabase ($CredentialPath, [string]$SqlHost) {
    $cred = Import-Clixml -LiteralPath $CredentialPath
    $cred.Password.MakeReadOnly()
    $login = [Data.SqlClient.SqlCredential]::new($cred.UserName,$cred.Password)
    $cs = New-CoreConnectionString $SqlHost
    $cn = [Data.SqlClient.SqlConnection]::new($cs,$login)
    try {
        $cn.Open()
        return $cn
    } catch { $cn.Dispose(); throw }
}

function Get-IdentiflyDatabaseOffset ($Connection) {
    $command = $Connection.CreateCommand()
    try {
        $command.CommandText='SELECT SYSUTCDATETIME()'
        $server = [datetime]::SpecifyKind($command.ExecuteScalar(),[DateTimeKind]::Utc)
        return $server - [datetime]::UtcNow
    } finally { $command.Dispose() }
}

function ConvertTo-IdentiflyDatabaseClock ($Rows,[timespan]$Offset) {
    if ($Offset.Duration().TotalMinutes -gt 15) { throw 'ClockMismatch' }
    foreach ($row in $Rows) {
        $copy = $row.PSObject.Copy()
        $copy.CollectedAtUtc = $row.CollectedAtUtc.Add($Offset)
        if (($copy.ReportedAtUtc - $copy.CollectedAtUtc).TotalMinutes -gt 15) { throw 'InvalidTime' }
        if ($null -ne $row.Account) {
            $copy.Account = $row.Account.PSObject.Copy()
            $copy.Account.DirectoryCheckedAtUtc = $row.Account.DirectoryCheckedAtUtc.Add($Offset)
        }
        $copy
    }
}

function Invoke-IdentiflyCollection ($Summary,$State,[switch]$Publish) {
    $Summary.Step = 'Configuration'
    $settings = Read-CoreSettings (Join-Path $PSScriptRoot 'config.local.json')
    $Summary.Step = 'Report'
    $batch = Read-IdentiflyReport
    $Summary.Computers = $batch.Records.Count
    $Summary.Step = 'Directory'
    $directory = @{
        DomainFqdn = $settings.DomainFqdn
        DomainName = $settings.DomainName
        ComputerPrefix = $settings.ComputerPrefix
    }
    $rows = @(ConvertTo-IdentiflyRows -Records $batch.Records -CollectedAtUtc $batch.CollectedAtUtc @directory)
    if (!$rows.Count -or $rows.Count -ne $Summary.Computers) { throw 'PartialReport' }
    foreach ($name in @('Matched','Unresolved','Unknown')) {
        $Summary[$name] = @($rows | Where-Object { $_.LoginState -eq $name }).Count
    }
    if ($Summary.Matched -eq 0 -and $Summary.Unresolved -gt 0) { throw 'NoMatches' }
    $Summary.WithEmployeeId = @($rows | Where-Object { $_.Account.EmployeeId }).Count
    $Summary.WithEmployeeNumber = @($rows | Where-Object { $_.Account.EmployeeNumber }).Count
    $Summary.WithDisplayName = @($rows | Where-Object { $_.Account.DisplayName }).Count
    $Summary.NewestReportUtc = ($rows | Sort-Object ReportedAtUtc -Descending | Select-Object -First 1).ReportedAtUtc.ToString('o')
    $Summary.Step = 'Connect'
    $cn = Open-IdentiflyDatabase (Join-Path $State 'sql.credential.xml') -SqlHost $settings.SqlHost
    try {
        $Summary.Step = 'Clock'
        $offset = Get-IdentiflyDatabaseOffset $cn
        $Summary.DatabaseClockOffsetSeconds = [math]::Round($offset.TotalSeconds,1)
        $normalized = @(ConvertTo-IdentiflyDatabaseClock $rows $offset)
        $Summary.Step = 'Publish'
        $summary.Database = Write-IdentiflySnapshot -Connection $cn -Rows $normalized -RunId $Summary.RunId -SourceInstance $settings.BigFixHost -RollbackOnly:(!$Publish)
    } finally { $cn.Dispose() }
    $Summary.Step = 'Complete'
    $Summary.Status = if ($Publish) { 'Succeeded' } else { 'RolledBack' }
}

function Start-IdentiflySync ([switch]$Publish) {
    $ErrorActionPreference = 'Stop'
    $root = if ((Split-Path -Leaf $PSScriptRoot) -ceq 'app') { Split-Path -Parent $PSScriptRoot } else { $PSScriptRoot }
    $state = Join-Path $root 'state'
    $mode = if ($Publish) { 'sync' } else { 'rehearsal' }
    $file = Join-Path $state "$mode-status.json"
    $summary = [ordered]@{RunId=[guid]::NewGuid(); StartedUtc=[datetime]::UtcNow.ToString('o'); Status='Failed'; Step='Start'}
    $lock = [IO.File]::Open((Join-Path $state 'sync.lock'),'OpenOrCreate','Write','None')
    try {
        . (Join-Path $PSScriptRoot 'Directory.ps1')
        . (Join-Path $PSScriptRoot 'SqlSync.ps1')
        Invoke-IdentiflyCollection $summary $state -Publish:$Publish
    } catch {
        $fault = $_.Exception.GetBaseException()
        $summary.ErrorType = $fault.GetType().Name
        $summary.ErrorLine = $_.InvocationInfo.ScriptLineNumber
        if ($fault -is [Data.SqlClient.SqlException]) { $summary.SqlError=$fault.Number; $summary.SqlLine=$fault.LineNumber }
        if ($fault.Message -cmatch '^(InvalidConfiguration|SignInRequired|InvalidRow|PartialReport|InvalidTime|ClockMismatch|InvalidColumns|InvalidAddress|UnexpectedReport|InvalidHardwareKey|BrowserError|ReportUnavailable|BrowserTimeout|NoMatches)$') {
            $summary.Reason=$fault.Message
        }
    } finally {
        try {
            $summary.FinishedUtc=[datetime]::UtcNow.ToString('o')
            $text=$summary | ConvertTo-Json -Depth 5
            [IO.File]::WriteAllText("$file.tmp",$text)
            if ([IO.File]::Exists($file)) { [IO.File]::Replace("$file.tmp",$file,"$file.previous") }
            else { [IO.File]::Move("$file.tmp",$file) }
        } finally { $lock.Dispose() }
    }
    return $summary.Status -ne 'Failed'
}

if ($MyInvocation.InvocationName -ne '.') {
    if (!(Start-IdentiflySync -Publish:$Commit)) { exit 1 }
    exit 0
}
