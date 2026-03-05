<#
.SYNOPSIS
    Performs a comprehensive Active Directory health check and generates an HTML report.

.DESCRIPTION
    Get-ADHealthCheck.ps1 audits the health of an Active Directory environment by checking:
      - Domain controller connectivity (ICMP and LDAP)
      - AD replication status across all domain controllers
      - SYSVOL and NETLOGON share availability
      - FSMO role holder assignments
      - Stale (inactive) computer accounts
      - Stale (inactive) user accounts
      - DNS A-record registration for domain controllers

    Results are compiled into a self-contained HTML report with CSS styling that can be
    emailed or archived. Designed for use in scheduled tasks or as an on-demand diagnostic.

.PARAMETER DomainName
    The FQDN of the Active Directory domain to check. Defaults to the current domain.

.PARAMETER StaleThresholdDays
    Number of days of inactivity after which an account is considered stale. Default: 90.

.PARAMETER OutputPath
    Full path for the HTML report file. Defaults to ADHealthCheck-<timestamp>.html in the
    current directory.

.PARAMETER IncludeDisabledAccounts
    If specified, disabled accounts are included in the stale account results. By default
    only enabled accounts are reported.

.PARAMETER Credential
    Optional PSCredential object for authenticating to the domain. If omitted the current
    user context is used.

.EXAMPLE
    .\Get-ADHealthCheck.ps1
    Runs the health check against the current domain with default settings.

.EXAMPLE
    .\Get-ADHealthCheck.ps1 -DomainName "corp.contoso.com" -StaleThresholdDays 60 -OutputPath "C:\Reports\ADHealth.html"
    Runs the health check against corp.contoso.com, flags accounts inactive for 60+ days,
    and saves the report to the specified path.

.EXAMPLE
    $cred = Get-Credential
    .\Get-ADHealthCheck.ps1 -Credential $cred
    Runs the health check using alternate credentials.

.NOTES
    Author  : NH Company — The Automation Vault
    Version : 1.0.0
    Requires: ActiveDirectory PowerShell module, RSAT tools
    License : Free for internal use. Visit https://automationvault.com for premium toolkits.

.LINK
    https://automationvault.com
#>

#Requires -Version 5.1
#Requires -Modules ActiveDirectory

[CmdletBinding()]
param(
    [Parameter(Position = 0)]
    [ValidateNotNullOrEmpty()]
    [string]$DomainName,

    [Parameter()]
    [ValidateRange(1, 3650)]
    [int]$StaleThresholdDays = 90,

    [Parameter()]
    [ValidateNotNullOrEmpty()]
    [string]$OutputPath,

    [Parameter()]
    [switch]$IncludeDisabledAccounts,

    [Parameter()]
    [System.Management.Automation.PSCredential]
    [System.Management.Automation.Credential()]
    $Credential = [System.Management.Automation.PSCredential]::Empty
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

#region ── Helper Functions ──────────────────────────────────────────────────────

function Write-StatusMessage {
    <#
    .SYNOPSIS
        Writes a timestamped verbose message.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Message
    )
    Write-Verbose "[$(Get-Date -Format 'HH:mm:ss')] $Message"
}

function Get-ADParam {
    <#
    .SYNOPSIS
        Builds a splatting hashtable for AD cmdlets, conditionally including -Server and -Credential.
    #>
    [CmdletBinding()]
    param()

    $params = @{}
    if ($script:DomainName)  { $params['Server']     = $script:DomainName }
    if ($script:Credential -and $script:Credential -ne [System.Management.Automation.PSCredential]::Empty) {
        $params['Credential'] = $script:Credential
    }
    return $params
}

function Test-PortConnectivity {
    <#
    .SYNOPSIS
        Tests TCP connectivity to a host on a given port with a timeout.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$ComputerName,

        [Parameter(Mandatory)]
        [int]$Port,

        [Parameter()]
        [int]$TimeoutMs = 3000
    )

    try {
        $tcp = New-Object System.Net.Sockets.TcpClient
        $connect = $tcp.BeginConnect($ComputerName, $Port, $null, $null)
        $waited = $connect.AsyncWaitHandle.WaitOne($TimeoutMs, $false)
        if ($waited -and $tcp.Connected) {
            $tcp.EndConnect($connect)
            $tcp.Close()
            return $true
        }
        $tcp.Close()
        return $false
    }
    catch {
        return $false
    }
}

#endregion

#region ── Resolve Defaults ──────────────────────────────────────────────────────

Write-StatusMessage 'Resolving parameters and environment...'

if (-not $DomainName) {
    try {
        $DomainName = (Get-ADDomain @(Get-ADParam)).DNSRoot
        Write-StatusMessage "Auto-detected domain: $DomainName"
    }
    catch {
        throw "Unable to detect the current AD domain. Specify -DomainName explicitly. Error: $_"
    }
}

if (-not $OutputPath) {
    $timestamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    $OutputPath = Join-Path -Path $PWD -ChildPath "ADHealthCheck-$timestamp.html"
}

$staleDate = (Get-Date).AddDays(-$StaleThresholdDays)
$reportData = [ordered]@{}
$adParams = Get-ADParam

Write-StatusMessage "Domain          : $DomainName"
Write-StatusMessage "Stale threshold : $StaleThresholdDays days (before $($staleDate.ToString('yyyy-MM-dd')))"
Write-StatusMessage "Output          : $OutputPath"

#endregion

#region ── 1. Domain Controller Discovery ────────────────────────────────────────

Write-StatusMessage 'Discovering domain controllers...'

try {
    $domainControllers = Get-ADDomainController -Filter * @adParams |
        Sort-Object Name |
        Select-Object Name, IPv4Address, Site, OperatingSystem, IsGlobalCatalog, IsReadOnly
    Write-StatusMessage "Found $($domainControllers.Count) domain controller(s)."
}
catch {
    throw "Failed to enumerate domain controllers: $_"
}

#endregion

#region ── 2. DC Connectivity ────────────────────────────────────────────────────

Write-StatusMessage 'Testing domain controller connectivity...'

$connectivityResults = foreach ($dc in $domainControllers) {
    $pingOk  = Test-Connection -ComputerName $dc.Name -Count 1 -Quiet -ErrorAction SilentlyContinue
    $ldapOk  = Test-PortConnectivity -ComputerName $dc.Name -Port 389
    $ldapsOk = Test-PortConnectivity -ComputerName $dc.Name -Port 636
    $dnsOk   = Test-PortConnectivity -ComputerName $dc.Name -Port 53

    [PSCustomObject]@{
        DomainController = $dc.Name
        IPAddress        = $dc.IPv4Address
        Site             = $dc.Site
        Ping             = if ($pingOk)  { 'OK' } else { 'FAIL' }
        LDAP_389         = if ($ldapOk)  { 'OK' } else { 'FAIL' }
        LDAPS_636        = if ($ldapsOk) { 'OK' } else { 'FAIL' }
        DNS_53           = if ($dnsOk)   { 'OK' } else { 'FAIL' }
    }
}

$reportData['DC Connectivity'] = $connectivityResults

#endregion

#region ── 3. AD Replication Status ──────────────────────────────────────────────

Write-StatusMessage 'Checking AD replication status...'

$replicationResults = @()

foreach ($dc in $domainControllers) {
    try {
        $replStatus = Get-ADReplicationPartnerMetadata -Target $dc.Name -Scope Server @adParams -ErrorAction SilentlyContinue

        foreach ($partner in $replStatus) {
            $replicationResults += [PSCustomObject]@{
                SourceDC           = $dc.Name
                PartnerDC          = ($partner.Partner -split ',')[1] -replace 'CN=', ''
                Partition          = ($partner.Partition -split ',')[0] -replace 'DC=', ''
                LastReplication    = if ($partner.LastReplicationSuccess) { $partner.LastReplicationSuccess.ToString('yyyy-MM-dd HH:mm:ss') } else { 'Never' }
                LastResult         = $partner.LastReplicationResult
                ConsecutiveFailures = $partner.ConsecutiveReplicationFailures
                Status             = if ($partner.LastReplicationResult -eq 0 -and $partner.ConsecutiveReplicationFailures -eq 0) { 'Healthy' } else { 'ERROR' }
            }
        }
    }
    catch {
        $replicationResults += [PSCustomObject]@{
            SourceDC            = $dc.Name
            PartnerDC           = 'N/A'
            Partition           = 'N/A'
            LastReplication     = 'N/A'
            LastResult          = 'Query Failed'
            ConsecutiveFailures = 'N/A'
            Status              = 'UNKNOWN'
        }
        Write-StatusMessage "WARNING: Could not query replication on $($dc.Name): $_"
    }
}

$reportData['AD Replication'] = $replicationResults

#endregion

#region ── 4. SYSVOL & NETLOGON Shares ───────────────────────────────────────────

Write-StatusMessage 'Checking SYSVOL and NETLOGON share availability...'

$shareResults = foreach ($dc in $domainControllers) {
    $sysvolPath   = "\\$($dc.Name)\SYSVOL"
    $netlogonPath = "\\$($dc.Name)\NETLOGON"

    $sysvolOk   = Test-Path -Path $sysvolPath   -ErrorAction SilentlyContinue
    $netlogonOk = Test-Path -Path $netlogonPath  -ErrorAction SilentlyContinue

    [PSCustomObject]@{
        DomainController = $dc.Name
        SYSVOL           = if ($sysvolOk)   { 'Accessible' } else { 'NOT ACCESSIBLE' }
        NETLOGON         = if ($netlogonOk) { 'Accessible' } else { 'NOT ACCESSIBLE' }
    }
}

$reportData['SYSVOL & NETLOGON'] = $shareResults

#endregion

#region ── 5. FSMO Role Holders ──────────────────────────────────────────────────

Write-StatusMessage 'Retrieving FSMO role holders...'

try {
    $adDomain = Get-ADDomain @adParams
    $adForest = Get-ADForest @adParams

    $fsmoResults = @(
        [PSCustomObject]@{ Role = 'Schema Master';          Holder = $adForest.SchemaMaster;          Scope = 'Forest' }
        [PSCustomObject]@{ Role = 'Domain Naming Master';   Holder = $adForest.DomainNamingMaster;    Scope = 'Forest' }
        [PSCustomObject]@{ Role = 'PDC Emulator';           Holder = $adDomain.PDCEmulator;           Scope = 'Domain' }
        [PSCustomObject]@{ Role = 'RID Master';             Holder = $adDomain.RIDMaster;             Scope = 'Domain' }
        [PSCustomObject]@{ Role = 'Infrastructure Master';  Holder = $adDomain.InfrastructureMaster;  Scope = 'Domain' }
    )
}
catch {
    $fsmoResults = @([PSCustomObject]@{ Role = 'Error'; Holder = $_.Exception.Message; Scope = 'N/A' })
    Write-StatusMessage "WARNING: Could not retrieve FSMO roles: $_"
}

$reportData['FSMO Role Holders'] = $fsmoResults

#endregion

#region ── 6. Stale Computer Accounts ────────────────────────────────────────────

Write-StatusMessage "Finding computer accounts inactive for $StaleThresholdDays+ days..."

try {
    $computerFilter = if ($IncludeDisabledAccounts) {
        { LastLogonDate -lt $staleDate }
    }
    else {
        { LastLogonDate -lt $staleDate -and Enabled -eq $true }
    }

    $staleComputers = Get-ADComputer -Filter $computerFilter -Properties LastLogonDate, OperatingSystem, Description, DistinguishedName, WhenCreated @adParams |
        Sort-Object LastLogonDate |
        Select-Object @(
            'Name'
            @{ Name = 'LastLogon';      Expression = { if ($_.LastLogonDate) { $_.LastLogonDate.ToString('yyyy-MM-dd') } else { 'Never' } } }
            'OperatingSystem'
            @{ Name = 'DaysSinceLogon'; Expression = { if ($_.LastLogonDate) { [math]::Round(((Get-Date) - $_.LastLogonDate).TotalDays) } else { 'N/A' } } }
            'Description'
            @{ Name = 'OU';             Expression = { ($_.DistinguishedName -split ',', 2)[1] } }
        )

    Write-StatusMessage "Found $($staleComputers.Count) stale computer account(s)."
}
catch {
    $staleComputers = @()
    Write-StatusMessage "WARNING: Could not query stale computers: $_"
}

$reportData['Stale Computers'] = $staleComputers

#endregion

#region ── 7. Stale User Accounts ────────────────────────────────────────────────

Write-StatusMessage "Finding user accounts inactive for $StaleThresholdDays+ days..."

try {
    $userFilter = if ($IncludeDisabledAccounts) {
        { LastLogonDate -lt $staleDate }
    }
    else {
        { LastLogonDate -lt $staleDate -and Enabled -eq $true }
    }

    $staleUsers = Get-ADUser -Filter $userFilter -Properties LastLogonDate, Title, Department, Manager, DistinguishedName, WhenCreated @adParams |
        Sort-Object LastLogonDate |
        Select-Object @(
            'Name'
            'SamAccountName'
            @{ Name = 'LastLogon';      Expression = { if ($_.LastLogonDate) { $_.LastLogonDate.ToString('yyyy-MM-dd') } else { 'Never' } } }
            @{ Name = 'DaysSinceLogon'; Expression = { if ($_.LastLogonDate) { [math]::Round(((Get-Date) - $_.LastLogonDate).TotalDays) } else { 'N/A' } } }
            'Title'
            'Department'
            @{ Name = 'OU';             Expression = { ($_.DistinguishedName -split ',', 2)[1] } }
        )

    Write-StatusMessage "Found $($staleUsers.Count) stale user account(s)."
}
catch {
    $staleUsers = @()
    Write-StatusMessage "WARNING: Could not query stale users: $_"
}

$reportData['Stale Users'] = $staleUsers

#endregion

#region ── 8. DNS Records for Domain Controllers ─────────────────────────────────

Write-StatusMessage 'Verifying DNS A-records for domain controllers...'

$dnsResults = foreach ($dc in $domainControllers) {
    try {
        $resolved = [System.Net.Dns]::GetHostAddresses($dc.Name) |
            Where-Object { $_.AddressFamily -eq 'InterNetwork' } |
            Select-Object -First 1

        $dnsMatch = ($resolved.IPAddressToString -eq $dc.IPv4Address)

        [PSCustomObject]@{
            DomainController = $dc.Name
            ExpectedIP       = $dc.IPv4Address
            ResolvedIP       = $resolved.IPAddressToString
            Match            = if ($dnsMatch) { 'OK' } else { 'MISMATCH' }
        }
    }
    catch {
        [PSCustomObject]@{
            DomainController = $dc.Name
            ExpectedIP       = $dc.IPv4Address
            ResolvedIP       = 'Resolution Failed'
            Match            = 'FAIL'
        }
    }
}

$reportData['DNS Verification'] = $dnsResults

#endregion

#region ── Build HTML Report ─────────────────────────────────────────────────────

Write-StatusMessage 'Building HTML report...'

$reportDate = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'

function ConvertTo-HtmlTable {
    <#
    .SYNOPSIS
        Converts an array of objects to a styled HTML table with conditional cell highlighting.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [array]$Data,

        [Parameter()]
        [string]$EmptyMessage = 'No data found.'
    )

    if ($Data.Count -eq 0) {
        return "<p class='no-data'>$EmptyMessage</p>"
    }

    $properties = $Data[0].PSObject.Properties.Name
    $sb = [System.Text.StringBuilder]::new()
    [void]$sb.AppendLine('<table>')
    [void]$sb.AppendLine('<thead><tr>')
    foreach ($prop in $properties) {
        [void]$sb.AppendLine("  <th>$prop</th>")
    }
    [void]$sb.AppendLine('</tr></thead>')
    [void]$sb.AppendLine('<tbody>')

    foreach ($row in $Data) {
        [void]$sb.AppendLine('<tr>')
        foreach ($prop in $properties) {
            $val = $row.$prop
            $class = ''
            switch -Regex ($val) {
                '^(OK|Healthy|Accessible)$' { $class = ' class="status-ok"' }
                '^(FAIL|ERROR|NOT ACCESSIBLE|MISMATCH)$' { $class = ' class="status-fail"' }
                '^(UNKNOWN|Warning)$' { $class = ' class="status-warn"' }
            }
            [void]$sb.AppendLine("  <td$class>$val</td>")
        }
        [void]$sb.AppendLine('</tr>')
    }

    [void]$sb.AppendLine('</tbody>')
    [void]$sb.AppendLine('</table>')
    return $sb.ToString()
}

# Count issues for the summary banner
$totalIssues = 0
$totalIssues += ($connectivityResults | Where-Object { $_.Ping -eq 'FAIL' -or $_.LDAP_389 -eq 'FAIL' }).Count
$totalIssues += ($replicationResults | Where-Object { $_.Status -ne 'Healthy' }).Count
$totalIssues += ($shareResults | Where-Object { $_.SYSVOL -eq 'NOT ACCESSIBLE' -or $_.NETLOGON -eq 'NOT ACCESSIBLE' }).Count
$totalIssues += ($dnsResults | Where-Object { $_.Match -ne 'OK' }).Count

$summaryClass = if ($totalIssues -eq 0) { 'summary-healthy' } else { 'summary-issues' }
$summaryText  = if ($totalIssues -eq 0) { 'All infrastructure checks passed.' } else { "$totalIssues infrastructure issue(s) detected — review details below." }

$html = @"
<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="UTF-8" />
<meta name="viewport" content="width=device-width, initial-scale=1" />
<title>AD Health Check — $DomainName — $reportDate</title>
<style>
    :root {
        --bg:       #0f1117;
        --surface:  #1a1d27;
        --border:   #2a2d3a;
        --text:     #e1e4ed;
        --muted:    #8b8fa3;
        --accent:   #6c8cff;
        --ok:       #34d399;
        --warn:     #fbbf24;
        --fail:     #f87171;
    }
    * { margin: 0; padding: 0; box-sizing: border-box; }
    body {
        font-family: 'Segoe UI', -apple-system, BlinkMacSystemFont, sans-serif;
        background: var(--bg);
        color: var(--text);
        line-height: 1.6;
        padding: 2rem;
    }
    .container { max-width: 1200px; margin: 0 auto; }
    header {
        text-align: center;
        margin-bottom: 2rem;
        padding-bottom: 1.5rem;
        border-bottom: 1px solid var(--border);
    }
    header h1 { font-size: 1.8rem; font-weight: 600; color: var(--accent); }
    header p  { color: var(--muted); margin-top: 0.3rem; font-size: 0.95rem; }

    .summary {
        padding: 1rem 1.5rem;
        border-radius: 8px;
        margin-bottom: 2rem;
        font-weight: 600;
        font-size: 1.05rem;
    }
    .summary-healthy { background: rgba(52,211,153,0.12); border: 1px solid var(--ok); color: var(--ok); }
    .summary-issues  { background: rgba(248,113,113,0.12); border: 1px solid var(--fail); color: var(--fail); }

    .stats {
        display: grid;
        grid-template-columns: repeat(auto-fit, minmax(160px, 1fr));
        gap: 1rem;
        margin-bottom: 2rem;
    }
    .stat-card {
        background: var(--surface);
        border: 1px solid var(--border);
        border-radius: 8px;
        padding: 1rem 1.2rem;
        text-align: center;
    }
    .stat-card .value { font-size: 2rem; font-weight: 700; color: var(--accent); }
    .stat-card .label { font-size: 0.85rem; color: var(--muted); margin-top: 0.2rem; }

    section { margin-bottom: 2.5rem; }
    section h2 {
        font-size: 1.25rem;
        font-weight: 600;
        margin-bottom: 1rem;
        padding-bottom: 0.5rem;
        border-bottom: 1px solid var(--border);
    }

    table {
        width: 100%;
        border-collapse: collapse;
        background: var(--surface);
        border-radius: 8px;
        overflow: hidden;
        font-size: 0.9rem;
    }
    thead { background: rgba(108,140,255,0.08); }
    th {
        text-align: left;
        padding: 0.75rem 1rem;
        font-weight: 600;
        color: var(--accent);
        border-bottom: 1px solid var(--border);
        white-space: nowrap;
    }
    td {
        padding: 0.6rem 1rem;
        border-bottom: 1px solid var(--border);
    }
    tbody tr:last-child td { border-bottom: none; }
    tbody tr:hover { background: rgba(108,140,255,0.04); }

    .status-ok   { color: var(--ok);   font-weight: 600; }
    .status-warn { color: var(--warn); font-weight: 600; }
    .status-fail { color: var(--fail); font-weight: 600; }

    .no-data {
        background: var(--surface);
        border: 1px solid var(--border);
        border-radius: 8px;
        padding: 1.5rem;
        text-align: center;
        color: var(--muted);
    }

    footer {
        text-align: center;
        padding-top: 2rem;
        border-top: 1px solid var(--border);
        color: var(--muted);
        font-size: 0.85rem;
    }
    footer a { color: var(--accent); text-decoration: none; }
    footer a:hover { text-decoration: underline; }
</style>
</head>
<body>
<div class="container">

<header>
    <h1>Active Directory Health Check</h1>
    <p>Domain: <strong>$DomainName</strong> &mdash; Generated: $reportDate</p>
</header>

<div class="summary $summaryClass">$summaryText</div>

<div class="stats">
    <div class="stat-card"><div class="value">$($domainControllers.Count)</div><div class="label">Domain Controllers</div></div>
    <div class="stat-card"><div class="value">$($staleComputers.Count)</div><div class="label">Stale Computers</div></div>
    <div class="stat-card"><div class="value">$($staleUsers.Count)</div><div class="label">Stale Users</div></div>
    <div class="stat-card"><div class="value">$totalIssues</div><div class="label">Issues Found</div></div>
</div>

<section>
<h2>Domain Controller Connectivity</h2>
$(ConvertTo-HtmlTable -Data $connectivityResults)
</section>

<section>
<h2>AD Replication Status</h2>
$(ConvertTo-HtmlTable -Data $replicationResults -EmptyMessage 'No replication data available.')
</section>

<section>
<h2>SYSVOL &amp; NETLOGON Shares</h2>
$(ConvertTo-HtmlTable -Data $shareResults)
</section>

<section>
<h2>FSMO Role Holders</h2>
$(ConvertTo-HtmlTable -Data $fsmoResults)
</section>

<section>
<h2>Stale Computer Accounts ($StaleThresholdDays+ days inactive)</h2>
$(ConvertTo-HtmlTable -Data $staleComputers -EmptyMessage "No stale computer accounts found (threshold: $StaleThresholdDays days). Nice work!")
</section>

<section>
<h2>Stale User Accounts ($StaleThresholdDays+ days inactive)</h2>
$(ConvertTo-HtmlTable -Data $staleUsers -EmptyMessage "No stale user accounts found (threshold: $StaleThresholdDays days). Nice work!")
</section>

<section>
<h2>DNS Verification</h2>
$(ConvertTo-HtmlTable -Data $dnsResults)
</section>

<footer>
    <p>Generated by <strong>Get-ADHealthCheck.ps1</strong> from
    <a href="https://automationvault.com" target="_blank">The Automation Vault</a>
    &mdash; Premium IT automation toolkits for MSPs and sysadmins.</p>
    <p style="margin-top:0.3rem;">&copy; $(Get-Date -Format 'yyyy') NH Company. Free for internal use.</p>
</footer>

</div>
</body>
</html>
"@

#endregion

#region ── Write Report ──────────────────────────────────────────────────────────

Write-StatusMessage "Writing report to $OutputPath..."

try {
    $outputDir = Split-Path -Path $OutputPath -Parent
    if ($outputDir -and -not (Test-Path -Path $outputDir)) {
        New-Item -Path $outputDir -ItemType Directory -Force | Out-Null
    }

    $html | Out-File -FilePath $OutputPath -Encoding utf8 -Force
    Write-StatusMessage 'Report written successfully.'
}
catch {
    throw "Failed to write report to '$OutputPath': $_"
}

#endregion

#region ── Summary Output ────────────────────────────────────────────────────────

$summary = [PSCustomObject]@{
    Domain               = $DomainName
    DomainControllers    = $domainControllers.Count
    ReplicationPartners  = $replicationResults.Count
    StaleComputers       = $staleComputers.Count
    StaleUsers           = $staleUsers.Count
    InfrastructureIssues = $totalIssues
    ReportPath           = $OutputPath
}

Write-Output ''
Write-Output '╔══════════════════════════════════════════════════════════════╗'
Write-Output '║            AD Health Check Complete                         ║'
Write-Output '╚══════════════════════════════════════════════════════════════╝'
Write-Output ''
Write-Output "  Domain               : $($summary.Domain)"
Write-Output "  Domain Controllers   : $($summary.DomainControllers)"
Write-Output "  Replication Partners : $($summary.ReplicationPartners)"
Write-Output "  Stale Computers      : $($summary.StaleComputers)"
Write-Output "  Stale Users          : $($summary.StaleUsers)"
Write-Output "  Issues Found         : $($summary.InfrastructureIssues)"
Write-Output "  Report               : $($summary.ReportPath)"
Write-Output ''

# Return the summary object for pipeline use
$summary

#endregion
