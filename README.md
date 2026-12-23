# Core Identity

Core Identity helps a service desk answer **which computer last reported this IP address, and which Windows account did it report?** A scheduled Windows collector reads an existing BigFix Remote Control report, looks up accounts in Active Directory and writes observations to SQL Server. It needs no extra software on employee PCs, browser visit from employees or CSV handoff.

[Architecture and data model](docs/ARCHITECTURE.md) · [Installation and operations](docs/TECHNICAL.md) · [SQL lookup](database/queries/Latest-Computers.sql)

## Why keep observations?

A laptop can switch networks while its user stays signed in. Later, another computer can receive its old address. These fictional reports illustrate why the collector keeps a history per device.

| Reported time (UTC) | Computer | Reported login | Address |
| --- | --- | --- | --- |
| 09:00 | LAB-01 | `CORP\alex` | `192.0.2.1` |
| 09:05 | LAB-01 | `CORP\alex` | `192.0.2.2` |
| 09:10 | LAB-02 | `CORP\sam` | `192.0.2.1` |

At 09:10 a lookup for `192.0.2.1` should return LAB-02. Searching the entire history for that address would also find LAB-01. The supplied query picks the newest successful observation of each computer **before** filtering by address. If two computers still report the same address, the query returns both and shows the count.

**Use these results as inventory evidence.** BigFix can report an old login, the same account can appear on several PCs, and a proxy can hide the client's address. Use your application's own sign-in and authorization checks for access decisions.

## Start here

1. Check that the [BigFix report format](docs/TECHNICAL.md#report-requirements) matches your environment. The collector uses the portal UI and a dedicated Edge profile.
2. Prepare a Windows host, a readable AD domain and a SQL Server database named `CoreIdentity`. See the [setup guide](docs/TECHNICAL.md).
3. Copy [config.example.json](collector/config.example.json) to `collector/config.local.json` and set the site values. Store the SQL credential separately under the scheduled task's Windows account.
4. Sign in to BigFix, run the default rollback rehearsal and review the summary before enabling `-Commit`. The guide includes a five-minute scheduled task and recovery steps.

## Repository guide

| Location | Purpose |
| --- | --- |
| [Collector](collector/Sync.ps1) | Coordinates report validation, directory enrichment, time checks and publication |
| [Browser adapter](collector/report.cjs) | Reads a complete target search result through Microsoft Edge |
| [Directory adapter](collector/Directory.ps1) | Resolves logins and reads optional employee identifiers |
| [Schema](database/migrations/001_identifly.sql) | Installs five tables and their indexes |
| [Publication SQL](collector/sql/Publish.sql) | Updates account metadata and records changes in a transaction |
| [Tests](collector/tests) | Synthetic fixtures and opt-in SQL Server LocalDB integration tests |

The integration surface is SQL. A backend can use the [read-only query](database/queries/Latest-Computers.sql) with typed parameters. This repository does not host an HTTP endpoint. The `Identifly` prefix in SQL objects and PowerShell functions is retained for compatibility.

Keep site configuration, credentials, Edge profiles, reports and employee data out of source control. Use fictional values in issues and test fixtures.
