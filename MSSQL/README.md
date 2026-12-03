# AssuredRubrikSql: SQL Server backup, export and copy-down with Rubrik

PowerShell tools for running Rubrik SQL Server operations from your own jobs and scripts:

| Command | What it does |
|---|---|
| `Connect-AssuredRubrik` | Signs in with an RSC service account. Run it first. |
| `Invoke-AssuredSqlBackup` | On-demand full or transaction log backup of one or more databases. |
| `Invoke-AssuredSqlExport` | Restores one or more databases to a new copy on a target instance (for example `Sales` to `Sales_new`). Never overwrites. Can leave the copy in RESTORING state. |
| `Invoke-AssuredSqlAgSeed` | Seeds databases onto availability group secondaries from Rubrik backups and joins them to the AG. |
| `Invoke-AssuredSqlExclusionSweep` | Sets copy-down databases (`*_new`, `*_old`) to Don't protect, so the instance SLA Domain does not back them up. |
| `New-AssuredSqlLiveMount` / `Remove-AssuredSqlLiveMount` | Mounts a database straight from a Rubrik snapshot over SMB, and removes the mount. |
| `Start-AssuredCopyDown.ps1` | Ready-made nightly job: reads your list of flagged databases, exports them as `<name>_new`, then runs the exclusion sweep. |

The commands are plain PowerShell with no Rubrik module to install, so you can read, copy and change them as you need.

> **Status:** written against Rubrik's published RSC API schema and the Rubrik cluster REST API, and checked offline (see [Testing](#testing)). It has not yet been run against a live Rubrik cluster. Try every command against development databases before using it on production.

## Contents

1. [How it works](#how-it-works)
2. [Prerequisites](#prerequisites)
3. [Step 1: Create the RSC custom role](#step-1-create-the-rsc-custom-role)
4. [Step 2: Create the RSC service account](#step-2-create-the-rsc-service-account)
5. [Step 3: Choose the account that runs the jobs](#step-3-choose-the-account-that-runs-the-jobs)
6. [Step 4: Install the files and store the credentials](#step-4-install-the-files-and-store-the-credentials)
7. [Step 5: Choose a connection mode](#step-5-choose-a-connection-mode)
8. [Step 6: Test the connection](#step-6-test-the-connection)
9. [How "never overwrite" is enforced](#how-never-overwrite-is-enforced)
10. [Using the commands](#using-the-commands)
11. [The nightly copy-down](#the-nightly-copy-down)
12. [Excluding copy-down databases from backups](#excluding-copy-down-databases-from-backups)
13. [Production: start with copy-only backups](#production-start-with-copy-only-backups)
14. [Availability group seeding](#availability-group-seeding)
15. [Scheduling](#scheduling)
16. [Logs and exit codes](#logs-and-exit-codes)
17. [Troubleshooting](#troubleshooting)
18. [Testing](#testing)

## How it works

Everything authenticates with one **RSC service account**: a client ID and secret created in Rubrik Security Cloud (RSC), limited by a **custom role** that you create. From CDM 9.4, Rubrik clusters no longer issue API tokens themselves, so the service account is the supported way to automate.

The commands work in one of two **modes**, chosen when you connect. Your scripts call the same commands with the same parameters in either mode, so you can switch later without changing them.

| | `Cdm` mode | `Rsc` mode |
|---|---|---|
| Sign-in | Service account in RSC, exchanged through RSC for a Rubrik cluster token | Service account in RSC |
| SQL operations go to | The Rubrik cluster's REST API | RSC's GraphQL API |
| Network from the job host | HTTPS (443) to RSC **and** to the Rubrik cluster | HTTPS (443) to RSC only |
| Extra settings | Cluster UUID and cluster address | None |

The exclusion sweep always uses RSC, in both modes, because only RSC lets it say what happens to existing snapshots when a database is set to Don't protect.

## Prerequisites

- **Rubrik Backup Service (RBS)** installed on every SQL Server host involved: sources, export targets and availability group replicas. The hosts must be added to the Rubrik cluster and visible in RSC.
- **A Windows host to run the jobs.** This can be one of the SQL Servers. It needs:
  - Windows PowerShell 5.1 or PowerShell 7.
  - The **SqlServer** PowerShell module. Install it as an administrator: `Install-Module SqlServer -Scope AllUsers`
  - HTTPS (443) access to your RSC address (`https://<yourcompany>.my.rubrik.com`), and for `Cdm` mode, also to the Rubrik cluster.
- **An RSC administrator** in your organization who can create roles and service accounts (steps 1 and 2).
- **SQL Server permissions** for the Windows account that runs the jobs (step 3).

## Step 1: Create the RSC custom role

The role decides exactly what the service account can do. Create it before the service account.

1. Sign in to RSC as an administrator.
2. Click the **gear icon** (Settings) at the top right, then **Users and Access** (in some RSC releases, **Access Management**).
3. Open **Roles** and click **Create Role**.
4. Name it, for example `SQL Automation`, and add a description such as `Used by the AssuredRubrikSql scripts on <job host>`.
5. In the permissions list, open **Data Protection** (or the **Microsoft SQL Server** section) and grant the permissions below. For each one, choose **specific objects** and select only the SQL Server hosts, instances, availability groups or databases listed in the "Scope" column. Avoid "all objects".

   | Permission (RSC name) | API name | Scope | Needed for |
   |---|---|---|---|
   | View | `VIEW` | Source and target hosts/instances/AGs | Finding databases and instances |
   | Take on-demand snapshot | `TAKE_ON_DEMAND_SNAPSHOT` | Source databases (and AG primary for seeding) | `Invoke-AssuredSqlBackup`, AG seeding |
   | Export | `EXPORT` | Source databases | `Invoke-AssuredSqlExport`, copy-down, AG seeding |
   | Manage protection | `MANAGE_PROTECTION` | **Only** the development instance the copy-down writes to | Exclusion sweep |
   | Refresh data source | `REFRESH_DATA_SOURCE` | Target hosts | Making Rubrik see new databases immediately |
   | Mount | `MOUNT` | Source databases | Only if you use live mounts |

6. **Leave these off**, so the account can never restore over an existing database:
   - **Restore** (`RESTORE`)
   - **Restore to origin** / **Restore to original location** (`RESTORE_TO_ORIGIN`)
7. Leave every other permission off, then save the role.

> The screen layout and labels vary a little between RSC releases. If a permission name differs, match it by meaning using the API name column.

## Step 2: Create the RSC service account

1. In RSC, go to the **gear icon** > **Users and Access** > **Service Accounts**.
2. Click **Add Service Account** (or **Create**).
3. Name it, for example `sql-automation-<jobhost>`, and add a description.
4. Assign the role from step 1. No other roles.
5. Click **Add** / **Create**. RSC shows the **Client ID**, **Client Secret** and **Access Token URI**, and offers a JSON file to download.
6. **Copy the Client ID and Client Secret now.** The secret is shown only once. If you lose it, delete the service account and create a new one.
7. Note your **RSC address**: the start of the Access Token URI, for example `https://yourcompany.my.rubrik.com`.
8. For `Cdm` mode, also note:
   - The **cluster UUID**: in RSC, open **Clusters** (Rubrik clusters inventory), click the cluster, and copy its ID/UUID from the details. On the cluster's own web UI it is under **Settings** > **Cluster information**.
   - The **cluster address**: the DNS name or IP the job host uses to reach the cluster on 443.

Treat the client secret like a password. Anyone with it can do everything the role allows. Do not paste it into tickets, email or chat, and delete the downloaded JSON file once the secret is stored (step 4).

## Step 3: Choose the account that runs the jobs

The stored secret (step 4) is encrypted with Windows DPAPI, so **only the Windows account that stores it can read it, and only on that machine**. Decide which account runs the jobs first.

**Recommended:** a dedicated domain service account, for example `CORP\svc-sqlrubrik`, used:
- as a **SQL Server Agent proxy** for CmdExec job steps, or
- as the "run as" account of a **Windows scheduled task**.

Avoid the SQL Server Agent service's built-in virtual account (`NT SERVICE\SQLSERVERAGENT`): you cannot sign in as it to store the credential.

Give that account these SQL Server permissions:

| Where | Permission | Why |
|---|---|---|
| The server holding your copy-down list (for example `AdminDB`) | `db_datareader` on that database, or SELECT on the table | Reading which databases are flagged |
| Every export target (for example DevSQL) | Login with default permissions (`public`) | Checking whether the target database already exists, and reading the default data/log folders |
| AG replicas (only for `Invoke-AssuredSqlAgSeed`) | `sysadmin`, or `ALTER AVAILABILITY GROUP` and `ALTER ANY DATABASE` | Adding the database to the AG and joining the secondaries |

Rubrik itself does the restores through RBS, so the job account does **not** need restore or create-database rights.

## Step 4: Install the files and store the credentials

1. Copy the `MSSQL` folder to the job host, for example `C:\AssuredRubrikSql`. If you download the files from GitHub, unblock them so PowerShell will run them:

   ```powershell
   Get-ChildItem C:\AssuredRubrikSql | Unblock-File
   ```

2. Open PowerShell **as the job account**. For a domain service account, from an administrator prompt:

   ```powershell
   runas /user:CORP\svc-sqlrubrik powershell.exe
   ```

3. In that window, store the service account. Enter the **Client ID** as the user name and the **Client Secret** as the password:

   ```powershell
   Get-Credential -Message 'RSC service account: Client ID as user name, Client Secret as password' | Export-Clixml -Path C:\AssuredRubrikSql\rsc-sa.xml
   ```

4. Restrict the file to the job account and administrators (it is already encrypted, this is defense in depth):

   ```powershell
   icacls C:\AssuredRubrikSql\rsc-sa.xml /inheritance:r /grant:r "CORP\svc-sqlrubrik:R" "BUILTIN\Administrators:F"
   ```

5. Delete any copy of the service account JSON file you downloaded in step 2.

When the secret changes (for example after rotating it in RSC), repeat step 3 as the job account to overwrite the file.

## Step 5: Choose a connection mode

- **`Cdm` mode (recommended to start):** SQL operations go directly to the Rubrik cluster's REST API, which has been used for SQL automation for years. Needs network access from the job host to both RSC and the cluster.
- **`Rsc` mode:** everything goes through RSC. Use it if the job host cannot reach the cluster, or once you are ready to move fully to Rubrik's cloud API.

Your scripts do not change between modes, only the connection settings.

## Step 6: Test the connection

Still in the PowerShell window running as the job account:

```powershell
Import-Module C:\AssuredRubrikSql\AssuredRubrikSql.psm1

# Cdm mode
Connect-AssuredRubrik -Mode Cdm -RscUrl https://yourcompany.my.rubrik.com -CredentialPath C:\AssuredRubrikSql\rsc-sa.xml `
    -ClusterUuid 00000000-0000-0000-0000-000000000000 -ClusterAddress rubrik-cluster.yourdomain.local -SkipCertificateCheck

# or Rsc mode
Connect-AssuredRubrik -Mode Rsc -RscUrl https://yourcompany.my.rubrik.com -CredentialPath C:\AssuredRubrikSql\rsc-sa.xml
```

`Connected` in the output means the service account works. Then check it can see your databases without changing anything, using the sweep's preview mode:

```powershell
Invoke-AssuredSqlExclusionSweep -HostName devsql01 -WhatIf
```

Use `-SkipCertificateCheck` only if the Rubrik cluster uses its default self-signed certificate. On Windows PowerShell 5.1 it relaxes certificate checks for the whole PowerShell session.

## How "never overwrite" is enforced

RSC has **no separate permission for overwriting**. Overwrite is an option on each export request, available to anyone with the Export permission. So protection comes from three layers:

1. **The role** has no Restore or Restore to origin permission (step 1), so the account cannot restore a database back over its source.
2. **The scripts never ask to overwrite.** Every export is sent with overwrite set to off, and there is no parameter to turn it on.
3. **The scripts check first.** Before each export, `Invoke-AssuredSqlExport` checks whether the target database name already exists on the target instance. If it does, that database is skipped with an error and the others carry on.

Because someone with the client secret could call the Rubrik API directly, **keeping the secret safe (step 4) is part of the protection.**

## Using the commands

Load the module and connect once per PowerShell session:

```powershell
Import-Module C:\AssuredRubrikSql\AssuredRubrikSql.psm1
Connect-AssuredRubrik -Mode Cdm -RscUrl https://yourcompany.my.rubrik.com -CredentialPath C:\AssuredRubrikSql\rsc-sa.xml `
    -ClusterUuid <uuid> -ClusterAddress <cluster> -SkipCertificateCheck
```

Full help for any command: `Get-Help Invoke-AssuredSqlExport -Full`.

**Naming hosts and instances.** Use host names as they appear in RSC (short names and full DNS names both match). The instance defaults to `MSSQLSERVER` (the default instance); give `-Instance` / `-SourceInstance` / `-TargetInstance` for a named instance. For databases in an availability group, use `-AvailabilityGroup` / `-SourceAvailabilityGroup` with the AG name instead of the host and instance.

### On-demand backup

```powershell
# Full backup of two databases, kept under the Gold SLA Domain's retention
Invoke-AssuredSqlBackup -Database Sales, Billing -HostName sqlprod01 -Sla Gold -ForceFull

# Transaction log backup of an AG database
Invoke-AssuredSqlBackup -Database Sales -AvailabilityGroup ProdAG -Log
```

Without `-Sla`, the database's own SLA Domain sets the retention.

### Export (restore to a new copy)

```powershell
# Latest recovery point of Sales and Billing to devsql01 as Sales_new and Billing_new,
# in devsql01's default data and log folders
Invoke-AssuredSqlExport -Database Sales, Billing -SourceHost sqlprod01 -TargetHost devsql01

# A specific point in time (local time), with a chosen name and folders
Invoke-AssuredSqlExport -Database Sales -SourceHost sqlprod01 -TargetHost devsql01 `
    -TargetDatabaseName Sales_audit -PointInTime '2026-12-01 23:30' -TargetDataPath D:\SQLData -TargetLogPath L:\SQLLogs

# Leave the copy in RESTORING state (for availability groups or applying more logs yourself)
Invoke-AssuredSqlExport -Database Sales -SourceHost sqlprod01 -TargetHost devsql02 -Suffix '' -NoRecovery
```

How exports behave:
- All exports are submitted together and run in parallel on the Rubrik cluster; the command waits until every one finishes (or returns straight away with `-NoWait`).
- Physical files are renamed after the target database (for example `Sales.mdf` becomes `Sales_new.mdf`), so a copy never collides with the live database's files in the same folder. Logical file names are unchanged.
- Each database returns a result with `Database`, `Target`, `Status` (`SUCCEEDED`, `FAILED`, `CANCELED` or `TIMEDOUT`) and `Error`.

### Live mount

A live mount runs the database directly from the Rubrik cluster over SMB. It is quick to create but not suited to heavy use; use an export for a lasting copy.

```powershell
New-AssuredSqlLiveMount -Database Sales -SourceHost sqlprod01 -TargetHost devsql01 -MountedDatabaseName Sales_lm
Remove-AssuredSqlLiveMount -MountedDatabaseName Sales_lm
```

### Using the commands in your own scripts and jobs

Commands return result objects rather than stopping the script, so check them and set an exit code:

```powershell
$results = Invoke-AssuredSqlExport -Database Sales -SourceHost sqlprod01 -TargetHost devsql01
if ($results | Where-Object Status -ne 'SUCCEEDED') { exit 1 }
```

## The nightly copy-down

`Start-AssuredCopyDown.ps1` replaces "find last night's backup file and restore it as `_new`":

1. Reads the list of databases to copy from your flag table (or from `-Database`).
2. Exports each one from production to development as `<name>_new`. Never overwrites.
3. Runs the exclusion sweep on the development instance.
4. Exits with 0 if every export succeeded, 1 otherwise.

### Configure it

1. Copy `copydown.config.example.json` to `copydown.config.json` in the same folder and edit it:

   | Setting | Meaning |
   |---|---|
   | `Rubrik.Mode` | `Cdm` or `Rsc` |
   | `Rubrik.RscUrl` | Your RSC address |
   | `Rubrik.CredentialPath` | The file from step 4 |
   | `Rubrik.ClusterUuid`, `Rubrik.ClusterAddress`, `Rubrik.SkipCertificateCheck` | `Cdm` mode only |
   | `DatabaseList.ServerInstance`, `DatabaseList.Database` | Where your flag table lives |
   | `DatabaseList.Query` | A query returning the database names to copy in its first column |
   | `Source.Host`, `Source.Instance` | Production SQL Server, or leave these and set `Source.AvailabilityGroup` |
   | `Target.Host`, `Target.Instance` | Development SQL Server |
   | `Target.DataPath`, `Target.LogPath` | Leave empty to use the target's default folders |
   | `Suffix` | Added to each name, default `_new` |
   | `Exclusions.Enabled`, `Exclusions.Patterns`, `Exclusions.StatePath` | The exclusion sweep (see below) |
   | `LogPath` | Log file |

   In JSON, every backslash in a path is written twice (`C:\\AssuredRubrikSql\\rsc-sa.xml`).

2. Point `DatabaseList.Query` at your existing flag table, for example:

   ```sql
   SELECT DatabaseName FROM dbo.CopyDownDatabases WHERE IsFlagged = 1
   ```

### Run it

```powershell
# Everything flagged
C:\AssuredRubrikSql\Start-AssuredCopyDown.ps1 -ConfigPath C:\AssuredRubrikSql\copydown.config.json

# Ad hoc: just these databases, ignoring the flag table
C:\AssuredRubrikSql\Start-AssuredCopyDown.ps1 -ConfigPath C:\AssuredRubrikSql\copydown.config.json -Database Sales, Billing

# Only the exclusion sweep (after the rename/swap step)
C:\AssuredRubrikSql\Start-AssuredCopyDown.ps1 -ConfigPath C:\AssuredRubrikSql\copydown.config.json -SweepOnly
```

If a `<name>_new` database is still on the development server from a previous run, that database is skipped with an error. Drop or rename it, then run the script again with `-Database <name>`.

## Excluding copy-down databases from backups

**The problem:** the development instance is protected at instance level, so every new database is backed up automatically. That is what you want for real databases, but it also backs up the temporary `_new` and `_old` copies the copy-down creates.

**The approach:** keep the instance-level SLA Domain, and have the scripts set just the copy-down databases to **Don't protect**. In Rubrik, Don't protect on a database overrides the SLA Domain it would inherit from its instance.

### One-time setup

1. Leave the development instance assigned to its SLA Domain in RSC (Inventory > Microsoft SQL Server > Hosts/Instances).
2. Make sure the custom role includes **Manage protection** on that instance (step 1).
3. In `copydown.config.json`, set `Exclusions.Enabled` to `true`. The default patterns are `_new$` and `_old$`: names ending in `_new` or `_old`, any capitalisation. The patterns are regular expressions.

### Every night: after the exports

`Start-AssuredCopyDown.ps1` does this automatically after the exports:

1. Asks Rubrik to refresh the development host, so it sees the new `_new` databases straight away.
2. Sets every database matching a pattern to **Don't protect**, choosing **retain existing snapshots**: any snapshots already taken are kept until their SLA Domain's retention expires them, and no new backups are taken.
3. Records which databases it excluded in the state file (`Exclusions.StatePath`).
4. Writes a log line naming every database it excluded.

### After the rename/swap: run the sweep again

Your swap renames the live database to `_old` and `_new` to the live name. Run the sweep again straight afterwards:

```powershell
C:\AssuredRubrikSql\Start-AssuredCopyDown.ps1 -ConfigPath C:\AssuredRubrikSql\copydown.config.json -SweepOnly
```

You can run that as the last step of your swap job, or as a scheduled job shortly before the development SLA Domain's backup window. On this run:

- The new `_old` databases match a pattern and are set to **Don't protect**. If Rubrik carried the database's history across the rename, its existing snapshots are retained, never deleted.
- **Safety check:** any database the sweep excluded earlier that no longer matches a pattern (for example `Sales_new` renamed to `Sales`) gets **Clear existing assignment**, so it inherits the instance SLA Domain again and the live database stays protected. This covers both possible Rubrik behaviours on a rename: keeping the same database object, or treating it as a new one.

### Rules to keep it working

- **Timing:** the sweep must finish before the development SLA Domain's backup window starts, or that night's backup includes the copies.
- **Only the sweep's own exclusions are reversed.** It clears only assignments it made itself (from the state file). Exclusions people set by hand on other databases are left alone.
- **Don't delete the state file.** If it is lost, the sweep cannot recognise its earlier exclusions. To recover, check the development databases in RSC and clear the assignment on any live database showing Don't protect.
- **Cleaning up `_old` databases** stays with your existing process. When a database is dropped, Rubrik marks it as a relic and its retained snapshots expire on schedule.
- Preview the changes at any time without making them: `Invoke-AssuredSqlExclusionSweep -HostName devsql01 -WhatIf`

## Production: start with copy-only backups

Until Rubrik becomes your main production backup, protect the production databases with **copy-only** backups so your existing native backup chain is not affected. Copy-only is set per selection, so you can choose database by database:

1. In RSC, go to **Inventory** > **Microsoft SQL Server** > **All Databases** (or **Hosts/Instances**).
2. Select the production databases, or their instance.
3. Click **Manage Protection**, choose the SLA Domain, then click **Next**.
4. On **Advanced Settings**, select **Take copy only backups**.
5. Click **Next**, then **Assign**.

When Rubrik becomes the main backup, repeat these steps without copy-only, and switch your native backups to copy-only (or turn them off).

## Availability group seeding

`Invoke-AssuredSqlAgSeed` replaces the "take a full backup and re-seed" step for databases that have to go into an availability group:

```powershell
Invoke-AssuredSqlAgSeed -Database Sales, Billing -AvailabilityGroup DevAG -PrimaryHost devsql01 -SecondaryHost devsql02, devsql03 -Sla Bronze
```

For each database it:

1. Checks the database is on the primary, uses the **FULL** recovery model, and does not already exist on any secondary.
2. Refreshes the primary host in Rubrik, then takes an on-demand **full** backup followed by a **log** backup, so the latest recovery point is as current as possible.
3. Exports it to every secondary under the same name with **NORECOVERY**.
4. Adds it to the AG on the primary (`ALTER AVAILABILITY GROUP ... ADD DATABASE`) and joins it on each secondary (`ALTER DATABASE ... SET HADR AVAILABILITY GROUP`).

Notes:
- Run it straight after the database is created or renamed on the primary.
- If a scheduled log backup runs between step 2 and step 4, joining can fail with a log chain error. Drop the RESTORING copies from the secondaries and run it again, or run it outside the log backup schedule.
- The job account needs the AG permissions in step 3.
- **Test this on development replicas first.** It changes your availability group.

## Scheduling

### SQL Server Agent (recommended)

1. Create a **credential** for the job account (SQL Server Management Studio > Security > Credentials > New), then a **proxy** for the **Operating system (CmdExec)** subsystem using it (SQL Server Agent > Proxies).
2. Create a job with one step:
   - **Type:** Operating system (CmdExec)
   - **Run as:** the proxy
   - **Command:**
     ```
     powershell.exe -NoProfile -ExecutionPolicy Bypass -File "C:\AssuredRubrikSql\Start-AssuredCopyDown.ps1" -ConfigPath "C:\AssuredRubrikSql\copydown.config.json"
     ```
   - **Process exit code of a successful command:** 0
3. Schedule it after production's nightly backup has finished, for example 00:30.
4. For the second sweep, add `-SweepOnly` as a final step of your swap job, or create a second job with the same command plus `-SweepOnly`.

CmdExec steps are preferred over the "PowerShell" job step type, which uses an old built-in PowerShell host.

### Windows Task Scheduler

Create a task that runs as the job account, "whether user is logged on or not", with the action:

- **Program:** `powershell.exe`
- **Arguments:** `-NoProfile -ExecutionPolicy Bypass -File "C:\AssuredRubrikSql\Start-AssuredCopyDown.ps1" -ConfigPath "C:\AssuredRubrikSql\copydown.config.json"`

## Logs and exit codes

- Every command writes timestamped lines to the console and to the log file: `LogPath` from the config, or by default `%ProgramData%\AssuredRubrikSql\logs\AssuredRubrikSql-<date>.log`.
- The log lists each Rubrik job ID, so you can find the same job in RSC under **Monitoring** (Events / Activity).
- `Start-AssuredCopyDown.ps1` exits with **0** when every export succeeded (or nothing was flagged) and **1** when anything failed, so SQL Server Agent or Task Scheduler reports the failure.
- A wait that runs past its timeout (12 hours by default, `-TimeoutMinutes`) is reported as `TIMEDOUT`. The Rubrik job may still be running; check it in RSC.

## Troubleshooting

| Message | Likely cause and fix |
|---|---|
| `Could not read ...rsc-sa.xml as <account>` | The credential file was stored by a different account or on a different machine. Repeat [step 4](#step-4-install-the-files-and-store-the-credentials) as the job account on the job host. |
| `RSC authentication failed` | Wrong client ID or secret, the service account was deleted, or the host cannot reach RSC on 443. |
| `Cluster token exchange through RSC failed` | `Cdm` mode: wrong cluster UUID, or the cluster is not connected to RSC. |
| `Cluster API ... failed` with a connection or certificate error | `Cdm` mode: the host cannot reach the cluster on 443, or the cluster uses a self-signed certificate (add `-SkipCertificateCheck`). |
| `SQL instance ... was not found` / `Database ... was not found` | The name differs from RSC, the host has no RBS, or the role does not include that object. Check the exact names in RSC inventory. |
| `... already exists on ... Exports never overwrite` | Working as designed. Drop or rename the existing copy, then run again for that database. |
| An export ends `FAILED` with a permissions or "not authorized" message | The role is missing a permission on that object. Compare it with [step 1](#step-1-create-the-rsc-custom-role). |
| `Could not read the default data and log paths` | The job account cannot connect to the target SQL Server. Give `-TargetDataPath` and `-TargetLogPath`, or fix the login. |
| `The term 'Invoke-Sqlcmd' is not recognized` | Install the SqlServer module (see [Prerequisites](#prerequisites)). |
| A `_new` or `_old` database was still backed up | The sweep ran after the backup window started, or `Exclusions.Enabled` is off. Check the log for the sweep lines and move the sweep earlier. |

## Testing

`Test-AssuredRubrikSql.ps1` checks the logic that decides what happens to data (file naming, host matching and every exclusion sweep decision) without needing Rubrik or SQL Server:

```powershell
powershell.exe -NoProfile -File C:\AssuredRubrikSql\Test-AssuredRubrikSql.ps1
```

Run it after changing the module. Before relying on the scripts, try each command against development databases, in this order:

1. `Connect-AssuredRubrik` and `Invoke-AssuredSqlExclusionSweep -WhatIf` (read only).
2. `Invoke-AssuredSqlBackup` on a development database.
3. `Invoke-AssuredSqlExport` of a development database to a new name.
4. `Start-AssuredCopyDown.ps1 -Database <one dev database>` with the exclusion sweep enabled, then the rename/swap and `-SweepOnly`, checking the database's protection in RSC after each step.
5. `Invoke-AssuredSqlAgSeed` on development replicas.

## Support

Provided by Assured Data Protection without warranty, as described in the repository [README](../README.md). Contact your Assured team for help adapting it to your environment.
