# Core Identity technical guide

[Overview](../README.md) · [Architecture](ARCHITECTURE.md) · [Troubleshooting](#troubleshooting) · [Tests](#tests)

Use **Windows PowerShell 5.1** from the repository root. Run the collector, browser sign-in and credential setup as the Windows account that will own the scheduled task. Use separate administrator access for the database installation and any required permissions changes.

## 1. Check prerequisites

| Component | Required setup |
| --- | --- |
| Windows host | A protected local installation folder, an interactive task account, Microsoft Edge, Windows PowerShell 5.1 and Task Scheduler |
| Node.js | Node.js 24 is the tested version. The collector launches `C:\Program Files\nodejs\node.exe`. Install npm with Node.js. |
| BigFix Remote Control | Authorized read access to the target search over HTTPS and permission to automate that report |
| Active Directory | DNS and domain connectivity, integrated Windows authentication and read access to the configured domain and account attributes |
| SQL Server | A database named `CoreIdentity`, compatibility level 120 or later, default SQL endpoint, SQL authentication and a server certificate trusted by Windows that covers `SqlHost` |

Protect the installation before setup. Limit writes to scripts, dependencies and `config.local.json` to trusted maintainers. The configuration selects the server that receives the SQL login. Give the task account read and execute access to the code and modify access to `collector\state`. Restrict access to that directory to the task identity and trusted administrators. Git ignore rules do not protect files on disk.

### Report requirements

The browser visits `https://<BigFixHost>/trc/` and navigates to `/trc/trcSearch.do?search=TARGETS&searchField=<ComputerPrefix>`. Validate the search in the portal with the task user's permissions before scheduling.

- The English result page must display **all matching rows on one page** in a single top-level results table. The page summary must include a range such as `Entries: 20 displaying rows 1 to 20` near the beginning of the page. A zero-row or paginated report stops the sync.
- Include each of these columns once, in any order.

| BigFix column | Expected value |
| --- | --- |
| Hardware Key | Nonempty unique text up to 128 characters |
| Computer Name | Configured prefix followed by letters, digits, periods, underscores or hyphens, up to 255 characters total |
| IP Address List | Empty or semicolon-separated IPv4 and IPv6 addresses |
| Last Update | UTC in `YYYY-MM-DD HH:mm:ss`, optionally with one to three fractional digits |
| Logged User Name | Blank, a bare account name, or a domain-qualified login such as `CORP\alex` |

Confirm the portal displays **UTC**. The parser interprets times without an offset as UTC. A local-time display can silently produce the wrong age. A different portal language, URL, time convention or grid layout requires changes to [portal.cjs](../collector/portal.cjs), [report.cjs](../collector/report.cjs) and their tests.

## 2. Install and configure

From a trusted checkout, install the dependency pinned by the lockfile. Playwright uses the existing Edge installation.

```powershell
& 'C:\Program Files\nodejs\node.exe' --version
npm.cmd ci --prefix .\collector --ignore-scripts
if ($LASTEXITCODE -ne 0) { throw 'Dependency installation failed' }

New-Item -ItemType Directory -Path .\collector\state -Force | Out-Null
if (-not (Test-Path .\collector\config.local.json)) {
    Copy-Item .\collector\config.example.json .\collector\config.local.json
}
```

Check the directory permissions, then edit `collector\config.local.json`. Save it as UTF-8. Use exactly the five string keys in the [example](../collector/config.example.json). The example hosts are fictional.

| Key | Example | Meaning |
| --- | --- | --- |
| `BigFixHost` | `bigfix.example.org` | Portal DNS name and source identity in SQL. Changing it starts a separate device namespace. |
| `ComputerPrefix` | `LAB` | One to 32 ASCII letters or digits. Use the intended spelling for the portal search. |
| `DomainFqdn` | `corp.example.org` | AD DNS domain used for the LDAP connection and search base |
| `DomainName` | `CORP` | AD short name, up to 15 letters or digits with internal hyphens allowed |
| `SqlHost` | `sql.example.org` | DNS name of the SQL Server matching its certificate |

Supply fully qualified DNS names without a scheme, port, instance suffix or path. Do not put passwords, session tokens or connection strings in this file.

Validate the configuration and test a signed, sealed LDAP bind and base search. A successful preflight returns `True`. Attribute permissions are exercised during rehearsal.

```powershell
. .\collector\Sync.ps1
. .\collector\Directory.ps1
$site = Read-CoreSettings .\collector\config.local.json
Test-IdentiflyDirectory -DomainFqdn $site.DomainFqdn
```

## 3. Prepare SQL Server

1. Have the DBA create `CoreIdentity` if needed and select it in SQL Server Management Studio. Review the [migration](../database/migrations/001_identifly.sql) and back up any existing database before applying changes.
2. In a dedicated query window, start `BEGIN TRANSACTION`. Execute the entire migration as one batch, then run [verify.sql](../database/tests/verify.sql) as a separate batch on the same connection. Expect five table summaries. Run `ROLLBACK TRANSACTION` for the rehearsal.
3. Repeat the transaction, migration and verification. Only after successful checks, run `COMMIT TRANSACTION`. On an error, run `IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION` and investigate. The migration rejects the wrong database and partial installations. It commits its own transaction if run without an outer transaction.
4. Provision a dedicated SQL login and mapped database user for publication. Reserve schema changes for the DBA. The following example assumes an existing database user named `CoreIdentityWriter`.

```sql
USE [CoreIdentity];
GRANT SELECT, INSERT, UPDATE ON dbo.IdentiflyDirectoryAccount TO [CoreIdentityWriter];
GRANT SELECT, INSERT         ON dbo.IdentiflyComputer         TO [CoreIdentityWriter];
GRANT SELECT, INSERT, UPDATE ON dbo.IdentiflySyncRun          TO [CoreIdentityWriter];
GRANT SELECT, INSERT         ON dbo.IdentiflyObservation      TO [CoreIdentityWriter];
GRANT SELECT, INSERT         ON dbo.IdentiflyObservationIP    TO [CoreIdentityWriter];
```

The writer also needs to create session-local temporary tables and acquire the database application lock. Use the rollback rehearsal to validate these permissions. Do not grant administrator privileges to fix an access error.

### Store the SQL credential

In an interactive Windows PowerShell session **on the collector host under the task identity**, run the following command. Enter the SQL login and password in the prompt. Use the SQL login name without a Windows domain prefix.

```powershell
$credential = Get-Credential -Message 'Core Identity SQL writer login'
if ($null -eq $credential) { throw 'Credential entry cancelled' }
$credential | Export-Clixml -LiteralPath .\collector\state\sql.credential.xml
Remove-Variable credential
```

Windows protects the exported password with DPAPI for that Windows user on that host. The username remains readable. Protect the entire file. Repeat this step after a password rotation, task account change or host migration. The SQL connection requires encryption and certificate verification.

## 4. Sign in and rehearse

The sign-in helper opens a dedicated Edge profile. Complete your normal login and any required MFA. Leave that browser open while the helper checks for the report. It closes the browser when finished.

```powershell
node .\collector\portal.cjs --signin
if ($LASTEXITCODE -ne 0) { throw 'Check portal-status.json before continuing' }
Get-Content -Raw .\collector\state\portal-status.json | ConvertFrom-Json
```

Expect `Report`. This confirms the search screen is visible. The next step checks the actual table, AD enrichment and database transaction. Always use `Sync.ps1` to collect data. Running `report.cjs` directly through a pipe can expose raw employee records.

```powershell
powershell.exe -NoProfile -NonInteractive -File .\collector\Sync.ps1
if ($LASTEXITCODE -ne 0) { throw 'Check rehearsal-status.json' }
$check = Get-Content -Raw .\collector\state\rehearsal-status.json | ConvertFrom-Json
$check | Select-Object Status, Step, Computers, Matched, Unresolved, Unknown, NewestReportUtc
$check.Database
```

Expect `RolledBack`, `Complete` and `Database.RolledBack = True`. This rehearsal contacts BigFix, AD and SQL, and performs the write inside a transaction. It leaves no committed inventory rows. Compare the computer count with the authorized BigFix search, check report times and investigate unexpected login counts. Missing optional employee fields can reflect AD permissions or absent attributes.

Once the rehearsal is acceptable, publish a single run.

```powershell
powershell.exe -NoProfile -NonInteractive -File .\collector\Sync.ps1 -Commit
if ($LASTEXITCODE -ne 0) { throw 'Check sync-status.json' }
$run = Get-Content -Raw .\collector\state\sync-status.json | ConvertFrom-Json
$run | Select-Object RunId, Status, Step, FinishedUtc, Computers, Matched, Unresolved, Unknown
$run.Database
```

Expect `Succeeded` and `Database.RolledBack = False`. Later successful runs can have `ObservationsInserted = 0` when the report has not changed.

## 5. Schedule a five-minute check

Run this once under the task identity from the repository root. The task uses a limited interactive token and runs only while that Windows account is signed in. The example does not store a Windows password or automatically renew an expired portal session.

```powershell
$script = (Resolve-Path .\collector\Sync.ps1).Path
$owner = [Security.Principal.WindowsIdentity]::GetCurrent().Name
$action = New-ScheduledTaskAction -Execute "$PSHOME\powershell.exe" -Argument (
    '-NoProfile -NonInteractive -WindowStyle Hidden -File "{0}" -Commit' -f $script
)
$principal = New-ScheduledTaskPrincipal -UserId $owner -LogonType Interactive -RunLevel Limited
$trigger = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1) -RepetitionInterval (New-TimeSpan -Minutes 5)
$settings = New-ScheduledTaskSettingsSet -MultipleInstances IgnoreNew
Register-ScheduledTask -TaskName 'Core Identity Sync' -Action $action -Principal $principal -Trigger $trigger -Settings $settings
```

Verify a new `RunId` and `FinishedUtc` after the task fires. Monitor both the job result and the age of the actual reports. A five-minute task interval cannot guarantee a five-minute-old login.

```powershell
Get-ScheduledTaskInfo -TaskName 'Core Identity Sync' | Select-Object LastRunTime, LastTaskResult, NextRunTime
Get-Content -Raw .\collector\state\sync-status.json | ConvertFrom-Json
```

## 6. Query and integrate

Open [Latest-Computers.sql](../database/queries/Latest-Computers.sql) in `CoreIdentity`. Set `@SourceInstance` to the lowercase BigFix hostname and `@ComputerPrefix` to the site prefix. Leave `@AddressBytes` at `NULL` for all computers or set it to network-order bytes, such as `0xC0000201` for `192.0.2.1`.

For a backend, remove the sample `DECLARE` block and bind typed parameters with your SQL driver. Take the source and prefix from trusted server configuration. Use a separate read-only principal. If a service must only see one site, enforce that restriction with database permissions and a scoped view or stored procedure. Query parameters alone do not enforce access boundaries.

| Parameter | SQL type | Source |
| --- | --- | --- |
| `@SourceInstance` | `nvarchar(255)` | Lowercase BigFix hostname |
| `@ComputerPrefix` | `nvarchar(32)` | Configured scope |
| `@AddressBytes` | `varbinary(16)` | Parsed IPv4 or IPv6 address, normalized before lookup |

For example, a .NET caller can calculate the binary value this way.

```powershell
$address = [Net.IPAddress]::Parse('192.0.2.1')
if ($address.IsIPv4MappedToIPv6) { $address = $address.MapToIPv4() }
$addressBytes = $address.GetAddressBytes()
```

The query returns one row per address, or a null IP for an addressless computer in the full list. Check `ComputersReportingIP`, `ReportAgeMinutes`, `LoginState` and `IsEnabled` before displaying a suggested association. A shared IP count includes stale reports. A missing mapping is a normal result. See the [interpretation guide](ARCHITECTURE.md#how-a-backend-should-interpret-a-result) for examples. Use application authentication for the actual visitor.

## Troubleshooting

Read the **current** status file and check its timestamp. A missing state directory, access denial, locked file or failure before startup can leave a previous summary in place. Exit code 0 means the requested sync mode completed, including a successful rehearsal. A failed sync returns a nonzero code.

| Step or reason | What to check |
| --- | --- |
| `InvalidConfiguration` | Verify the local filename, exact key spelling, DNS names and quoted prefix. |
| `SignInRequired` | Pause the task, wait for the current run to finish, sign in with `portal.cjs --signin` and rehearse again. |
| `ReportUnavailable`, `UnexpectedReport` or `InvalidColumns` | Check target search access, the final URL, table layout and English column headings. |
| `PartialReport` | Check that the report is nonempty, shows every row on one page and has a matching range summary. |
| `InvalidRow`, `InvalidHardwareKey` or `InvalidAddress` | Inspect the source report privately for an out-of-scope name, duplicate key or malformed address. |
| `BrowserError` or `BrowserTimeout` | Check Edge installation, portal connectivity and whether another process owns the dedicated profile. |
| `Directory` or `NoMatches` | Check LDAP preflight, AD permissions, short and DNS domain names and the login format. |
| `ClockMismatch` or `InvalidTime` | Compare SQL Server, host and source UTC clocks. Check the portal timezone and date format. |
| `Connect` or `Publish` | Check DPAPI account and host, SQL certificate, login, database, schema, grants and any `SqlError` or `SqlLine` in the summary. |

### Pause, recover and upgrade

```powershell
Disable-ScheduledTask -TaskName 'Core Identity Sync'
Get-ScheduledTask -TaskName 'Core Identity Sync' | Select-Object TaskName, State
```

Wait for a running job to finish. Repair the issue, rotate the SQL credential or repeat interactive sign-in as needed. Before upgrading, preserve the protected local state, review changes, back up SQL and reinstall dependencies using the lockfile. Rehearse before resuming.

```powershell
Enable-ScheduledTask -TaskName 'Core Identity Sync'
```

If an upgrade fails, keep the task disabled and restore the last reviewed collector version compatible with the database. A rehearsal cannot undo a previously committed sync. The schema migration is forward-only after commit. Plan database recovery with the DBA. Define access, backup and retention rules for history before collecting employee records. There is no automated purge in this release.

## Tests

Use a development checkout with the dependencies installed. The fixtures are synthetic. The PowerShell examples use the Pester 3.4 command interface in Windows PowerShell 5.1.

```powershell
npm.cmd test --prefix .\collector
if ($LASTEXITCODE -ne 0) { throw 'JavaScript tests failed' }
$tests = @(
    'collector\tests\Settings.Tests.ps1'
    'collector\tests\Directory.Tests.ps1'
    'collector\tests\Sync.Tests.ps1'
    'collector\tests\SqlSync.Tests.ps1'
)
$code = @('collector\Sync.ps1', 'collector\Directory.ps1', 'collector\SqlSync.ps1')
$result = Invoke-Pester -Script $tests -CodeCoverage $code -PassThru
if ($result.FailedCount) { throw 'PowerShell tests failed' }
```

To include database integration, install SQL Server LocalDB on the development machine. Run the following in the same shell. The suite creates a uniquely named temporary LocalDB instance, tests a case-sensitive database at compatibility level 120 and removes its database and instance on completion. It never needs the configured SQL server.

```powershell
$localDb = (Get-Command SqlLocalDB.exe -ErrorAction Stop).Source
$integration = @{ Path = $tests[3]; Parameters = @{ SqlLocalDb = $localDb } }
$result = Invoke-Pester -Script @($tests[0], $tests[1], $tests[2], $integration) -CodeCoverage $code -PassThru
if ($result.FailedCount) { throw 'Integration tests failed' }
```

The LocalDB suite runs the migration twice, checks the catalog and exercises [mapping checks](../database/tests/identifly.sql) in a disposable transaction. It also checks rollback, retry, changed addresses, shared addresses and the example lookup. Do not run the synthetic write fixtures against a live employee database.
