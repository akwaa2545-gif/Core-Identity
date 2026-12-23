Describe 'LAB sync input' {
    . (Join-Path $PSScriptRoot '..\Sync.ps1')
    It 'converts the clock, addresses and fields without changing identifiers' {
        $batch = ConvertFrom-IdentiflyReport '{"status":"Validated","collectedMs":1735689660000,"records":[{"HardwareKey":"001","ComputerName":"LAB1","ReportedMs":1735689600000,"ReportedLogin":null,"Addresses":["192.0.2.1"]}]}'
        $batch.Records.Count | Should Be 1
        $batch.Records[0].HardwareKey | Should Be '001'
        $batch.Records[0].ReportedAtUtc.Kind | Should Be Utc
        $batch.CollectedAtUtc.Minute | Should Be 1
        $batch.Records[0].Addresses[0] | Should Be '192.0.2.1'
    }
    It 'rejects login, corrupt and empty payloads' {
        { ConvertFrom-IdentiflyReport '{"status":"SignInRequired"}' } | Should Throw 'SignInRequired'
        { ConvertFrom-IdentiflyReport '<html>' } | Should Throw
        { ConvertFrom-IdentiflyReport '{"status":"Validated","records":[]}' } | Should Throw
    }
    It 'does not echo untrusted report data in errors' {
        { ConvertFrom-IdentiflyReport '{"status":"SecretToken"}' } | Should Throw 'ReportUnavailable'
    }
    It 'normalizes collection and directory times to SQL time without moving BigFix timestamps' {
        $now = [datetime]::UtcNow
        $row = [pscustomobject]@{ReportedAtUtc=$now.AddHours(-1);CollectedAtUtc=$now;Account=[pscustomobject]@{DirectoryCheckedAtUtc=$now.AddSeconds(2)}}
        $copy = ConvertTo-IdentiflyDatabaseClock @($row) ([timespan]::FromSeconds(-396))
        $copy.CollectedAtUtc | Should Be $now.AddSeconds(-396)
        $copy.Account.DirectoryCheckedAtUtc | Should Be $now.AddSeconds(-394)
        $copy.ReportedAtUtc | Should Be $row.ReportedAtUtc
        $row.CollectedAtUtc | Should Be $now
        $row.Account.DirectoryCheckedAtUtc | Should Be $now.AddSeconds(2)
        $copy.CollectedAtUtc.Kind | Should Be Utc
    }
    It 'rejects a wildly incorrect clock and allows unreported accounts' {
        $now = [datetime]::UtcNow
        $row = [pscustomobject]@{ReportedAtUtc=$now;CollectedAtUtc=$now;Account=$null}
        { ConvertTo-IdentiflyDatabaseClock @($row) ([timespan]::FromHours(2)) } | Should Throw
        $copy=ConvertTo-IdentiflyDatabaseClock @($row) ([timespan]::Zero)
        $copy.CollectedAtUtc | Should Be $now
    }
}

Describe 'LAB collection boundaries' {
    . (Join-Path $PSScriptRoot '..\Sync.ps1')
    . (Join-Path $PSScriptRoot '..\SqlSync.ps1')
    . (Join-Path $PSScriptRoot '..\Directory.ps1')
    BeforeEach {
        $summary=[ordered]@{RunId=[guid]::NewGuid()}
        $now=[datetime]::UtcNow
        Mock Read-CoreSettings {
            [pscustomobject]@{DomainFqdn='br.example.org';DomainName='BRANCH';ComputerPrefix='XY1';SqlHost='sql.site.example.org';BigFixHost='bigfix.site.example.org'}
        }
        Mock Read-IdentiflyReport { [pscustomobject]@{CollectedAtUtc=$now; Records=@('report')} }
        Mock ConvertTo-IdentiflyRows {
            [pscustomobject]@{LoginState='Matched';Account=[pscustomobject]@{DirectoryCheckedAtUtc=$now;DisplayName='Synthetic'; EmployeeId='0001';EmployeeNumber=$null};ReportedAtUtc=$now;CollectedAtUtc=$now}
        }
        Mock Open-IdentiflyDatabase { [Data.SqlClient.SqlConnection]::new() }
        Mock Get-IdentiflyDatabaseOffset { [timespan]::FromSeconds(-399) }
        Mock Write-IdentiflySnapshot { [pscustomobject]@{RolledBack=[bool]$RollbackOnly} }
    }
    It 'defaults to rehearsal and never publishes without explicit commit' {
        Invoke-IdentiflyCollection $summary $TestDrive
        $summary.Status | Should Be RolledBack
        $summary.Database.RolledBack | Should Be $true
        $summary.Matched | Should Be 1
        $summary.WithEmployeeId | Should Be 1
    }
    It 'requests publication only after report and AD validation' {
        Invoke-IdentiflyCollection $summary $TestDrive -Publish
        $summary.Status | Should Be Succeeded
        $summary.Database.RolledBack | Should Be $false
        $summary.DatabaseClockOffsetSeconds | Should Be -399
        Assert-MockCalled ConvertTo-IdentiflyRows -Scope It -Times 1 -ParameterFilter {
            $DomainFqdn -eq 'br.example.org' -and $DomainName -eq 'BRANCH' -and $ComputerPrefix -eq 'XY1'
        }
        Assert-MockCalled Open-IdentiflyDatabase -Scope It -Times 1 -ParameterFilter { $SqlHost -eq 'sql.site.example.org' }
        Assert-MockCalled Write-IdentiflySnapshot -Scope It -Times 1 -ParameterFilter { $SourceInstance -eq 'bigfix.site.example.org' }
    }
    It 'does not contact SQL when every reported login fails to resolve' {
        Mock ConvertTo-IdentiflyRows { [pscustomobject]@{LoginState='Unresolved'} }
        { Invoke-IdentiflyCollection $summary $TestDrive -Publish } | Should Throw 'NoMatches'
        Assert-MockCalled Open-IdentiflyDatabase -Times 0 -Exactly -Scope It
    }
    It 'does not contact SQL when only part of the report survives validation' {
        Mock Read-IdentiflyReport { [pscustomobject]@{CollectedAtUtc=$now; Records=@('first','second')} }
        { Invoke-IdentiflyCollection $summary $TestDrive -Publish } | Should Throw 'PartialReport'
        Assert-MockCalled Open-IdentiflyDatabase -Times 0 -Exactly -Scope It
    }
}
