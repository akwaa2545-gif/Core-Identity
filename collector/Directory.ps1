# Windows PowerShell 5.1, integrated authentication under the collector identity.
Add-Type -AssemblyName System.DirectoryServices.Protocols -ErrorAction Stop

function ConvertTo-IdentiflySearchBase {
    param([Parameter(Mandatory)][string]$DomainFqdn)
    $ip = $null
    if ($DomainFqdn.Length -gt 253 -or !$DomainFqdn.Contains('.') -or [Net.IPAddress]::TryParse($DomainFqdn, [ref]$ip)) {
        throw 'Expected a fully qualified directory domain name.'
    }
    # Restrict each DNS label before using it in either an LDAP host or a DN.
    $components = foreach ($label in $DomainFqdn.Split('.')) {
        if ($label -cnotmatch '\A[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?\z') {
            throw 'Invalid directory domain label.'
        }
        "DC=$label"
    }
    $components -join ','
}

function New-IdentiflyLdapConnection {
    param([Parameter(Mandatory)][string]$DomainFqdn)
    [System.DirectoryServices.Protocols.LdapConnection]::new($DomainFqdn)
}

function Get-IdentiflyDirectoryText {
    param($Attributes, [string]$Name, [int]$MaxLength)
    $attribute = $Attributes[$Name]
    if ($null -eq $attribute) { return }
    if ($attribute.Count -ne 1) { throw 'Ambiguous directory attribute.' }
    $value = $attribute.GetValues([string])[0]
    if ($value.Length -gt $MaxLength -or $value -match '\p{Cc}') {
        throw 'Invalid directory attribute.'
    }
    if (![string]::IsNullOrWhiteSpace($value)) { $value }
}

function ConvertTo-IdentiflyAccount {
    param($Attributes, [string]$DomainName)
    $sam = Get-IdentiflyDirectoryText $Attributes 'samaccountname' 256
    $flags = Get-IdentiflyDirectoryText $Attributes 'useraccountcontrol' 10
    $guidAttribute = $Attributes['objectguid']
    if (!$sam -or !$flags -or $flags -notmatch '\A[0-9]+\z' -or $guidAttribute.Count -ne 1) {
        throw 'Missing or invalid directory account attributes.'
    }
    $guid = [guid]::new([byte[]]$guidAttribute.GetValues([byte[]])[0])
    if ($guid -eq [guid]::Empty) { throw 'Invalid directory GUID.' }
    [pscustomobject]@{
        DirectoryGuid = $guid
        DomainName = $DomainName
        AccountName = $sam
        DisplayName = Get-IdentiflyDirectoryText $Attributes 'displayname' 400
        EmployeeId = Get-IdentiflyDirectoryText $Attributes 'employeeid' 128
        EmployeeNumber = Get-IdentiflyDirectoryText $Attributes 'employeenumber' 128
        IsEnabled = (([int]$flags -band 2) -eq 0)
        DirectoryCheckedAtUtc = [datetime]::UtcNow
    }
}

function New-IdentiflyDirectoryRequest {
    param([Parameter(Mandatory)][string]$SearchBase, [string[]]$Names, [switch]$Preflight)
    if ($Preflight) {
        # RFC 4511 attribute selector 1.1 requests no attributes.
        return [System.DirectoryServices.Protocols.SearchRequest]::new(
            $SearchBase, '(objectClass=domainDNS)', 'Base', [string[]]@('1.1'))
    }
    $conditions = foreach ($name in $Names) {
        # RFC 4515 escaping for the assertion value only. Escape backslash first.
        $escaped = $name.Replace('\', '\5c').Replace('*', '\2a').Replace('(', '\28').Replace(')', '\29').Replace([string][char]0, '\00')
        "(sAMAccountName=$escaped)"
    }
    $filter = '(&(objectCategory=person)(objectClass=user)(|' + ($conditions -join '') + '))'
    $properties = [string[]]@('objectGUID', 'sAMAccountName', 'userAccountControl', 'displayName', 'employeeID', 'employeeNumber')
    [System.DirectoryServices.Protocols.SearchRequest]::new($SearchBase, $filter, 'Subtree', $properties)
}

function Invoke-IdentiflyDirectory {
    param([string]$DomainFqdn, [string]$DomainName, [string[]]$Names, [switch]$Preflight)
    $searchBase = ConvertTo-IdentiflySearchBase $DomainFqdn
    $matchesByName = [System.Collections.Generic.Dictionary[string,object]]::new([StringComparer]::OrdinalIgnoreCase)
    if (!$Preflight -and !$Names.Count) { return $matchesByName }
    $seenIds = [System.Collections.Generic.HashSet[guid]]::new()
    $connection = $null
    try {
        $connection = New-IdentiflyLdapConnection -DomainFqdn $DomainFqdn
        $connection.AuthType = [System.DirectoryServices.Protocols.AuthType]::Negotiate
        $connection.Timeout = [timespan]::FromSeconds(30)
        $connection.SessionOptions.ProtocolVersion = 3
        $connection.SessionOptions.ReferralChasing = [System.DirectoryServices.Protocols.ReferralChasingOptions]::None
        $connection.SessionOptions.Signing = $true
        $connection.SessionOptions.Sealing = $true
        $connection.Bind()
        if ($Preflight) {
            $result = $connection.SendRequest((New-IdentiflyDirectoryRequest -SearchBase $searchBase -Preflight))
            if ($result.ResultCode -ne 0 -or $result.Entries.Count -ne 1) { throw 'Domain unavailable.' }
            return $true
        }
        $batchSize = 100
        for ($i = 0; $i -lt $Names.Count; $i += $batchSize) {
            $last = [math]::Min($i + $batchSize, $Names.Count) - 1
            $batch = [string[]]$Names[$i..$last]
            $result = $connection.SendRequest((New-IdentiflyDirectoryRequest -SearchBase $searchBase -Names $batch))
            if ($result.ResultCode -ne 0) { throw 'Incomplete directory search.' }
            foreach ($entry in $result.Entries) {
                $account = ConvertTo-IdentiflyAccount $entry.Attributes $DomainName
                # AD comparisons can be broader than ordinal case-insensitive equality.
                if (![Linq.Enumerable]::Contains($batch, $account.AccountName, [StringComparer]::OrdinalIgnoreCase)) { continue }
                if (!$seenIds.Add($account.DirectoryGuid)) { throw 'Duplicate directory GUID.' }
                $matchesByName.Add($account.AccountName, $account)
            }
        }
        $matchesByName
    } catch {
        # LDAP diagnostics and duplicate-key exceptions can include personal data.
        throw 'The directory query failed or returned invalid or ambiguous account data.'
    } finally {
        if ($null -ne $connection) { $connection.Dispose() }
    }
}

function Test-IdentiflyDirectory {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$DomainFqdn)
    Invoke-IdentiflyDirectory -DomainFqdn $DomainFqdn -Preflight
}

function ConvertTo-IdentiflyAddresses {
    param($Addresses)
    $seen = [System.Collections.Generic.HashSet[string]]::new()
    foreach ($item in $Addresses) {
        if ($item -isnot [string]) { throw 'Invalid address list.' }
        foreach ($token in $item.Split(';')) {
            $text = $token.Trim()
            if (!$text) { continue }
            $ip = $null
            if ($text -notmatch '\A[0-9a-fA-F:.]+(?:%[0-9]+)?\z' -or ![Net.IPAddress]::TryParse($text, [ref]$ip)) {
                throw 'Invalid IP address.'
            }
            # TryParse also accepts legacy abbreviated, octal and numeric IPv4.
            if ($ip.AddressFamily -eq 'InterNetwork' -and $text -cne $ip.ToString()) {
                throw 'Invalid IPv4 format.'
            }
            if ($ip.IsIPv4MappedToIPv6) { $ip = $ip.MapToIPv4() }
            # The database key stores network bytes, without interface scope IDs.
            $address = [Net.IPAddress]::new($ip.GetAddressBytes())
            if ($seen.Add($address.ToString())) { $address }
        }
    }
}

function Get-IdentiflyCandidate {
    param([string]$Login, [string]$DomainName, [string]$DomainFqdn)
    if (!$Login) { return }
    $parts = $Login.Split('\')
    if ($parts.Count -gt 2) { return }
    $comparer = [StringComparer]::OrdinalIgnoreCase
    if ($parts.Count -eq 2 -and !$comparer.Equals($parts[0], $DomainName) -and !$comparer.Equals($parts[0], $DomainFqdn)) {
        return
    }
    $name = $parts[-1]
    if ($name -and $name.Length -le 256 -and $name -ceq $name.Trim() -and $name -notmatch '[@/]') { $name }
}

function ConvertTo-IdentiflyReport {
    param($Record, [datetime]$CollectedAtUtc, [string]$DomainName, [string]$DomainFqdn, [string]$ComputerPrefix)
    $key = $Record.HardwareKey
    $computer = $Record.ComputerName
    $reported = $Record.ReportedAtUtc
    $login = $Record.ReportedLogin
    if ($key -isnot [string] -or !$key -or $key -cne $key.Trim() -or $key.Length -gt 128 -or $key -match '\p{Cc}') {
        throw 'Invalid hardware key.'
    }
    if ($computer -isnot [string] -or $computer.Length -gt 255 -or $computer -cnotmatch '\A[A-Za-z0-9._-]+\z' -or
        !$computer.StartsWith($ComputerPrefix, [StringComparison]::OrdinalIgnoreCase)) {
        throw 'Invalid or out-of-scope computer name.'
    }
    # Permit small source clock differences, including reports up to 15 minutes ahead.
    if ($reported -isnot [datetime] -or $reported.Kind -ne 'Utc' -or $reported.Ticks -eq 0 -or
        ($reported - $CollectedAtUtc) -gt [timespan]::FromMinutes(15)) {
        throw 'Invalid UTC report time.'
    }
    if ($null -ne $login -and ($login -isnot [string] -or $login.Length -gt 512 -or $login -match '\p{Cc}')) {
        throw 'Invalid reported login.'
    }
    [pscustomobject]@{
        HardwareKey = $key
        ComputerName = $computer
        ReportedAtUtc = $reported
        ReportedLogin = if ([string]::IsNullOrWhiteSpace($login)) { $null } else { $login }
        Candidate = Get-IdentiflyCandidate $login $DomainName $DomainFqdn
        Addresses = [Net.IPAddress[]]@(ConvertTo-IdentiflyAddresses $Record.Addresses)
    }
}

function ConvertTo-IdentiflyRows {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][object[]]$Records,
        [Parameter(Mandatory)][datetime]$CollectedAtUtc,
        [Parameter(Mandatory)][string]$DomainFqdn,
        [Parameter(Mandatory)][ValidateScript({ $_ -cmatch '\A[A-Za-z0-9](?:[A-Za-z0-9-]{0,13}[A-Za-z0-9])?\z' })][string]$DomainName,
        [Parameter(Mandatory)][ValidateScript({ $_ -cmatch '\A[A-Za-z0-9]{1,255}\z' })][string]$ComputerPrefix
    )
    Set-StrictMode -Version 3
    $ErrorActionPreference = 'Stop'
    if ($CollectedAtUtc.Kind -ne 'Utc' -or $CollectedAtUtc.Ticks -eq 0) { throw 'Invalid UTC collection time.' }
    $keys = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $names = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $reports = foreach ($record in $Records) {
        $report = ConvertTo-IdentiflyReport $record $CollectedAtUtc $DomainName $DomainFqdn $ComputerPrefix
        if (!$keys.Add($report.HardwareKey)) { throw 'Duplicate hardware key in batch.' }
        if ($report.Candidate) { [void]$names.Add($report.Candidate) }
        $report
    }
    # Finish validation and all LDAP requests before emitting the first row.
    $accounts = Invoke-IdentiflyDirectory -DomainFqdn $DomainFqdn -DomainName $DomainName -Names @($names)
    foreach ($report in $reports) {
        $account = if ($report.Candidate) { $accounts[$report.Candidate] }
        [pscustomobject]@{
            HardwareKey = $report.HardwareKey
            ComputerName = $report.ComputerName
            ReportedAtUtc = $report.ReportedAtUtc
            CollectedAtUtc = $CollectedAtUtc
            ReportedLogin = $report.ReportedLogin
            LoginState = if ($account) { 'Matched' } elseif ($report.ReportedLogin) { 'Unresolved' } else { 'Unknown' }
            Addresses = $report.Addresses
            Account = $account
        }
    }
}
