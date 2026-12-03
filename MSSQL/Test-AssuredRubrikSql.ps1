#Requires -Version 5.1
<#
.SYNOPSIS
    Offline self-test for AssuredRubrikSql.psm1. Needs no Rubrik or SQL Server access.

.DESCRIPTION
    Checks the pieces of logic that decide what happens to data: how export files are named,
    how host names match, and what the exclusion sweep changes. Run it after editing the module:

        powershell.exe -NoProfile -File .\Test-AssuredRubrikSql.ps1

    Exit code 0 when every check passes.
#>
$ErrorActionPreference = 'Stop'
$module = Import-Module (Join-Path $PSScriptRoot 'AssuredRubrikSql.psm1') -Force -PassThru
$failures = 0

function Check([string]$Name, [scriptblock]$Test) {
    try {
        if (& $Test) { Write-Host "PASS  $Name" }
        else { Write-Host "FAIL  $Name"; $script:failures++ }
    }
    catch { Write-Host "FAIL  $Name ($_)"; $script:failures++ }
}

# Private functions are reached through the module's scope.
$paths = & $module {
    $files = @(
        [pscustomobject]@{ logicalName = 'Sales'; originalName = 'Sales.mdf'; fileType = 'MSSQL_DATABASE_FILE_TYPE_DATA' },
        [pscustomobject]@{ logicalName = 'Sales_log'; originalName = 'Sales_log.ldf'; fileType = 'MSSQL_DATABASE_FILE_TYPE_LOG' },
        [pscustomobject]@{ logicalName = 'Archive'; originalName = 'archive2.ndf' }
    )
    Get-AssuredExportFilePaths -Files $files -SourceDatabase 'Sales' -TargetDatabase 'Sales_new' -DataPath 'D:\Data' -LogPath 'L:\Log'
}
Check 'data file renamed after target database' { $paths[0].newFilename -eq 'Sales_new.mdf' -and $paths[0].exportPath -eq 'D:\Data' }
Check 'log file renamed and sent to log folder' { $paths[1].newFilename -eq 'Sales_new_log.ldf' -and $paths[1].exportPath -eq 'L:\Log' }
Check 'unrelated file name gets target prefix' { $paths[2].newFilename -eq 'Sales_new_archive2.ndf' -and $paths[2].exportPath -eq 'D:\Data' }
Check 'logical names unchanged' { ($paths | ForEach-Object { $_.logicalName }) -join ',' -eq 'Sales,Sales_log,Archive' }

Check 'host matches FQDN against short name' { & $module { Test-AssuredHostMatch 'devsql01.corp.local' 'DEVSQL01' } }
Check 'different hosts do not match' { -not (& $module { Test-AssuredHostMatch 'devsql01' 'devsql02' }) }
Check 'default instance uses host name only' { (& $module { Get-AssuredSqlServerName 'devsql01' 'MSSQLSERVER' }) -eq 'devsql01' }
Check 'named instance uses host\instance' { (& $module { Get-AssuredSqlServerName 'devsql01' 'DEV' }) -eq 'devsql01\DEV' }
Check 'SQL names are bracket-escaped' { (& $module { Format-AssuredSqlName 'odd]name' }) -eq '[odd]]name]' }
Check 'ISO time is UTC with milliseconds' {
    (& $module { Format-AssuredIsoTime ([datetime]::new(2026, 1, 2, 3, 4, 5, 6, [DateTimeKind]::Utc)) }) -eq '2026-01-02T03:04:05.006Z'
}
Check 'string time parsed as UTC' {
    $t = & $module { ConvertTo-AssuredUtc '2026-01-02T03:04:05.000Z' }
    $t.Kind -eq 'Utc' -and $t.Hour -eq 3
}

$plan = & $module {
    $databases = @(
        [pscustomobject]@{ id = 'a'; name = 'Sales_new' },   # new copy-down copy: exclude
        [pscustomobject]@{ id = 'b'; name = 'Sales' },       # renamed from Sales_new by the swap: restore
        [pscustomobject]@{ id = 'c'; name = 'Billing_old' }, # excluded on an earlier run: keep
        [pscustomobject]@{ id = 'd'; name = 'Billing' },     # never touched by the sweep: leave alone
        [pscustomobject]@{ id = 'e'; name = 'HR_OLD' }       # pattern match is case-insensitive: exclude
    )
    $state = @(
        [pscustomobject]@{ Id = 'b'; Name = 'Sales_new' },
        [pscustomobject]@{ Id = 'c'; Name = 'Billing_old' },
        [pscustomobject]@{ Id = 'z'; Name = 'Dropped_old' }  # no longer on the instance: forget
    )
    Get-AssuredSweepPlan -Databases $databases -State $state -Pattern @('_new$', '_old$')
}
Check 'sweep excludes new matches' { ($plan.Exclude | ForEach-Object { $_.id }) -join ',' -eq 'a,e' }
Check 'sweep restores its own exclusions that no longer match' { ($plan.Restore | ForEach-Object { $_.id }) -join ',' -eq 'b' }
Check 'sweep keeps existing exclusions' { ($plan.Keep | ForEach-Object { $_.id }) -join ',' -eq 'c' }
Check 'sweep forgets dropped databases' { ($plan.Forget | ForEach-Object { $_.Id }) -join ',' -eq 'z' }
Check 'sweep never touches databases it did not exclude' {
    $all = @($plan.Exclude) + @($plan.Restore) + @($plan.Keep)
    -not ($all | Where-Object { $_.id -eq 'd' })
}
$empty = & $module { Get-AssuredSweepPlan -Databases @() -State @() -Pattern @('_new$') }
Check 'sweep with nothing to do' { -not $empty.Exclude -and -not $empty.Restore -and -not $empty.Forget }

if ($failures) { Write-Host "$failures check(s) failed"; exit 1 }
Write-Host 'All checks passed'
exit 0
