#Requires -Version 5.1
<#
.SYNOPSIS
    Nightly copy-down: exports flagged databases from production to a development instance as <name>_new,
    then excludes the copy-down databases from the development instance's SLA Domain.

.DESCRIPTION
    1. Connects to Rubrik with the settings in the config file.
    2. Gets the list of databases to copy, from the -Database parameter or the config's DatabaseList query.
    3. Exports each one from the source to the target with the configured suffix. Never overwrites.
    4. Runs the exclusion sweep on the target instance (if enabled in the config).

    Exit code 0 when every export succeeded (or nothing was flagged), 1 otherwise, so a SQL Agent
    job step or scheduled task reports the failure.

.PARAMETER ConfigPath
    JSON config file. Start from copydown.config.example.json.

.PARAMETER Database
    Copy only these databases, ignoring the DatabaseList query. For ad hoc runs.

.PARAMETER SweepOnly
    Skip the exports and only run the exclusion sweep. Use after the rename/swap step.

.EXAMPLE
    .\Start-AssuredCopyDown.ps1 -ConfigPath C:\AssuredRubrikSql\copydown.config.json

.EXAMPLE
    .\Start-AssuredCopyDown.ps1 -ConfigPath C:\AssuredRubrikSql\copydown.config.json -Database Sales

.EXAMPLE
    .\Start-AssuredCopyDown.ps1 -ConfigPath C:\AssuredRubrikSql\copydown.config.json -SweepOnly
#>
param(
    [Parameter(Mandatory)][string]$ConfigPath,
    [string[]]$Database,
    [switch]$SweepOnly
)

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'AssuredRubrikSql.psm1') -Force

try {
    $config = Get-Content -Path $ConfigPath -Raw | ConvertFrom-Json
    $rubrik = $config.Rubrik
    $connect = @{ Mode = $rubrik.Mode; RscUrl = $rubrik.RscUrl; CredentialPath = $rubrik.CredentialPath }
    if ($rubrik.Mode -eq 'Cdm') {
        $connect.ClusterUuid = $rubrik.ClusterUuid
        $connect.ClusterAddress = $rubrik.ClusterAddress
        $connect.SkipCertificateCheck = [bool]$rubrik.SkipCertificateCheck
    }
    if ($config.LogPath) { $connect.LogPath = $config.LogPath }
    Connect-AssuredRubrik @connect

    $failed = 0
    if (-not $SweepOnly) {
        if (-not $Database) {
            $list = $config.DatabaseList
            $rows = Invoke-AssuredSqlQuery -ServerInstance $list.ServerInstance -Database $list.Database -Query $list.Query
            $Database = @($rows | ForEach-Object { [string]$_.ItemArray[0] } | Where-Object { $_ })
        }
        if (-not $Database) {
            Write-AssuredLog 'No databases flagged for copy-down, nothing to export'
        }
        else {
            Write-AssuredLog "Copy-down of $($Database.Count) database(s): $($Database -join ', ')"
            $export = @{
                Database       = $Database
                TargetHost     = $config.Target.Host
                TargetInstance = $config.Target.Instance
                Suffix         = $(if ($null -ne $config.Suffix) { $config.Suffix } else { '_new' })
            }
            if ($config.Source.AvailabilityGroup) { $export.SourceAvailabilityGroup = $config.Source.AvailabilityGroup }
            else { $export.SourceHost = $config.Source.Host; $export.SourceInstance = $config.Source.Instance }
            if ($config.Target.DataPath) { $export.TargetDataPath = $config.Target.DataPath }
            if ($config.Target.LogPath) { $export.TargetLogPath = $config.Target.LogPath }

            $results = Invoke-AssuredSqlExport @export
            $failed = @($results | Where-Object { $_.Status -ne 'SUCCEEDED' }).Count
            foreach ($r in $results) {
                Write-AssuredLog ("  {0,-10} {1} -> {2}{3}" -f $r.Status, $r.Database, $r.Target, $(if ($r.Error) { " ($($r.Error))" }))
            }
        }
    }

    if ($config.Exclusions.Enabled) {
        $sweep = @{ HostName = $config.Target.Host; Instance = $config.Target.Instance }
        if ($config.Exclusions.Patterns) { $sweep.Pattern = @($config.Exclusions.Patterns) }
        if ($config.Exclusions.StatePath) { $sweep.StatePath = $config.Exclusions.StatePath }
        Invoke-AssuredSqlExclusionSweep @sweep | Out-Null
    }

    if ($failed) {
        Write-AssuredLog "Copy-down finished with $failed failed export(s)" 'ERROR'
        exit 1
    }
    Write-AssuredLog 'Copy-down finished'
    exit 0
}
catch {
    Write-AssuredLog "Copy-down stopped: $_" 'ERROR'
    exit 1
}
