$path = Join-Path $PSScriptRoot '..\Directory.ps1'

function New-TestIdentiflyRecord {
    param($Key = '0012', $Name = 'LAB-01', $Login = 'CORP\demo',
        $Reported = [datetime]::new(2000, 1, 1, 12, 0, 0, [DateTimeKind]::Utc),
        $Addresses = @('192.0.2.1'))
    [pscustomobject]@{
        HardwareKey = $Key
        ComputerName = $Name
        ReportedAtUtc = $Reported
        ReportedLogin = $Login
        Addresses = $Addresses
    }
}

function New-TestDirectoryEntry {
    param($Sam = 'Demo', $Flags = '512', $Guid = [guid]::NewGuid(), [switch]$IncludeDetails)
    $attribute = [System.DirectoryServices.Protocols.DirectoryAttribute]
    $required = @{
        samaccountname = $attribute::new('sAMAccountName', [string]$Sam)
        objectguid = $attribute::new('objectGUID', $Guid.ToByteArray())
        useraccountcontrol = $attribute::new('userAccountControl', [string]$Flags)
    }
    $optional = if ($IncludeDetails) {
        @{
            displayname = $attribute::new('displayName', 'Test Account')
            employeeid = $attribute::new('employeeID', '00100')
            employeenumber = $attribute::new('employeeNumber', '00200')
        }
    } else { @{} }
    [pscustomobject]@{ Attributes = $required + $optional }
}

function New-TestIdentiflyConnection {
    param([object[]]$Entries = @(), [switch]$FailBind, [int]$FailOnRequest = 0, $ResultCode = 0)
    $fake = [pscustomobject]@{
        AuthType = $null
        Timeout = $null
        SessionOptions = [pscustomobject]@{
            ProtocolVersion = 0
            ReferralChasing = $null
            Signing = $false
            Sealing = $false
        }
        ResultCode = $ResultCode
        Entries = $Entries
        FailBind = $FailBind
        FailOnRequest = $FailOnRequest
        Requests = [System.Collections.Generic.List[object]]::new()
        Bound = $false
        Disposed = $false
    }
    $fake | Add-Member ScriptMethod Bind {
        if ($this.FailBind) { throw 'private information from bind' }
        $this.Bound = $true
    }
    $fake | Add-Member ScriptMethod SendRequest {
        param($Request)
        if (!$this.Bound) { throw 'not bound' }
        $this.Requests.Add($Request)
        if ($this.Requests.Count -eq $this.FailOnRequest) { throw 'private information from search' }
        [pscustomobject]@{ Entries = $this.Entries; ResultCode = $this.ResultCode }
    }
    $fake | Add-Member ScriptMethod Dispose { $this.Disposed = $true }
    $fake
}

Describe 'Source normalization and configured directory matching' {
    if (!(Test-Path -LiteralPath $path)) { throw 'Missing Directory.ps1' }
    . $path
    BeforeEach {
        $collected = [datetime]::new(2000, 1, 1, 12, 0, 0, [DateTimeKind]::Utc)
        $settings = @{
            DomainFqdn = 'corp.example.org'
            DomainName = 'CORP'
            ComputerPrefix = 'LAB'
            CollectedAtUtc = $collected
        }
        $fakeDirectory = New-TestIdentiflyConnection
        Mock New-IdentiflyLdapConnection { $fakeDirectory }
    }

    It 'retains the source row and attaches exact AD attributes including leading zeroes' {
        $id = [guid]::NewGuid()
        $fakeDirectory = New-TestIdentiflyConnection @(New-TestDirectoryEntry -Guid $id -IncludeDetails)
        $record = New-TestIdentiflyRecord -Name 'lab-01' -Login 'CoRp\deMO'
        $row = ConvertTo-IdentiflyRows @settings -Records @($record)
        $row.ComputerName | Should BeExactly 'lab-01'
        $row.HardwareKey | Should BeExactly '0012'
        $row.ReportedAtUtc | Should Be $record.ReportedAtUtc
        $row.CollectedAtUtc | Should Be $collected
        $row.ReportedLogin | Should BeExactly 'CoRp\deMO'
        $row.LoginState | Should Be 'Matched'
        $row.Account.DirectoryGuid | Should Be $id
        ($row.Account.DirectoryGuid -is [guid]) | Should Be $true
        $row.Account.DomainName | Should BeExactly 'CORP'
        $row.Account.AccountName | Should BeExactly 'Demo'
        $row.Account.DisplayName | Should BeExactly 'Test Account'
        $row.Account.EmployeeId | Should BeExactly '00100'
        $row.Account.EmployeeNumber | Should BeExactly '00200'
        $row.Account.IsEnabled | Should Be $true
        $row.Account.DirectoryCheckedAtUtc.Kind | Should Be 'Utc'
        $record.PSObject.Properties.Name -contains 'Account' | Should Be $false
    }

    It 'does one exact lookup for repeated name variants and does not infer HR data from a disabled account' {
        $fakeDirectory = New-TestIdentiflyConnection @(New-TestDirectoryEntry -Flags 514)
        $records = @(
            New-TestIdentiflyRecord -Key 'a' -Login 'Demo'
            New-TestIdentiflyRecord -Key 'b' -Login 'CORP.EXAMPLE.ORG\deMo'
            New-TestIdentiflyRecord -Key 'c' -Login 'corp\demo'
        )
        $rows = @(ConvertTo-IdentiflyRows @settings -Records $records)
        $rows.Count | Should Be 3
        ($rows.LoginState -join ',') | Should BeExactly 'Matched,Matched,Matched'
        $rows[0].Account.IsEnabled | Should Be $false
        ($null -eq $rows[0].Account.DisplayName) | Should Be $true
        ($null -eq $rows[0].Account.EmployeeId) | Should Be $true
        ($null -eq $rows[0].Account.EmployeeNumber) | Should Be $true
        $fakeDirectory.Requests.Count | Should Be 1
        $request = $fakeDirectory.Requests[0]
        $request.Filter | Should Be '(&(objectCategory=person)(objectClass=user)(|(sAMAccountName=demo)))'
        $request.Scope | Should Be 'Subtree'
        $request.DistinguishedName | Should Be 'DC=corp,DC=example,DC=org'
    }

    It 'treats empty login as unknown, keeps non-domain and malformed names unresolved, never guesses a user' {
        $logins = @('', '  ', $null, 'OTHER\demo', 'demo@example.invalid', 'A\B\demo', '.\demo', '\demo')
        $records = for ($i = 0; $i -lt $logins.Count; $i++) {
            New-TestIdentiflyRecord -Key "key$i" -Login $logins[$i]
        }
        $rows = @(ConvertTo-IdentiflyRows @settings -Records $records)
        for ($i = 0; $i -lt $rows.Count; $i++) {
            ($null -eq $rows[$i].Account) | Should Be $true
            if ($i -lt 3) {
                $rows[$i].LoginState | Should BeExactly 'Unknown'
                ($null -eq $rows[$i].ReportedLogin) | Should Be $true
            } else {
                $rows[$i].LoginState | Should BeExactly 'Unresolved'
                $rows[$i].ReportedLogin | Should BeExactly $logins[$i]
            }
        }
        Assert-MockCalled New-IdentiflyLdapConnection -Times 0 -Exactly -Scope It
    }

    It 'escapes LDAP filter characters, never interprets wildcard input and preserves unmatched text' {
        $record = New-TestIdentiflyRecord -Login 'a*)(cn=*)'
        $row = ConvertTo-IdentiflyRows @settings -Records $record
        $fakeDirectory.Requests[0].Filter | Should Be '(&(objectCategory=person)(objectClass=user)(|(sAMAccountName=a\2a\29\28cn=\2a\29)))'
        $row.LoginState | Should BeExactly 'Unresolved'
        $row.ReportedLogin | Should BeExactly $record.ReportedLogin
        ($null -eq $row.Account) | Should Be $true
    }

    It 'requires an exact returned sAMAccountName even if the LDAP server returns a similar spelling' {
        $fakeDirectory = New-TestIdentiflyConnection @(New-TestDirectoryEntry -Sam 'Demo ')
        $row = ConvertTo-IdentiflyRows @settings -Records (New-TestIdentiflyRecord)
        $row.LoginState | Should BeExactly 'Unresolved'
        ($null -eq $row.Account) | Should Be $true
    }

    It 'escapes backslashes and NUL in the LDAP assertion encoder' {
        $request = New-IdentiflyDirectoryRequest -SearchBase 'DC=example,DC=org' -Names @(('a\b' + [char]0 + 'c'))
        $request.Filter | Should Be '(&(objectCategory=person)(objectClass=user)(|(sAMAccountName=a\5cb\00c)))'
    }

    It 'bounds directory requests and returns rows in the input order' {
        $records = 1..201 | ForEach-Object { New-TestIdentiflyRecord -Key "key$_" -Login "person$_" }
        $rows = @(ConvertTo-IdentiflyRows @settings -Records $records)
        $rows.Count | Should Be 201
        $rows[200].HardwareKey | Should Be 'key201'
        $fakeDirectory.Requests.Count | Should Be 3
        foreach ($request in $fakeDirectory.Requests) {
            ([regex]::Matches($request.Filter, 'sAMAccountName=').Count -le 100) | Should Be $true
        }
        $fakeDirectory.Disposed | Should Be $true
    }

    It 'aborts the full batch on a directory failure and suppresses private error details' {
        $fakeDirectory = New-TestIdentiflyConnection -FailOnRequest 2
        $records = 1..101 | ForEach-Object { New-TestIdentiflyRecord -Key "key$_" -Login "person$_" }
        $seen = [System.Collections.Generic.List[object]]::new()
        try { ConvertTo-IdentiflyRows @settings -Records $records | ForEach-Object { $seen.Add($_) } }
        catch { $message = $_.Exception.Message }
        $message | Should Match 'directory'
        $message | Should Not Match 'private|person'
        $seen.Count | Should Be 0
        $fakeDirectory.Disposed | Should Be $true
    }

    It 'rejects duplicate names, duplicate GUIDs and malformed account records' {
        $records = @(New-TestIdentiflyRecord; New-TestIdentiflyRecord -Key 'k2' -Login 'demo2')
        $id = [guid]::NewGuid()
        $cases = @(
            @{ Results = @((New-TestDirectoryEntry), (New-TestDirectoryEntry -Sam 'DEMO')) }
            @{ Results = @((New-TestDirectoryEntry -Guid $id), (New-TestDirectoryEntry -Sam 'demo2' -Guid $id)) }
            @{ Results = @(New-TestDirectoryEntry -Guid ([guid]::Empty)) }
            @{ Results = @(New-TestDirectoryEntry -Flags 'bad') }
            @{ Results = @([pscustomobject]@{ Attributes = @{} }) }
        )
        foreach ($case in $cases) {
            $fakeDirectory = New-TestIdentiflyConnection -Entries $case.Results
            { ConvertTo-IdentiflyRows @settings -Records $records } | Should Throw
            $fakeDirectory.Disposed | Should Be $true
        }
    }

    It 'rejects a partial LDAP search result even if some account data was returned' {
        $fakeDirectory = New-TestIdentiflyConnection @(New-TestDirectoryEntry) -ResultCode 4
        { ConvertTo-IdentiflyRows @settings -Records (New-TestIdentiflyRecord) } | Should Throw 'directory'
        $fakeDirectory.Disposed | Should Be $true
    }

    It 'rejects overlong and ambiguous directory fields instead of truncating or selecting an arbitrary value' {
        $attribute = [System.DirectoryServices.Protocols.DirectoryAttribute]
        $tooLong = @{ employeeid = $attribute::new('employeeID', ('a' * 129)) }
        $ambiguous = @{ employeeid = $attribute::new('employeeID', [object[]]@('1', '2')) }
        { Get-IdentiflyDirectoryText $tooLong 'employeeid' 128 } | Should Throw 'Invalid'
        { Get-IdentiflyDirectoryText $ambiguous 'employeeid' 128 } | Should Throw 'Ambiguous'
    }

    It 'normalizes, deduplicates and preserves IP types, including empty and single-value lists' {
        $records = @(
            New-TestIdentiflyRecord -Key 'a' -Addresses @(' 192.0.2.1 ; ;2001:db8::1;', '::ffff:192.0.2.1;2001:db8:0:0::1')
            New-TestIdentiflyRecord -Key 'b' -Addresses @()
            New-TestIdentiflyRecord -Key 'c' -Addresses @('::ffff:192.0.2.2')
            New-TestIdentiflyRecord -Key 'd' -Addresses @('fe80::1%2', 'fe80::1%3')
        )
        $rows = @(ConvertTo-IdentiflyRows @settings -Records $records)
        foreach ($row in $rows) { ($row.Addresses -is [Net.IPAddress[]]) | Should Be $true }
        ($rows[0].Addresses -join ',') | Should Be '192.0.2.1,2001:db8::1'
        $rows[1].Addresses.Count | Should Be 0
        $rows[2].Addresses.Count | Should Be 1
        $rows[2].Addresses[0].ToString() | Should Be '192.0.2.2'
        $rows[3].Addresses.Count | Should Be 1
        $rows[3].Addresses[0].ToString() | Should Be 'fe80::1'
    }

    It 'rejects invalid input before any directory request' {
        $invalid = @(
            New-TestIdentiflyRecord -Key '  '
            New-TestIdentiflyRecord -Key ('a' * 129)
            New-TestIdentiflyRecord -Name 'x-LAB'
            New-TestIdentiflyRecord -Name ('LAB' + ('a' * 253))
            New-TestIdentiflyRecord -Reported $collected.ToLocalTime()
            New-TestIdentiflyRecord -Reported $collected.AddMinutes(16)
            New-TestIdentiflyRecord -Reported ([datetime]::MinValue)
            New-TestIdentiflyRecord -Login ('a' * 513)
            New-TestIdentiflyRecord -Addresses @('192.0.2.2;bad')
            New-TestIdentiflyRecord -Addresses @('127.1')
            New-TestIdentiflyRecord -Addresses @('0127.0.0.1')
            New-TestIdentiflyRecord -Addresses @('0x7f000001')
            New-TestIdentiflyRecord -Addresses @(123)
        )
        foreach ($record in $invalid) {
            { ConvertTo-IdentiflyRows @settings -Records $record } | Should Throw
        }
        $duplicate = @(New-TestIdentiflyRecord -Key 'key'; New-TestIdentiflyRecord -Key 'KEY')
        { ConvertTo-IdentiflyRows @settings -Records $duplicate } | Should Throw
        { ConvertTo-IdentiflyRows @settings -Records @() } | Should Throw
        { ConvertTo-IdentiflyRows -DomainFqdn 'corp.example.org' -DomainName 'CORP' -ComputerPrefix 'LAB' -Records $duplicate[0] -CollectedAtUtc $collected.ToLocalTime() } | Should Throw
        Assert-MockCalled New-IdentiflyLdapConnection -Times 0 -Exactly -Scope It
    }

    It 'allows up to 15 minutes of positive clock skew' {
        $record = New-TestIdentiflyRecord -Reported $collected.AddMinutes(15)
        (ConvertTo-IdentiflyRows @settings -Records $record).ReportedAtUtc | Should Be $record.ReportedAtUtc
    }

    It 'uses the supplied DNS domain, independent short name and literal prefix' {
        $fakeDirectory = New-TestIdentiflyConnection @(New-TestDirectoryEntry)
        $options = @{
            DomainFqdn = 'ad-2.branch.example.org'
            DomainName = 'TEST-TEAM'
            ComputerPrefix = 'PC2'
            CollectedAtUtc = $collected
        }
        $records = @(
            New-TestIdentiflyRecord -Key '1' -Name 'Pc2-01' -Login 'test-team\demo'
            New-TestIdentiflyRecord -Key '2' -Name 'pc2-02' -Login 'ad-2.branch.example.org\DEMO'
            New-TestIdentiflyRecord -Key '3' -Name 'PC2-03' -Login 'ad-2\demo'
            New-TestIdentiflyRecord -Key '4' -Name 'PC2-04' -Login 'CORP\demo'
        )
        $rows = @(ConvertTo-IdentiflyRows @options -Records $records)
        ($rows.LoginState -join ',') | Should BeExactly 'Matched,Matched,Unresolved,Unresolved'
        $rows[0].Account.DomainName | Should BeExactly 'TEST-TEAM'
        $fakeDirectory.Requests[0].DistinguishedName | Should Be 'DC=ad-2,DC=branch,DC=example,DC=org'
        Assert-MockCalled New-IdentiflyLdapConnection -Times 1 -Exactly -Scope It -ParameterFilter { $DomainFqdn -eq 'ad-2.branch.example.org' }
        { ConvertTo-IdentiflyRows @options -Records (New-TestIdentiflyRecord) } | Should Throw 'computer name'
    }

    It 'rejects invalid or unsafe LDAP hosts, including when there are no login candidates' {
        $record = New-TestIdentiflyRecord -Login ''
        $invalid = @('local', '127.0.0.1', 'example.org:389', 'example.org/path', 'host..example.org',
            'a,b.example.org', 'host-.example.org', '-test.example.org', 'example.org.', 'a b.example.org',
            'host.example.org,DC=other', (('a' * 64) + '.example.org'), (('a.' * 126) + 'org'))
        foreach ($fqdn in $invalid) {
            { Test-IdentiflyDirectory -DomainFqdn $fqdn } | Should Throw
            { ConvertTo-IdentiflyRows -Records $record -CollectedAtUtc $collected -ComputerPrefix LAB -DomainFqdn $fqdn -DomainName CORP } | Should Throw
        }
        Assert-MockCalled New-IdentiflyLdapConnection -Times 0 -Exactly -Scope It
    }

    It 'rejects unsafe short names and non-alphanumeric computer prefixes before connection' {
        $record = New-TestIdentiflyRecord
        foreach ($shortName in @('', 'A\B', 'A B', '-ORG', 'ORG-', 'corp.example.org', ('X' * 16))) {
            { ConvertTo-IdentiflyRows -Records $record -CollectedAtUtc $collected -DomainFqdn 'corp.example.org' -ComputerPrefix LAB -DomainName $shortName } | Should Throw
        }
        foreach ($prefix in @('', 'LAB-', 'LAB.*', '.*', 'LAB ', 'LAB_', 'LAB/')) {
            { ConvertTo-IdentiflyRows -Records $record -CollectedAtUtc $collected -DomainFqdn 'corp.example.org' -DomainName CORP -ComputerPrefix $prefix } | Should Throw
        }
        Assert-MockCalled New-IdentiflyLdapConnection -Times 0 -Exactly -Scope It
    }

    It 'preflights an explicit signed, sealed domain search without returning directory data' {
        $fakeDirectory = New-TestIdentiflyConnection @(New-TestDirectoryEntry)
        $result = Test-IdentiflyDirectory -DomainFqdn 'corp.example.org'
        ($result -is [bool]) | Should Be $true
        $result | Should Be $true
        Assert-MockCalled New-IdentiflyLdapConnection -Times 1 -Exactly -Scope It -ParameterFilter { $DomainFqdn -eq 'corp.example.org' }
        $fakeDirectory.Bound | Should Be $true
        $fakeDirectory.Disposed | Should Be $true
        $fakeDirectory.AuthType | Should Be 'Negotiate'
        $fakeDirectory.SessionOptions.Signing | Should Be $true
        $fakeDirectory.SessionOptions.Sealing | Should Be $true
        $fakeDirectory.SessionOptions.ReferralChasing | Should Be 'None'
        $fakeDirectory.Requests[0].Scope | Should Be 'Base'
        $fakeDirectory.Requests[0].DistinguishedName | Should Be 'DC=corp,DC=example,DC=org'
    }

    It 'fails preflight on failed bind, non-success search or missing domain' {
        foreach ($fakeDirectory in @(
            New-TestIdentiflyConnection -FailBind
            New-TestIdentiflyConnection -ResultCode 3
            New-TestIdentiflyConnection
        )) {
            { Test-IdentiflyDirectory -DomainFqdn 'corp.example.org' } | Should Throw 'directory'
            $fakeDirectory.Disposed | Should Be $true
        }
    }
}
