Describe 'Core Identity settings' {
    . (Join-Path $PSScriptRoot '..\Sync.ps1')
    $sample = Join-Path $PSScriptRoot '..\config.example.json'
    $json = [IO.File]::ReadAllText((Resolve-Path $sample).Path)
    It 'parses the distributed example without connecting anywhere' {
        $settings = Read-CoreSettings $sample
        $settings.BigFixHost | Should Be 'bigfix.example.org'
        $settings.DomainName | Should Be 'CORP'
        $settings.ComputerPrefix | Should Be 'LAB'
    }
    It 'uses a specific site with a UTF-8 BOM and preserves a numeric prefix' {
        $path = Join-Path $TestDrive 'config with spaces.json'
        $other = $json.Replace('LAB','001').Replace('CORP','OFFICE').Replace('bigfix.example.org','PORTAL.site.example.org')
        [IO.File]::WriteAllText($path, $other, [Text.UTF8Encoding]::new($true))
        $settings = Read-CoreSettings $path
        $settings.BigFixHost | Should BeExactly 'portal.site.example.org'
        $settings.ComputerPrefix | Should BeExactly '001'
        $settings.DomainName | Should BeExactly 'OFFICE'
    }
    It 'rejects missing files, invalid shape, unknown keys or unsafe values with a generic error' {
        $path = Join-Path $TestDrive 'invalid.json'
        {Read-CoreSettings $path} | Should Throw 'InvalidConfiguration'
        foreach ($case in @(
            'null', '{}', 'not json', ('['+$json+']'),
            $json.Replace('BigFixHost','bigfixHost'), $json.Replace('LAB','%'),
            $json.Replace('"LAB"','false'), $json.Replace('CORP','bad/user'),
            $json.Replace('bigfix.example.org','https://host.example.org/other'),
            $json.Replace('corp.example.org','ldap.example.org,dc=untrusted'),
            $json.Replace('sql.example.org','sql.example.org;Encrypt=False'),
            $json.Replace('sql.example.org','localhost'),
            $json.Replace('{','{"extra":"sensitive",')
        )) {
            [IO.File]::WriteAllText($path, $case)
            { Read-CoreSettings $path } | Should Throw 'InvalidConfiguration'
        }
    }
    It 'keeps the database guard and requires certificate verification' {
        $cs = [Data.SqlClient.SqlConnectionStringBuilder]::new((New-CoreConnectionString 'data.example.org'))
        $cs.DataSource | Should BeExactly 'data.example.org'
        $cs.InitialCatalog | Should BeExactly 'CoreIdentity'
        $cs.TrustServerCertificate | Should Be $false
        $cs.Encrypt | Should Be $true
        $cs.PersistSecurityInfo | Should Be $false
        $cs.Password | Should BeNullOrEmpty
    }
}
