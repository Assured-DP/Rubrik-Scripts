#Requires -Version 5.1
<#
.SYNOPSIS
    Assured Data Protection helper module for Rubrik-protected Microsoft SQL Server databases.

.DESCRIPTION
    Function-specific commands for on-demand backups, exports, live mounts, availability group
    seeding and copy-down exclusions. Every command works the same way in both connection modes:

        Cdm  Authenticates with an RSC service account, exchanges it for a Rubrik cluster token
             through RSC, then runs SQL operations against the cluster's REST API.
        Rsc  Authenticates with an RSC service account and runs everything through RSC GraphQL.

    Exclusions (Invoke-AssuredSqlExclusionSweep) always go through RSC GraphQL, in both modes,
    because only that API lets the caller choose what happens to existing snapshots.

    See README.md in this folder for setup, permissions and examples.
#>

$ErrorActionPreference = 'Stop'

$script:Connection = $null
$script:LogPath = $null
$script:TerminalStatuses = @('SUCCEEDED', 'FAILED', 'CANCELED')

#region GraphQL documents
$script:GqlHostInstances = @'
query AssuredHostInstances($name: String!) {
  mssqlTopLevelDescendants(first: 50, filter: [{field: NAME, texts: [$name]}]) {
    nodes {
      id
      name
      objectType
      cluster { id }
      ... on PhysicalHost { phInstances: descendantConnection(typeFilter: [MssqlInstance]) { nodes { ... on MssqlInstance { id name } } } }
      ... on MssqlHost { mhInstances: physicalChildConnection(typeFilter: [MssqlInstance]) { nodes { ... on MssqlInstance { id name } } } }
      ... on WindowsCluster { wcInstances: descendantConnection(typeFilter: [MssqlInstance]) { nodes { ... on MssqlInstance { id name } } } }
    }
  }
}
'@

$script:GqlAvailabilityGroup = @'
query AssuredAvailabilityGroup($name: String!) {
  mssqlTopLevelDescendants(first: 50, typeFilter: [MssqlAvailabilityGroup], filter: [{field: NAME_EXACT_MATCH, texts: [$name]}]) {
    nodes { id name objectType cluster { id } }
  }
}
'@

$script:GqlDatabases = @'
query AssuredDatabases($filter: [Filter!], $after: String) {
  mssqlDatabases(first: 200, after: $after, filter: $filter) {
    nodes { id name cdmId isRelic cluster { id } }
    pageInfo { hasNextPage endCursor }
  }
}
'@

$script:GqlJobStatus = @'
query AssuredJobStatus($input: GetMssqlAsyncRequestStatusInput!) {
  mssqlJobStatus(input: $input) { id status progress error { message } }
}
'@

$script:GqlRecoverableRanges = @'
query AssuredRecoverableRanges($input: GetMssqlDbRecoverableRangesInput!) {
  mssqlRecoverableRanges(input: $input) { data { beginTime endTime } }
}
'@

$script:GqlRestoreFiles = @'
query AssuredRestoreFiles($input: MssqlGetRestoreFilesV1Input!) {
  allMssqlDatabaseRestoreFiles(input: $input) { items { logicalName originalName fileType } }
}
'@

$script:GqlSlaDomains = @'
query AssuredSlaDomains($name: String!) {
  slaDomains(filter: [{field: NAME_EXACT_MATCH, text: $name}]) { nodes { id name } }
}
'@

$script:GqlLiveMounts = @'
query AssuredLiveMounts($name: String!) {
  mssqlDatabaseLiveMounts(filters: [{field: MOUNTED_DATABASE_NAME, texts: [$name]}]) {
    nodes { fid mountedDatabaseName cluster { id } }
  }
}
'@

$script:GqlExport = 'mutation AssuredExport($input: ExportMssqlDatabaseInput!) { exportMssqlDatabase(input: $input) { id status } }'
$script:GqlBackup = 'mutation AssuredBackup($input: CreateOnDemandMssqlBackupInput!) { createOnDemandMssqlBackup(input: $input) { id status } }'
$script:GqlLogBackup = 'mutation AssuredLogBackup($input: TakeMssqlLogBackupInput!) { takeMssqlLogBackup(input: $input) { id status } }'
$script:GqlMount = 'mutation AssuredMount($input: CreateMssqlLiveMountInput!) { createMssqlLiveMount(input: $input) { id status } }'
$script:GqlUnmount = 'mutation AssuredUnmount($input: DeleteMssqlLiveMountInput!) { deleteMssqlLiveMount(input: $input) { id status } }'
$script:GqlAssignSla = 'mutation AssuredAssignSla($input: AssignMssqlSlaDomainPropertiesAsyncInput!) { assignMssqlSlaDomainPropertiesAsync(input: $input) { items { objectId pendingSlaDomainName } } }'
$script:GqlRefreshHost = 'mutation AssuredRefreshHost($input: RefreshHostInput!) { refreshHost(input: $input) { output { isRelic } } }'
#endregion

#region Logging and small helpers
function Write-AssuredLog {
    <#
    .SYNOPSIS
        Writes a timestamped line to the console and to the module log file.
    #>
    param(
        [Parameter(Mandatory)][string]$Message,
        [ValidateSet('INFO', 'WARN', 'ERROR')][string]$Level = 'INFO'
    )
    $line = '{0} [{1}] {2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level, $Message
    if ($script:LogPath) { Add-Content -Path $script:LogPath -Value $line }
    Write-Host $line
}

function Get-AssuredErrorText {
    param($ErrorRecord)
    # Invoke-RestMethod puts the API's response body in ErrorDetails, which explains far more than the HTTP status.
    if ($ErrorRecord.ErrorDetails -and $ErrorRecord.ErrorDetails.Message) { return $ErrorRecord.ErrorDetails.Message }
    $ErrorRecord.Exception.Message
}

function ConvertTo-AssuredUtc {
    param($Value)
    # PowerShell 7 parses ISO dates in JSON into DateTime; Windows PowerShell 5.1 leaves them as strings.
    if ($Value -is [datetime]) { return $Value.ToUniversalTime() }
    [datetime]::Parse([string]$Value, [Globalization.CultureInfo]::InvariantCulture,
        [Globalization.DateTimeStyles]::AssumeUniversal -bor [Globalization.DateTimeStyles]::AdjustToUniversal)
}

function Format-AssuredIsoTime {
    param([datetime]$Time)
    $Time.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ss.fffZ', [Globalization.CultureInfo]::InvariantCulture)
}

function Test-AssuredHostMatch {
    param([string]$Name, [string]$Wanted)
    # Rubrik may register a host by FQDN or short name, so either form matches.
    if (-not $Name -or -not $Wanted) { return $false }
    ($Name -ieq $Wanted) -or ($Name.Split('.')[0] -ieq $Wanted.Split('.')[0])
}

function Get-AssuredSqlServerName {
    param([string]$HostName, [string]$Instance)
    if ($Instance -ieq 'MSSQLSERVER') { return $HostName }
    "$HostName\$Instance"
}

function Format-AssuredSqlName {
    param([string]$Name)
    '[' + $Name.Replace(']', ']]') + ']'
}

function Assert-AssuredConnected {
    if (-not $script:Connection) { throw 'Not connected. Run Connect-AssuredRubrik first.' }
}
#endregion

#region Connection and transport
function Connect-AssuredRubrik {
    <#
    .SYNOPSIS
        Authenticates with an RSC service account and stores the session for the other commands.

    .PARAMETER Mode
        Cdm: SQL operations go to the Rubrik cluster's REST API (needs ClusterUuid and ClusterAddress).
        Rsc: SQL operations go through RSC GraphQL.

    .PARAMETER RscUrl
        The RSC address, e.g. https://customer.my.rubrik.com (or just "customer").

    .PARAMETER CredentialPath
        File created with Export-Clixml holding a PSCredential: user name = client ID, password = client secret.
        It can only be read by the Windows account that created it, on the machine where it was created.

    .PARAMETER ClusterUuid
        Rubrik cluster UUID. Required for Cdm mode.

    .PARAMETER ClusterAddress
        Rubrik cluster hostname or IP the job host can reach on 443. Required for Cdm mode.

    .PARAMETER SkipCertificateCheck
        Cdm mode only: accept the cluster's self-signed certificate. On Windows PowerShell 5.1 this
        relaxes certificate checks for the whole PowerShell process, including RSC.

    .PARAMETER LogPath
        Log file. Defaults to %ProgramData%\AssuredRubrikSql\logs\AssuredRubrikSql-<date>.log.

    .EXAMPLE
        Connect-AssuredRubrik -Mode Cdm -RscUrl https://customer.my.rubrik.com -CredentialPath C:\AssuredRubrikSql\rsc-sa.xml -ClusterUuid 11111111-2222-3333-4444-555555555555 -ClusterAddress rubrik01.corp.local -SkipCertificateCheck
    #>
    param(
        [Parameter(Mandatory)][ValidateSet('Cdm', 'Rsc')][string]$Mode,
        [Parameter(Mandatory)][string]$RscUrl,
        [Parameter(Mandatory)][string]$CredentialPath,
        [string]$ClusterUuid,
        [string]$ClusterAddress,
        [switch]$SkipCertificateCheck,
        [string]$LogPath
    )

    if (-not $LogPath) {
        $LogPath = Join-Path $env:ProgramData ("AssuredRubrikSql\logs\AssuredRubrikSql-{0}.log" -f (Get-Date -Format 'yyyyMMdd'))
    }
    New-Item -ItemType Directory -Path (Split-Path $LogPath) -Force | Out-Null
    $script:LogPath = $LogPath

    if ($Mode -eq 'Cdm' -and (-not $ClusterUuid -or -not $ClusterAddress)) {
        throw 'Cdm mode needs -ClusterUuid and -ClusterAddress.'
    }

    if ($RscUrl -notmatch '^https?://') {
        if ($RscUrl -notmatch '\.') { $RscUrl = "$RscUrl.my.rubrik.com" }
        $RscUrl = "https://$RscUrl"
    }
    $RscUrl = $RscUrl.TrimEnd('/')

    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    if ($SkipCertificateCheck -and $PSVersionTable.PSVersion.Major -lt 6) {
        if (-not ('AssuredTrustAllCerts' -as [type])) {
            Add-Type @'
using System.Net; using System.Security.Cryptography.X509Certificates;
public class AssuredTrustAllCerts : ICertificatePolicy {
    public bool CheckValidationResult(ServicePoint s, X509Certificate c, WebRequest r, int e) { return true; }
}
'@
        }
        [Net.ServicePointManager]::CertificatePolicy = New-Object AssuredTrustAllCerts
    }

    try { $credential = Import-Clixml -Path $CredentialPath }
    catch {
        throw "Could not read $CredentialPath as $env:USERDOMAIN\$env:USERNAME. The file can only be read by the account that created it, on the same machine: $_"
    }
    $clientId = $credential.UserName
    $clientSecret = $credential.GetNetworkCredential().Password

    Write-AssuredLog "Connecting to $RscUrl in $Mode mode as service account $clientId"
    try {
        $rscToken = (Invoke-RestMethod -Method Post -Uri "$RscUrl/api/client_token" -ContentType 'application/json' `
                -Body (@{ client_id = $clientId; client_secret = $clientSecret } | ConvertTo-Json)).access_token
    }
    catch { throw "RSC authentication failed: $(Get-AssuredErrorText $_)" }

    $cdmToken = $null
    if ($Mode -eq 'Cdm') {
        try {
            $cdmToken = (Invoke-RestMethod -Method Post -Uri "$RscUrl/api/cdm_client_token" -ContentType 'application/json' `
                    -Body (@{ client_id = $clientId; client_secret = $clientSecret; cluster_uuid = $ClusterUuid } | ConvertTo-Json)).session.token
        }
        catch { throw "Cluster token exchange through RSC failed: $(Get-AssuredErrorText $_)" }
    }

    $script:Connection = [pscustomobject]@{
        Mode                 = $Mode
        RscUrl               = $RscUrl
        RscToken             = $rscToken
        ClusterUuid          = $ClusterUuid
        ClusterAddress       = $ClusterAddress
        CdmToken             = $cdmToken
        SkipCertificateCheck = [bool]$SkipCertificateCheck
    }
    Write-AssuredLog 'Connected'
}

function Invoke-AssuredCdm {
    param([string]$Method = 'GET', [Parameter(Mandatory)][string]$Path, $Body)
    $c = $script:Connection
    $params = @{
        Method      = $Method
        Uri         = "https://$($c.ClusterAddress)$Path"
        Headers     = @{ Authorization = "Bearer $($c.CdmToken)" }
        ContentType = 'application/json'
    }
    if ($null -ne $Body) { $params.Body = $Body | ConvertTo-Json -Depth 10 }
    if ($c.SkipCertificateCheck -and $PSVersionTable.PSVersion.Major -ge 6) { $params.SkipCertificateCheck = $true }
    try { Invoke-RestMethod @params }
    catch { throw "Cluster API $Method $Path failed: $(Get-AssuredErrorText $_)" }
}

function Invoke-AssuredGql {
    param([Parameter(Mandatory)][string]$Query, [hashtable]$Variables = @{})
    $c = $script:Connection
    $body = @{ query = $Query; variables = $Variables } | ConvertTo-Json -Depth 20
    try {
        $response = Invoke-RestMethod -Method Post -Uri "$($c.RscUrl)/api/graphql" -ContentType 'application/json' `
            -Headers @{ Authorization = "Bearer $($c.RscToken)" } -Body $body
    }
    catch { throw "RSC API call failed: $(Get-AssuredErrorText $_)" }
    if ($response.PSObject.Properties['errors'] -and $response.errors) {
        throw "RSC API error: $(($response.errors | ForEach-Object { $_.message }) -join '; ')"
    }
    $response.data
}
#endregion

#region Lookups
function Get-AssuredRscInstance {
    # Returns the RSC instance (id, cluster UUID) plus the host or Windows cluster above it.
    param([Parameter(Mandatory)][string]$HostName, [string]$Instance = 'MSSQLSERVER')
    $nodes = (Invoke-AssuredGql $script:GqlHostInstances @{ name = $HostName.Split('.')[0] }).mssqlTopLevelDescendants.nodes
    foreach ($node in $nodes) {
        if (-not (Test-AssuredHostMatch $node.name $HostName)) { continue }
        $instances = foreach ($key in 'phInstances', 'mhInstances', 'wcInstances') {
            if ($node.PSObject.Properties[$key]) { $node.$key.nodes }
        }
        $match = $instances | Where-Object { $_.PSObject.Properties['name'] -and $_.name -ieq $Instance } | Select-Object -First 1
        if ($match) {
            return [pscustomobject]@{ Id = $match.id; ClusterUuid = $node.cluster.id; HostId = $node.id; HostType = $node.objectType }
        }
    }
    throw "SQL instance '$Instance' on host '$HostName' was not found in RSC. Check the names match what RSC shows."
}

function Get-AssuredRscAvailabilityGroup {
    param([Parameter(Mandatory)][string]$Name)
    $node = (Invoke-AssuredGql $script:GqlAvailabilityGroup @{ name = $Name }).mssqlTopLevelDescendants.nodes | Select-Object -First 1
    if (-not $node) { throw "Availability group '$Name' was not found in RSC." }
    [pscustomobject]@{ Id = $node.id; ClusterUuid = $node.cluster.id }
}

function Get-AssuredRscDatabases {
    # Lists live (non-relic) databases below an instance or availability group, optionally by exact name.
    param([Parameter(Mandatory)][string]$AncestorId, [string]$Name)
    $filter = @(
        @{ field = 'ANCESTOR_ID'; texts = @($AncestorId) },
        @{ field = 'IS_RELIC'; texts = @('false') }
    )
    if ($Name) { $filter += @{ field = 'NAME_EXACT_MATCH'; texts = @($Name) } }
    $after = $null
    do {
        $page = (Invoke-AssuredGql $script:GqlDatabases @{ filter = $filter; after = $after }).mssqlDatabases
        $page.nodes
        $after = $page.pageInfo.endCursor
    } while ($page.pageInfo.hasNextPage)
}

function Get-AssuredCdmInstance {
    param([Parameter(Mandatory)][string]$HostName, [string]$Instance = 'MSSQLSERVER')
    $match = (Invoke-AssuredCdm -Path '/api/v1/mssql/instance').data | Where-Object {
        $_.name -ieq $Instance -and (Test-AssuredHostMatch $_.rootProperties.rootName $HostName)
    } | Select-Object -First 1
    if (-not $match) { throw "SQL instance '$Instance' on host '$HostName' was not found on the Rubrik cluster." }
    [pscustomobject]@{ Id = $match.id; HostId = $match.rootProperties.rootId }
}

function Resolve-AssuredDatabase {
    # Finds one live database by name on a host/instance or availability group.
    # Returns the id this connection mode uses for SQL operations, plus the cluster UUID.
    param(
        [Parameter(Mandatory)][string]$Name,
        [string]$HostName,
        [string]$Instance = 'MSSQLSERVER',
        [string]$AvailabilityGroup
    )
    if (-not $AvailabilityGroup -and -not $HostName) { throw 'Give a host (and instance) or an availability group.' }
    $where = if ($AvailabilityGroup) { "availability group '$AvailabilityGroup'" } else { "'$(Get-AssuredSqlServerName $HostName $Instance)'" }

    if ($script:Connection.Mode -eq 'Cdm') {
        $match = (Invoke-AssuredCdm -Path "/api/v1/mssql/db?name=$([uri]::EscapeDataString($Name))&is_relic=false").data | Where-Object {
            $_.name -ieq $Name -and -not $_.isRelic -and -not $_.isLiveMount -and $(
                if ($AvailabilityGroup) { $_.rootProperties.rootType -eq 'MssqlAvailabilityGroup' -and $_.rootProperties.rootName -ieq $AvailabilityGroup }
                else { $_.instanceName -ieq $Instance -and (Test-AssuredHostMatch $_.rootProperties.rootName $HostName) }
            )
        } | Select-Object -First 1
        if (-not $match) { throw "Database '$Name' was not found on $where." }
        return [pscustomobject]@{ Name = $match.name; Id = $match.id; ClusterUuid = $script:Connection.ClusterUuid }
    }

    $container = if ($AvailabilityGroup) { Get-AssuredRscAvailabilityGroup $AvailabilityGroup } else { Get-AssuredRscInstance $HostName $Instance }
    $match = Get-AssuredRscDatabases -AncestorId $container.Id -Name $Name | Select-Object -First 1
    if (-not $match) { throw "Database '$Name' was not found on $where." }
    [pscustomobject]@{ Name = $match.name; Id = $match.id; ClusterUuid = $match.cluster.id }
}

function Resolve-AssuredTargetInstance {
    param([Parameter(Mandatory)][string]$HostName, [string]$Instance = 'MSSQLSERVER')
    if ($script:Connection.Mode -eq 'Cdm') { return (Get-AssuredCdmInstance $HostName $Instance).Id }
    (Get-AssuredRscInstance $HostName $Instance).Id
}

function Get-AssuredSlaId {
    param([Parameter(Mandatory)][string]$Name)
    if ($script:Connection.Mode -eq 'Cdm') {
        $sla = (Invoke-AssuredCdm -Path "/api/v2/sla_domain?name=$([uri]::EscapeDataString($Name))").data | Where-Object { $_.name -ieq $Name } | Select-Object -First 1
    }
    else {
        $sla = (Invoke-AssuredGql $script:GqlSlaDomains @{ name = $Name }).slaDomains.nodes | Select-Object -First 1
    }
    if (-not $sla) { throw "SLA Domain '$Name' was not found." }
    $sla.id
}

function Get-AssuredLatestRecoveryPoint {
    param([Parameter(Mandatory)]$Database)
    if ($script:Connection.Mode -eq 'Cdm') {
        $ranges = (Invoke-AssuredCdm -Path "/api/v1/mssql/db/$($Database.Id)/recoverable_range").data
    }
    else {
        $ranges = (Invoke-AssuredGql $script:GqlRecoverableRanges @{ input = @{ id = $Database.Id } }).mssqlRecoverableRanges.data
    }
    $ends = @($ranges | Where-Object { $_.endTime } | ForEach-Object { ConvertTo-AssuredUtc $_.endTime })
    if (-not $ends) { throw "Database '$($Database.Name)' has no recoverable range in Rubrik yet." }
    ($ends | Sort-Object -Descending)[0]
}

function Get-AssuredRestoreFiles {
    param([Parameter(Mandatory)]$Database, [Parameter(Mandatory)][datetime]$RecoveryPoint)
    $time = Format-AssuredIsoTime $RecoveryPoint
    if ($script:Connection.Mode -eq 'Cdm') {
        return Invoke-AssuredCdm -Path "/api/internal/mssql/db/$($Database.Id)/restore_files?time=$([uri]::EscapeDataString($time))"
    }
    (Invoke-AssuredGql $script:GqlRestoreFiles @{ input = @{ id = $Database.Id; time = $time } }).allMssqlDatabaseRestoreFiles.items
}

function Get-AssuredExportFilePaths {
    <#
    Maps each source file to the target folder and gives it a name based on the target database,
    so an export such as Sales -> Sales_new never collides with the live Sales files in the same folder.
    #>
    param(
        [Parameter(Mandatory)]$Files,
        [Parameter(Mandatory)][string]$SourceDatabase,
        [Parameter(Mandatory)][string]$TargetDatabase,
        [Parameter(Mandatory)][string]$DataPath,
        [Parameter(Mandatory)][string]$LogPath
    )
    foreach ($file in $Files) {
        $type = if ($file.PSObject.Properties['fileType']) { [string]$file.fileType } else { '' }
        $isLog = $type -match 'log' -or $file.originalName -match '\.ldf$'
        $newName = if ($file.originalName.StartsWith($SourceDatabase, [StringComparison]::OrdinalIgnoreCase)) {
            $TargetDatabase + $file.originalName.Substring($SourceDatabase.Length)
        }
        else { "${TargetDatabase}_$($file.originalName)" }
        @{
            logicalName = $file.logicalName
            exportPath  = $(if ($isLog) { $LogPath } else { $DataPath })
            newFilename = $newName
        }
    }
}

function Update-AssuredHost {
    # Best effort: asks Rubrik to rediscover a host's databases now rather than at its next scheduled refresh.
    param([Parameter(Mandatory)][string]$HostName, [string]$Instance = 'MSSQLSERVER')
    try {
        $rscInstance = Get-AssuredRscInstance $HostName $Instance
        if ($rscInstance.HostType -ne 'PhysicalHost') {
            Write-AssuredLog "Host refresh skipped for $HostName (object type $($rscInstance.HostType)); Rubrik will pick up changes at its next scheduled refresh" 'WARN'
            return
        }
        Invoke-AssuredGql $script:GqlRefreshHost @{ input = @{ id = $rscInstance.HostId } } | Out-Null
        Write-AssuredLog "Refreshed host $HostName in Rubrik"
    }
    catch { Write-AssuredLog "Host refresh for $HostName failed, continuing: $_" 'WARN' }
}
#endregion

#region Jobs
function Wait-AssuredRequest {
    <#
    Polls Rubrik jobs until every one finishes. Each input is a result from New-AssuredResult;
    its Status becomes SUCCEEDED, FAILED, CANCELED or TIMEDOUT and Error holds Rubrik's message.
    #>
    param(
        [Parameter(Mandatory)][object[]]$Request,
        [int]$PollSeconds = 30,
        [int]$TimeoutMinutes = 720
    )
    $pending = [Collections.ArrayList]@($Request)
    $deadline = (Get-Date).AddMinutes($TimeoutMinutes)
    while ($pending.Count -gt 0) {
        if ((Get-Date) -gt $deadline) {
            foreach ($r in $pending) {
                Write-AssuredLog "$($r.Label): still running after $TimeoutMinutes minutes, giving up waiting (request $($r.Id))" 'ERROR'
                $r.Status = 'TIMEDOUT'
                $r.Error = 'Timed out waiting for Rubrik; the job may still be running there'
            }
            break
        }
        Start-Sleep -Seconds $PollSeconds
        foreach ($r in @($pending)) {
            try {
                $status = if ($script:Connection.Mode -eq 'Cdm') {
                    Invoke-AssuredCdm -Path "/api/v1/mssql/request/$($r.Id)"
                }
                else {
                    (Invoke-AssuredGql $script:GqlJobStatus @{ input = @{ id = $r.Id; clusterUuid = $r.ClusterUuid } }).mssqlJobStatus
                }
            }
            catch {
                Write-AssuredLog "$($r.Label): could not read job status, will retry: $_" 'WARN'
                continue
            }
            if ($script:TerminalStatuses -notcontains $status.status) { continue }
            $message = if ($status.PSObject.Properties['error'] -and $status.error) { $status.error.message } else { $null }
            $level = if ($status.status -eq 'SUCCEEDED') { 'INFO' } else { 'ERROR' }
            Write-AssuredLog "$($r.Label): $($status.status)$(if ($message) { " - $message" })" $level
            $r.Status = $status.status
            $r.Error = $message
            $pending.Remove($r)
        }
    }
}

function New-AssuredResult {
    param([string]$Database, [string]$Target, [string]$Status, [string]$RequestId, [string]$ClusterUuid, [string]$Message)
    [pscustomobject]@{
        Database    = $Database
        Target      = $Target
        Status      = $Status
        Id          = $RequestId
        ClusterUuid = $ClusterUuid
        Label       = "$Database -> $Target"
        Error       = $Message
    }
}

function Complete-AssuredRequests {
    # Waits for submitted jobs (unless NoWait) and returns one result per database, in input order.
    param([object[]]$Results, [switch]$NoWait, [int]$TimeoutMinutes)
    $submitted = @($Results | Where-Object { $_.Status -eq 'SUBMITTED' })
    if (-not $NoWait -and $submitted) {
        Write-AssuredLog "Waiting for $($submitted.Count) Rubrik job(s)"
        Wait-AssuredRequest -Request $submitted -TimeoutMinutes $TimeoutMinutes
    }
    $Results
}
#endregion

#region SQL Server
function Invoke-AssuredSqlQuery {
    <#
    .SYNOPSIS
        Runs a T-SQL query with Invoke-Sqlcmd (SqlServer module) and returns the rows.
    #>
    param(
        [Parameter(Mandatory)][string]$ServerInstance,
        [Parameter(Mandatory)][string]$Query,
        [string]$Database = 'master'
    )
    $params = @{ ServerInstance = $ServerInstance; Database = $Database; Query = $Query; QueryTimeout = 600; ErrorAction = 'Stop' }
    # SqlServer module v22+ encrypts by default and rejects the self-signed certificates most SQL Servers use.
    if ((Get-Command Invoke-Sqlcmd).Parameters.ContainsKey('TrustServerCertificate')) { $params.TrustServerCertificate = $true }
    Invoke-Sqlcmd @params
}

function Get-AssuredSqlDefaultPaths {
    param([Parameter(Mandatory)][string]$ServerInstance)
    $row = Invoke-AssuredSqlQuery -ServerInstance $ServerInstance -Query "SELECT CAST(SERVERPROPERTY('InstanceDefaultDataPath') AS nvarchar(260)) AS DataPath, CAST(SERVERPROPERTY('InstanceDefaultLogPath') AS nvarchar(260)) AS LogPath"
    if ($row.DataPath -is [DBNull] -or $row.LogPath -is [DBNull]) {
        throw "Could not read the default data and log paths from $ServerInstance. Pass -TargetDataPath and -TargetLogPath."
    }
    [pscustomobject]@{ DataPath = $row.DataPath; LogPath = $row.LogPath }
}

function Test-AssuredSqlDatabaseExists {
    param([Parameter(Mandatory)][string]$ServerInstance, [Parameter(Mandatory)][string]$Name)
    $escaped = $Name.Replace("'", "''")
    $row = Invoke-AssuredSqlQuery -ServerInstance $ServerInstance -Query "SELECT DB_ID(N'$escaped') AS Id"
    -not ($row.Id -is [DBNull])
}
#endregion

#region Public commands
function Invoke-AssuredSqlBackup {
    <#
    .SYNOPSIS
        Takes an on-demand full or log backup of one or more databases.

    .PARAMETER Database
        Database names.

    .PARAMETER HostName
        SQL host (or Windows failover cluster name) as Rubrik shows it. Use with -Instance.

    .PARAMETER Instance
        SQL instance name. Default MSSQLSERVER.

    .PARAMETER AvailabilityGroup
        Availability group name, instead of -HostName/-Instance, for AG databases.

    .PARAMETER Sla
        SLA Domain name that sets the retention of an on-demand full backup. Without it, Rubrik uses
        the database's own SLA Domain.

    .PARAMETER ForceFull
        Take a full backup rather than an incremental-forever snapshot.

    .PARAMETER Log
        Take a transaction log backup instead of a full backup.

    .PARAMETER NoWait
        Return as soon as the jobs are submitted.

    .EXAMPLE
        Invoke-AssuredSqlBackup -Database Sales, Billing -HostName sqlprod01 -Sla Gold
    #>
    param(
        [Parameter(Mandatory)][string[]]$Database,
        [string]$HostName,
        [string]$Instance = 'MSSQLSERVER',
        [string]$AvailabilityGroup,
        [string]$Sla,
        [switch]$ForceFull,
        [switch]$Log,
        [switch]$NoWait,
        [int]$TimeoutMinutes = 720
    )
    Assert-AssuredConnected
    $slaId = if ($Sla -and -not $Log) { Get-AssuredSlaId $Sla } else { $null }
    $kind = if ($Log) { 'log backup' } else { 'backup' }

    $results = foreach ($name in $Database) {
        try {
            $db = Resolve-AssuredDatabase -Name $name -HostName $HostName -Instance $Instance -AvailabilityGroup $AvailabilityGroup
            if ($script:Connection.Mode -eq 'Cdm') {
                $request = if ($Log) {
                    Invoke-AssuredCdm -Method Post -Path "/api/v1/mssql/db/$($db.Id)/log_backup"
                }
                else {
                    $body = @{ forceFullSnapshot = [bool]$ForceFull }
                    if ($slaId) { $body.slaId = $slaId }
                    Invoke-AssuredCdm -Method Post -Path "/api/v1/mssql/db/$($db.Id)/snapshot" -Body $body
                }
            }
            else {
                $request = if ($Log) {
                    (Invoke-AssuredGql $script:GqlLogBackup @{ input = @{ id = $db.Id } }).takeMssqlLogBackup
                }
                else {
                    $config = @{ forceFullSnapshot = [bool]$ForceFull }
                    if ($slaId) { $config.baseOnDemandSnapshotConfig = @{ slaId = $slaId } }
                    (Invoke-AssuredGql $script:GqlBackup @{ input = @{ id = $db.Id; config = $config } }).createOnDemandMssqlBackup
                }
            }
            Write-AssuredLog "Submitted $kind of $name (request $($request.id))"
            New-AssuredResult $name $kind 'SUBMITTED' $request.id $db.ClusterUuid
        }
        catch {
            Write-AssuredLog "Could not start $kind of ${name}: $_" 'ERROR'
            New-AssuredResult $name $kind 'FAILED' $null $null "$_"
        }
    }
    Complete-AssuredRequests -Results @($results) -NoWait:$NoWait -TimeoutMinutes $TimeoutMinutes
}

function Invoke-AssuredSqlExport {
    <#
    .SYNOPSIS
        Exports (restores to a new copy) one or more databases to a target SQL instance. Never overwrites.

    .DESCRIPTION
        For each database: checks the target name does not already exist on the target instance,
        finds the recovery point, maps every file to the target folders with names based on the
        target database, then submits the export. Jobs run in parallel on the Rubrik cluster and the
        command waits for all of them unless -NoWait is given.

        Overwrite is never requested. If the target database already exists it is skipped with an
        error and the other databases carry on.

    .PARAMETER Database
        Source database names.

    .PARAMETER SourceHost
        Source SQL host (or Windows failover cluster name) as Rubrik shows it. Use with -SourceInstance.

    .PARAMETER SourceInstance
        Source SQL instance. Default MSSQLSERVER.

    .PARAMETER SourceAvailabilityGroup
        Source availability group, instead of -SourceHost/-SourceInstance, for AG databases.

    .PARAMETER TargetHost
        Target SQL host as Rubrik shows it. The Rubrik agent (RBS) must be installed there.

    .PARAMETER TargetInstance
        Target SQL instance. Default MSSQLSERVER.

    .PARAMETER Suffix
        Appended to each source name to make the target name. Default _new.

    .PARAMETER TargetDatabaseName
        Exact target name. Only with a single -Database; overrides -Suffix.

    .PARAMETER PointInTime
        Recover to this time instead of the latest recovery point. Local time unless it carries a UTC kind.

    .PARAMETER TargetDataPath
        Folder for data files. Defaults to the target instance's default data folder.

    .PARAMETER TargetLogPath
        Folder for log files. Defaults to the target instance's default log folder.

    .PARAMETER NoRecovery
        Leave the exported database in RESTORING state (for availability group seeding or further log restores).

    .PARAMETER MaxDataStreams
        Parallel data streams per export. Rubrik's default is used when omitted.

    .PARAMETER NoWait
        Return as soon as the jobs are submitted.

    .EXAMPLE
        Invoke-AssuredSqlExport -Database Sales, Billing -SourceHost sqlprod01 -TargetHost devsql01

        Exports the latest recovery point of Sales and Billing to devsql01 as Sales_new and Billing_new.
    #>
    param(
        [Parameter(Mandatory)][string[]]$Database,
        [string]$SourceHost,
        [string]$SourceInstance = 'MSSQLSERVER',
        [string]$SourceAvailabilityGroup,
        [Parameter(Mandatory)][string]$TargetHost,
        [string]$TargetInstance = 'MSSQLSERVER',
        [string]$Suffix = '_new',
        [string]$TargetDatabaseName,
        [datetime]$PointInTime,
        [string]$TargetDataPath,
        [string]$TargetLogPath,
        [switch]$NoRecovery,
        [int]$MaxDataStreams,
        [switch]$NoWait,
        [int]$TimeoutMinutes = 720
    )
    Assert-AssuredConnected
    if ($TargetDatabaseName -and $Database.Count -gt 1) { throw '-TargetDatabaseName can only be used with a single -Database.' }

    $sqlTarget = Get-AssuredSqlServerName $TargetHost $TargetInstance
    if (-not $TargetDataPath -or -not $TargetLogPath) {
        $defaults = Get-AssuredSqlDefaultPaths $sqlTarget
        if (-not $TargetDataPath) { $TargetDataPath = $defaults.DataPath }
        if (-not $TargetLogPath) { $TargetLogPath = $defaults.LogPath }
    }
    $targetInstanceId = Resolve-AssuredTargetInstance $TargetHost $TargetInstance
    Write-AssuredLog "Exporting $($Database.Count) database(s) to $sqlTarget (data: $TargetDataPath, log: $TargetLogPath$(if ($NoRecovery) { ', NORECOVERY' }))"

    $results = foreach ($name in $Database) {
        $targetName = if ($TargetDatabaseName) { $TargetDatabaseName } else { "$name$Suffix" }
        try {
            if (Test-AssuredSqlDatabaseExists $sqlTarget $targetName) {
                throw "'$targetName' already exists on $sqlTarget. Exports never overwrite; drop or rename it first."
            }
            $db = Resolve-AssuredDatabase -Name $name -HostName $SourceHost -Instance $SourceInstance -AvailabilityGroup $SourceAvailabilityGroup
            $recoveryPoint = if ($PSBoundParameters.ContainsKey('PointInTime')) { $PointInTime.ToUniversalTime() } else { Get-AssuredLatestRecoveryPoint $db }
            $files = Get-AssuredRestoreFiles $db $recoveryPoint
            $filePaths = @(Get-AssuredExportFilePaths -Files $files -SourceDatabase $db.Name -TargetDatabase $targetName -DataPath $TargetDataPath -LogPath $TargetLogPath)

            $config = @{
                targetInstanceId   = $targetInstanceId
                targetDatabaseName = $targetName
                targetFilePaths    = $filePaths
                finishRecovery     = -not $NoRecovery
                allowOverwrite     = $false # deliberately fixed: this module never overwrites a database
            }
            if ($MaxDataStreams) { $config.maxDataStreams = $MaxDataStreams }

            if ($script:Connection.Mode -eq 'Cdm') {
                $epoch = [datetime]::new(1970, 1, 1, 0, 0, 0, [DateTimeKind]::Utc)
                $config.recoveryPoint = @{ timestampMs = [long]($recoveryPoint - $epoch).TotalMilliseconds }
                $request = Invoke-AssuredCdm -Method Post -Path "/api/v1/mssql/db/$($db.Id)/export" -Body $config
            }
            else {
                $config.recoveryPoint = @{ date = Format-AssuredIsoTime $recoveryPoint }
                $request = (Invoke-AssuredGql $script:GqlExport @{ input = @{ id = $db.Id; config = $config } }).exportMssqlDatabase
            }
            Write-AssuredLog "Submitted export $name -> $targetName at $(Format-AssuredIsoTime $recoveryPoint) (request $($request.id))"
            New-AssuredResult $name $targetName 'SUBMITTED' $request.id $db.ClusterUuid
        }
        catch {
            Write-AssuredLog "Export $name -> $targetName not started: $_" 'ERROR'
            New-AssuredResult $name $targetName 'FAILED' $null $null "$_"
        }
    }
    Complete-AssuredRequests -Results @($results) -NoWait:$NoWait -TimeoutMinutes $TimeoutMinutes
}

function New-AssuredSqlLiveMount {
    <#
    .SYNOPSIS
        Live mounts a database from a Rubrik snapshot onto a target instance (runs over SMB from the cluster).

    .EXAMPLE
        New-AssuredSqlLiveMount -Database Sales -SourceHost sqlprod01 -TargetHost devsql01 -MountedDatabaseName Sales_lm
    #>
    param(
        [Parameter(Mandatory)][string]$Database,
        [string]$SourceHost,
        [string]$SourceInstance = 'MSSQLSERVER',
        [string]$SourceAvailabilityGroup,
        [Parameter(Mandatory)][string]$TargetHost,
        [string]$TargetInstance = 'MSSQLSERVER',
        [Parameter(Mandatory)][string]$MountedDatabaseName,
        [datetime]$PointInTime,
        [switch]$NoWait,
        [int]$TimeoutMinutes = 120
    )
    Assert-AssuredConnected
    try {
        if (Test-AssuredSqlDatabaseExists (Get-AssuredSqlServerName $TargetHost $TargetInstance) $MountedDatabaseName) {
            throw "'$MountedDatabaseName' already exists on the target instance."
        }
        $db = Resolve-AssuredDatabase -Name $Database -HostName $SourceHost -Instance $SourceInstance -AvailabilityGroup $SourceAvailabilityGroup
        $targetInstanceId = Resolve-AssuredTargetInstance $TargetHost $TargetInstance
        $recoveryPoint = if ($PSBoundParameters.ContainsKey('PointInTime')) { $PointInTime.ToUniversalTime() } else { Get-AssuredLatestRecoveryPoint $db }
        if ($script:Connection.Mode -eq 'Cdm') {
            $epoch = [datetime]::new(1970, 1, 1, 0, 0, 0, [DateTimeKind]::Utc)
            $body = @{
                recoveryPoint       = @{ timestampMs = [long]($recoveryPoint - $epoch).TotalMilliseconds }
                targetInstanceId    = $targetInstanceId
                mountedDatabaseName = $MountedDatabaseName
            }
            $request = Invoke-AssuredCdm -Method Post -Path "/api/v1/mssql/db/$($db.Id)/mount" -Body $body
        }
        else {
            $config = @{ recoveryPoint = @{ date = Format-AssuredIsoTime $recoveryPoint }; targetInstanceId = $targetInstanceId; mountedDatabaseName = $MountedDatabaseName }
            $request = (Invoke-AssuredGql $script:GqlMount @{ input = @{ id = $db.Id; config = $config } }).createMssqlLiveMount
        }
        Write-AssuredLog "Submitted live mount $Database -> $MountedDatabaseName (request $($request.id))"
        $result = New-AssuredResult $Database $MountedDatabaseName 'SUBMITTED' $request.id $db.ClusterUuid
    }
    catch {
        Write-AssuredLog "Live mount $Database -> $MountedDatabaseName not started: $_" 'ERROR'
        $result = New-AssuredResult $Database $MountedDatabaseName 'FAILED' $null $null "$_"
    }
    Complete-AssuredRequests -Results @($result) -NoWait:$NoWait -TimeoutMinutes $TimeoutMinutes
}

function Remove-AssuredSqlLiveMount {
    <#
    .SYNOPSIS
        Unmounts a Rubrik live-mounted database by its mounted name.

    .EXAMPLE
        Remove-AssuredSqlLiveMount -MountedDatabaseName Sales_lm
    #>
    param(
        [Parameter(Mandatory)][string]$MountedDatabaseName,
        [switch]$NoWait,
        [int]$TimeoutMinutes = 60
    )
    Assert-AssuredConnected
    try {
        if ($script:Connection.Mode -eq 'Cdm') {
            $mount = (Invoke-AssuredCdm -Path "/api/v1/mssql/db/mount?mounted_database_name=$([uri]::EscapeDataString($MountedDatabaseName))").data |
                Where-Object { $_.mountedDatabaseName -ieq $MountedDatabaseName } | Select-Object -First 1
            if (-not $mount) { throw "No live mount named '$MountedDatabaseName' was found." }
            $request = Invoke-AssuredCdm -Method Delete -Path "/api/v1/mssql/db/mount/$($mount.id)"
            $clusterUuid = $script:Connection.ClusterUuid
        }
        else {
            $mount = (Invoke-AssuredGql $script:GqlLiveMounts @{ name = $MountedDatabaseName }).mssqlDatabaseLiveMounts.nodes |
                Where-Object { $_.mountedDatabaseName -ieq $MountedDatabaseName } | Select-Object -First 1
            if (-not $mount) { throw "No live mount named '$MountedDatabaseName' was found." }
            $request = (Invoke-AssuredGql $script:GqlUnmount @{ input = @{ id = $mount.fid; force = $false } }).deleteMssqlLiveMount
            $clusterUuid = $mount.cluster.id
        }
        Write-AssuredLog "Submitted unmount of $MountedDatabaseName (request $($request.id))"
        $result = New-AssuredResult $MountedDatabaseName 'unmount' 'SUBMITTED' $request.id $clusterUuid
    }
    catch {
        Write-AssuredLog "Unmount of $MountedDatabaseName not started: $_" 'ERROR'
        $result = New-AssuredResult $MountedDatabaseName 'unmount' 'FAILED' $null $null "$_"
    }
    Complete-AssuredRequests -Results @($result) -NoWait:$NoWait -TimeoutMinutes $TimeoutMinutes
}

function Invoke-AssuredSqlAgSeed {
    <#
    .SYNOPSIS
        Seeds databases into an availability group from Rubrik backups and joins them to the AG.

    .DESCRIPTION
        For each database on the primary replica:
          1. Checks it uses the FULL recovery model and is not already on any secondary.
          2. Takes an on-demand full backup, then a log backup, so the latest recovery point is current.
          3. Exports it to every secondary with NORECOVERY, under the same name.
          4. Adds it to the AG on the primary and joins it on each secondary.

        Run it straight after the database is created or renamed on the primary. If a scheduled
        log backup runs between steps 2 and 4, the join can fail with a log chain error; run it again.

    .EXAMPLE
        Invoke-AssuredSqlAgSeed -Database Sales -AvailabilityGroup DevAG -PrimaryHost devsql01 -SecondaryHost devsql02 -Sla Bronze
    #>
    param(
        [Parameter(Mandatory)][string[]]$Database,
        [Parameter(Mandatory)][string]$AvailabilityGroup,
        [Parameter(Mandatory)][string]$PrimaryHost,
        [string]$PrimaryInstance = 'MSSQLSERVER',
        [Parameter(Mandatory)][string[]]$SecondaryHost,
        [string]$SecondaryInstance = 'MSSQLSERVER',
        [string]$Sla,
        [int]$TimeoutMinutes = 720
    )
    Assert-AssuredConnected
    $sqlPrimary = Get-AssuredSqlServerName $PrimaryHost $PrimaryInstance
    $ag = Format-AssuredSqlName $AvailabilityGroup

    $ready = foreach ($name in $Database) {
        $row = Invoke-AssuredSqlQuery -ServerInstance $sqlPrimary -Query "SELECT recovery_model_desc AS Model FROM sys.databases WHERE name = N'$($name.Replace("'", "''"))'"
        if (-not $row) { Write-AssuredLog "AG seed ${name}: not found on $sqlPrimary, skipped" 'ERROR'; continue }
        if ($row.Model -ne 'FULL') { Write-AssuredLog "AG seed ${name}: recovery model is $($row.Model), must be FULL, skipped" 'ERROR'; continue }
        $onSecondary = $SecondaryHost | Where-Object { Test-AssuredSqlDatabaseExists (Get-AssuredSqlServerName $_ $SecondaryInstance) $name }
        if ($onSecondary) { Write-AssuredLog "AG seed ${name}: already exists on $($onSecondary -join ', '), skipped" 'ERROR'; continue }
        $name
    }
    if (-not $ready) { throw 'No databases are ready to seed.' }

    Update-AssuredHost $PrimaryHost $PrimaryInstance
    $backupArgs = @{ HostName = $PrimaryHost; Instance = $PrimaryInstance; TimeoutMinutes = $TimeoutMinutes }
    $full = Invoke-AssuredSqlBackup @backupArgs -Database $ready -Sla $Sla -ForceFull
    $ready = @($full | Where-Object Status -eq 'SUCCEEDED' | ForEach-Object Database)
    if ($ready) { $logs = Invoke-AssuredSqlBackup @backupArgs -Database $ready -Log; $ready = @($logs | Where-Object Status -eq 'SUCCEEDED' | ForEach-Object Database) }

    foreach ($secondary in $SecondaryHost) {
        if (-not $ready) { break }
        $exports = Invoke-AssuredSqlExport -Database $ready -SourceHost $PrimaryHost -SourceInstance $PrimaryInstance `
            -TargetHost $secondary -TargetInstance $SecondaryInstance -Suffix '' -NoRecovery -TimeoutMinutes $TimeoutMinutes
        $ready = @($exports | Where-Object Status -eq 'SUCCEEDED' | ForEach-Object Database)
    }

    foreach ($name in $Database) {
        if ($ready -notcontains $name) {
            [pscustomobject]@{ Database = $name; Status = 'FAILED'; Error = 'Not seeded; see the log for the failing step' }
            continue
        }
        try {
            $db = Format-AssuredSqlName $name
            Invoke-AssuredSqlQuery -ServerInstance $sqlPrimary -Query "ALTER AVAILABILITY GROUP $ag ADD DATABASE $db;" | Out-Null
            foreach ($secondary in $SecondaryHost) {
                Invoke-AssuredSqlQuery -ServerInstance (Get-AssuredSqlServerName $secondary $SecondaryInstance) -Query "ALTER DATABASE $db SET HADR AVAILABILITY GROUP = $ag;" | Out-Null
            }
            Write-AssuredLog "AG seed ${name}: joined $AvailabilityGroup on all replicas"
            [pscustomobject]@{ Database = $name; Status = 'SUCCEEDED'; Error = $null }
        }
        catch {
            Write-AssuredLog "AG seed ${name}: join failed: $_" 'ERROR'
            [pscustomobject]@{ Database = $name; Status = 'FAILED'; Error = "$_" }
        }
    }
}

function Get-AssuredSweepPlan {
    <#
    Decides what the exclusion sweep changes. Pure logic, no API calls.
      Exclude: matches a pattern and the sweep has not excluded it yet -> set Don't protect.
      Restore: the sweep excluded it earlier but it no longer matches (for example renamed back to
               a live name) -> clear the assignment so it inherits the instance SLA again.
      Forget:  the sweep excluded it earlier but it no longer exists (dropped) -> remove from state.
    #>
    param([object[]]$Databases, [object[]]$State, [string[]]$Pattern)
    $stateIds = @($State | ForEach-Object { $_.Id })
    $liveIds = @($Databases | ForEach-Object { $_.id })
    $exclude = @(); $restore = @(); $keep = @()
    foreach ($db in $Databases) {
        $matched = @($Pattern | Where-Object { $db.name -match $_ }).Count -gt 0
        $known = $stateIds -contains $db.id
        if ($matched -and -not $known) { $exclude += $db }
        elseif (-not $matched -and $known) { $restore += $db }
        elseif ($matched -and $known) { $keep += $db }
    }
    [pscustomobject]@{
        Exclude = $exclude
        Restore = $restore
        Keep    = $keep
        Forget  = @($State | Where-Object { $liveIds -notcontains $_.Id })
    }
}

function Invoke-AssuredSqlExclusionSweep {
    <#
    .SYNOPSIS
        Sets copy-down databases (by default *_new and *_old) on an instance to Don't protect.

    .DESCRIPTION
        Keeps the instance's SLA Domain in place, so new databases are protected automatically,
        while excluding the temporary copies made by the copy-down:

          - Databases matching -Pattern are set to Don't protect, keeping existing snapshots until
            they expire under their SLA Domain (Rubrik's "retain snapshots" option).
          - A database this sweep excluded earlier that no longer matches (for example renamed to a
            live name) gets "Clear existing assignment", so it inherits the instance SLA again.
          - Which databases the sweep excluded is kept in -StatePath. The sweep only ever clears
            assignments it set itself, so a database someone set to Don't protect by hand under a
            name that doesn't match -Pattern is never put back under the SLA.

        Always uses RSC, in both connection modes. Needs MANAGE_PROTECTION on the instance.

    .PARAMETER Pattern
        Regular expressions matched against database names, case-insensitive. Default '_new$', '_old$'.

    .PARAMETER StatePath
        JSON file recording which databases the sweep excluded. Default %ProgramData%\AssuredRubrikSql\exclusion-state.json.

    .PARAMETER WhatIf
        Log the changes without making them.

    .EXAMPLE
        Invoke-AssuredSqlExclusionSweep -HostName devsql01
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)][string]$HostName,
        [string]$Instance = 'MSSQLSERVER',
        [string[]]$Pattern = @('_new$', '_old$'),
        [string]$StatePath = (Join-Path $env:ProgramData 'AssuredRubrikSql\exclusion-state.json')
    )
    Assert-AssuredConnected
    $where = Get-AssuredSqlServerName $HostName $Instance
    if (-not $WhatIfPreference) { Update-AssuredHost $HostName $Instance }
    $rscInstance = Get-AssuredRscInstance $HostName $Instance
    $databases = @(Get-AssuredRscDatabases -AncestorId $rscInstance.Id)
    # The extra ForEach-Object unwraps the array, which Windows PowerShell 5.1's ConvertFrom-Json returns as one object.
    $state = @(if (Test-Path $StatePath) { (Get-Content $StatePath -Raw | ConvertFrom-Json) | ForEach-Object { $_ } })
    $plan = Get-AssuredSweepPlan -Databases $databases -State $state -Pattern $Pattern

    Write-AssuredLog ("Exclusion sweep on {0}: {1} database(s), {2} to exclude, {3} to restore, {4} already excluded" -f `
            $where, $databases.Count, $plan.Exclude.Count, $plan.Restore.Count, $plan.Keep.Count)

    $retain = 'EXISTING_SNAPSHOT_RETENTION_RETAIN_SNAPSHOTS'
    if ($plan.Exclude -and $PSCmdlet.ShouldProcess(($plan.Exclude.name -join ', '), "Set Don't protect")) {
        $assign = @{
            userNote   = 'Assured copy-down exclusion sweep'
            updateInfo = @{
                ids                       = @($plan.Exclude.id)
                existingSnapshotRetention = $retain
                mssqlSlaPatchProperties   = @{ configuredSlaDomainId = 'UNPROTECTED'; mssqlSlaRelatedProperties = @{ hostLogRetention = -1 } }
            }
        }
        Invoke-AssuredGql $script:GqlAssignSla @{ input = $assign } | Out-Null
        Write-AssuredLog "Set Don't protect (existing snapshots retained): $($plan.Exclude.name -join ', ')"
        $state += @($plan.Exclude | ForEach-Object { [pscustomobject]@{ Id = $_.id; Name = $_.name; ExcludedOn = (Get-Date).ToString('s') } })
    }
    if ($plan.Restore -and $PSCmdlet.ShouldProcess(($plan.Restore.name -join ', '), 'Clear existing assignment')) {
        $assign = @{
            userNote   = 'Assured copy-down exclusion sweep'
            updateInfo = @{
                ids                             = @($plan.Restore.id)
                shouldApplyToExistingSnapshots  = $false
                shouldApplyToNonPolicySnapshots = $false
                mssqlSlaPatchProperties         = @{ configuredSlaDomainId = 'INHERIT'; mssqlSlaRelatedProperties = @{ hostLogRetention = -1 } }
            }
        }
        Invoke-AssuredGql $script:GqlAssignSla @{ input = $assign } | Out-Null
        Write-AssuredLog "Cleared assignment, now inheriting the instance SLA: $($plan.Restore.name -join ', ')"
        $restoredIds = @($plan.Restore.id)
        $state = @($state | Where-Object { $restoredIds -notcontains $_.Id })
    }
    if ($plan.Forget) {
        Write-AssuredLog "No longer on the instance, removed from sweep state: $($plan.Forget.Name -join ', ')"
        $forgetIds = @($plan.Forget.Id)
        $state = @($state | Where-Object { $forgetIds -notcontains $_.Id })
    }

    if (-not $WhatIfPreference) {
        New-Item -ItemType Directory -Path (Split-Path $StatePath) -Force | Out-Null
        ConvertTo-Json -InputObject @($state) -Depth 3 | Set-Content -Path $StatePath -Encoding UTF8
    }
    $plan
}
#endregion

Export-ModuleMember -Function Connect-AssuredRubrik, Invoke-AssuredSqlBackup, Invoke-AssuredSqlExport, New-AssuredSqlLiveMount,
Remove-AssuredSqlLiveMount, Invoke-AssuredSqlAgSeed, Invoke-AssuredSqlExclusionSweep, Invoke-AssuredSqlQuery, Write-AssuredLog
