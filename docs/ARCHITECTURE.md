# Core Identity architecture

[Overview](../README.md) · [Setup and operations](TECHNICAL.md) · [Latest computer query](../database/queries/Latest-Computers.sql)

Core Identity collects **what BigFix last observed** and associates each login with an AD account when possible. The collector runs independently of employee web requests. The five-minute schedule controls how often the collector checks the report. A target that reported yesterday can still appear in a successful run today.

## System boundaries

```mermaid
flowchart LR
    PC["Managed PCs"] -->|Existing target updates| BF["BigFix Remote Control"]
    subgraph Windows["Windows collector host"]
        Task["Task Scheduler"] --> Sync["Sync.ps1"]
        Sync -->|Start child process| Reader["Node.js and Edge"]
        Reader -->|Validated rows over pipe| Sync
        Local["Private state directory"] --- Reader
        Local --- Sync
    end
    Operator["Operator"] -->|Interactive sign-in| Reader
    Reader -->|HTTPS target search| BF
    Sync -->|Signed and sealed LDAP| AD["Active Directory"]
    Sync -->|Encrypted transaction| SQL[("SQL Server")]
    App["Service desk or application backend"] -->|Read-only query| SQL
```

- **BigFix** supplies the hardware key, computer name, address list, reported login and update time. This adapter reads an authorized portal search. It does not run commands on the targets or require a REST API.
- **Windows** hosts a dedicated Edge profile, the local configuration, a Windows-protected SQL credential, a lock file and status summaries. The operator signs in through the portal's normal workflow. An expired session can require another sign-in.
- **Active Directory** supplies account identity and optional employee metadata. The collector queries one configured domain under the Windows task identity.
- **SQL Server** holds shared history. Give consumers a separate read-only account or a narrowly scoped stored procedure. Only trusted server-side code should query personal data.

## What happens in one run

1. [Sync.ps1](../collector/Sync.ps1) acquires an exclusive file handle and validates the five site settings. It starts [report.cjs](../collector/report.cjs) with a bounded wait.
2. [portal.cjs](../collector/portal.cjs) opens Edge with the dedicated profile. The report reader requires the configured HTTPS origin and target search URL, a single table, recognizable headers and a complete row range. It rejects duplicate hardware keys, invalid dates, malformed addresses and out-of-scope computer names. The report travels over a process pipe without a CSV export.
3. [Directory.ps1](../collector/Directory.ps1) validates the rows, normalizes IPs, deduplicates account names and escapes LDAP filter values. It searches up to 100 names per request. The collector finishes directory validation before it starts a database write.
4. The collector compares its UTC clock with SQL Server, adjusts local collection and directory times for small offsets, and preserves the source timestamp. It stops if the absolute database offset exceeds 15 minutes or a report is more than 15 minutes ahead of collection time.
5. [SqlSync.ps1](../collector/SqlSync.ps1) creates [temporary tables](../collector/sql/Stage.sql) and bulk copies typed rows on the same connection. [Publish.sql](../collector/sql/Publish.sql) serializes publication with a transaction-owned application lock. The default rehearsal rolls the transaction back. `-Commit` persists it.
6. The collector records timing, counts and a limited failure summary locally. SQL publication is atomic. The status file is separate from that transaction, so check the SQL run ID if the process stops just after a commit.

## Data model

The five tables keep their original `Identifly` names. The [migration](../database/migrations/001_identifly.sql) defines the keys, foreign keys, constraints and indexes.

```mermaid
erDiagram
    IdentiflyComputer ||--o{ IdentiflyObservation : reports
    IdentiflySyncRun ||--o{ IdentiflyObservation : publishes
    IdentiflyDirectoryAccount o|--o{ IdentiflyObservation : resolves
    IdentiflyObservation ||--o{ IdentiflyObservationIP : includes
```

| Table | Identity and meaning |
| --- | --- |
| `IdentiflyComputer` | One device per `(SourceInstance, HardwareKey)`. The source is the normalized BigFix hostname. Renaming a PC preserves its history if its key stays stable. |
| `IdentiflyDirectoryAccount` | One AD object per `DirectoryGuid`. A login name, employee ID and employee number are separate strings. Leading zeros are significant. |
| `IdentiflySyncRun` | A publication attempt identified by `RunId`. A committed run may have zero new observations. A failed transaction leaves no new run row. |
| `IdentiflyObservation` | One recorded version per computer within a run. Contains name, reported login, optional account link, login state and both source and collection times. |
| `IdentiflyObservationIP` | Zero or more unique addresses per observation. Network-order binary values use 4 bytes for IPv4 and 16 for IPv6. IPv4-mapped IPv6 is normalized to IPv4. Interface scope IDs are discarded. |

### Login states

| State | Interpretation |
| --- | --- |
| `Matched` | An account was resolved. Check `IsEnabled` separately. A match alone says nothing about whether the person is present. |
| `Unresolved` | A login was reported but could not be mapped in the configured domain. The original login remains available. |
| `Unknown` | The report contained no login. The previous user is never substituted for a blank login. |

The lookup accepts a bare account name or an account qualified by the configured short or DNS domain name. Foreign domains and UPN-style logins do not resolve. A directory failure, ambiguous result or batch with unresolved logins and zero matches stops publication. A complete report with only blank logins can be stored.

### History and time

- **`ReportedAtUtc`** is BigFix's update time. A late report can enter history without displacing a newer report. This timestamp is not a Windows sign-in event.
- **`CollectedAtUtc`** is the time a stored version was collected. Re-reading identical data does not refresh it. Use the successful run time to check the scheduler.
- **`DirectoryCheckedAtUtc`** belongs to the latest stored account metadata. Newer AD results can refresh the account without inserting a new observation. Missing display names and employee fields preserve the last nonempty values. Historical joins therefore show the account's stored metadata, which may have changed since the report.

For the same device and report time, a changed computer name, login, address set or newly resolved account can add a version. Address ordering alone has no effect. Once a login at that report time has a resolved binding, reusing the same login for a different AD object does not silently reassign that report. A new timestamp can establish a new binding.

Each scheduled execution starts with a new run ID. Replaying an already successful ID through the writer is safe. A computer disappearing from a report is **not** a sign-out or deletion event. Old observations remain until an operator applies an approved retention policy.

## How a backend should interpret a result

The [sample query](../database/queries/Latest-Computers.sql) considers only successful runs for one source. It ranks observations by source time, collection time and observation ID, in descending order. It then checks the latest computer name against the prefix, joins addresses and counts computers per IP before applying the optional IP filter.

| Result | Suggested behavior |
| --- | --- |
| No rows | Show no known mapping. Do not fall back to an older address assignment. |
| Multiple computers | Return the candidates as ambiguous. The count includes stale records within the selected scope. |
| One computer, old report or unexpected future time | Show its last report time and flag the data for review. Set a freshness limit using your measured BigFix update interval. |
| One recent result, disabled or missing account | Show the device and login state. Leave the employee association unconfirmed. |
| One recent result with an enabled match | Offer it as a service-desk hint. Authenticate the web user independently. |

A user can have several devices, and a device can have several addresses. NAT, VPNs, proxies and shared workstations can all obscure the relationship between an HTTP request and a person. The collector supplies no HTTP authentication, session assurance or access grants.
