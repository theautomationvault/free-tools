<#
.SYNOPSIS
    Generates an HTML report from Freshservice ticket data via the REST API.

.DESCRIPTION
    Get-FreshserviceReport.ps1 connects to a Freshservice instance, retrieves ticket data
    for a configurable date range, and produces a self-contained HTML report containing:

      - Total ticket count and breakdown by status
      - Tickets grouped by priority (Urgent, High, Medium, Low)
      - Average first-response and resolution times
      - SLA compliance percentage
      - Top agents ranked by ticket volume
      - Daily ticket volume trend

    The script handles API pagination automatically and respects Freshservice rate limits.

.PARAMETER Domain
    Your Freshservice subdomain (e.g., "acme" for acme.freshservice.com).

.PARAMETER ApiKey
    Freshservice API key. The key is used as the username with basic auth (password = "X").
    Generate one from: Freshservice > Profile > API Key.

.PARAMETER StartDate
    Start of the reporting period. Defaults to 30 days ago.

.PARAMETER EndDate
    End of the reporting period. Defaults to today.

.PARAMETER OutputPath
    Full path for the HTML report. Defaults to FreshserviceReport-<timestamp>.html in the
    current directory.

.PARAMETER PageSize
    Number of tickets to retrieve per API call. Valid range: 1-100. Default: 100.

.EXAMPLE
    .\Get-FreshserviceReport.ps1 -Domain "acme" -ApiKey "your-api-key"
    Generates a report for the last 30 days of tickets.

.EXAMPLE
    .\Get-FreshserviceReport.ps1 -Domain "acme" -ApiKey "your-api-key" -StartDate "2026-01-01" -EndDate "2026-01-31"
    Generates a report for January 2026.

.NOTES
    Author  : NH Company — The Automation Vault
    Version : 1.0.0
    Requires: PowerShell 5.1+, network access to *.freshservice.com
    License : Free for internal use. Visit https://automationvault.com for premium toolkits.

.LINK
    https://automationvault.com
#>

#Requires -Version 5.1

[CmdletBinding()]
param(
    [Parameter(Mandatory, Position = 0)]
    [ValidateNotNullOrEmpty()]
    [string]$Domain,

    [Parameter(Mandatory, Position = 1)]
    [ValidateNotNullOrEmpty()]
    [string]$ApiKey,

    [Parameter()]
    [ValidateScript({ $_ -as [datetime] -or (throw "StartDate must be a valid date.") })]
    [string]$StartDate,

    [Parameter()]
    [ValidateScript({ $_ -as [datetime] -or (throw "EndDate must be a valid date.") })]
    [string]$EndDate,

    [Parameter()]
    [ValidateNotNullOrEmpty()]
    [string]$OutputPath,

    [Parameter()]
    [ValidateRange(1, 100)]
    [int]$PageSize = 100
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

#region ── Helper Functions ──────────────────────────────────────────────────────

function Write-StatusMessage {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Message)
    Write-Verbose "[$(Get-Date -Format 'HH:mm:ss')] $Message"
}

function Invoke-FreshserviceApi {
    <#
    .SYNOPSIS
        Calls the Freshservice REST API with automatic pagination and rate-limit handling.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Endpoint,

        [Parameter()]
        [hashtable]$QueryParams = @{},

        [Parameter()]
        [int]$MaxPages = 100
    )

    $baseUrl = "https://$Domain.freshservice.com/api/v2"
    $authPair = "${ApiKey}:X"
    $encodedAuth = [Convert]::ToBase64String([Text.Encoding]::ASCII.GetBytes($authPair))

    $headers = @{
        'Authorization' = "Basic $encodedAuth"
        'Content-Type'  = 'application/json'
    }

    $allResults = [System.Collections.Generic.List[object]]::new()
    $page = 1

    do {
        $QueryParams['page']     = $page
        $QueryParams['per_page'] = $PageSize

        $queryString = ($QueryParams.GetEnumerator() | ForEach-Object { "$($_.Key)=$([uri]::EscapeDataString($_.Value))" }) -join '&'
        $url = "$baseUrl/$Endpoint`?$queryString"

        Write-StatusMessage "GET $url (page $page)"

        try {
            $response = Invoke-RestMethod -Uri $url -Headers $headers -Method Get -ErrorAction Stop
        }
        catch {
            $statusCode = $_.Exception.Response.StatusCode.value__

            # Handle rate limiting (HTTP 429)
            if ($statusCode -eq 429) {
                $retryAfter = 60
                if ($_.Exception.Response.Headers -and $_.Exception.Response.Headers['Retry-After']) {
                    $retryAfter = [int]$_.Exception.Response.Headers['Retry-After']
                }
                Write-StatusMessage "Rate limited. Waiting $retryAfter seconds..."
                Start-Sleep -Seconds $retryAfter
                continue
            }

            throw "Freshservice API error (HTTP $statusCode) on $Endpoint page ${page}: $_"
        }

        # Freshservice wraps results in a property named after the resource
        $resultProperty = ($response.PSObject.Properties | Where-Object { $_.Name -ne 'total' } | Select-Object -First 1).Name
        $pageData = $response.$resultProperty

        if ($null -eq $pageData -or $pageData.Count -eq 0) {
            break
        }

        $pageData | ForEach-Object { $allResults.Add($_) }
        Write-StatusMessage "  Retrieved $($pageData.Count) record(s) (total so far: $($allResults.Count))"

        $page++
        # Brief pause to stay within rate limits
        Start-Sleep -Milliseconds 250

    } while ($pageData.Count -eq $PageSize -and $page -le $MaxPages)

    return $allResults
}

#endregion

#region ── Resolve Defaults ──────────────────────────────────────────────────────

$now = Get-Date

if (-not $StartDate) {
    $dtStart = $now.AddDays(-30).Date
}
else {
    $dtStart = [datetime]::Parse($StartDate).Date
}

if (-not $EndDate) {
    $dtEnd = $now.Date
}
else {
    $dtEnd = [datetime]::Parse($EndDate).Date
}

if ($dtEnd -lt $dtStart) {
    throw "EndDate ($($dtEnd.ToString('yyyy-MM-dd'))) cannot be before StartDate ($($dtStart.ToString('yyyy-MM-dd')))."
}

if (-not $OutputPath) {
    $timestamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    $OutputPath = Join-Path -Path $PWD -ChildPath "FreshserviceReport-$timestamp.html"
}

Write-StatusMessage "Freshservice domain : $Domain.freshservice.com"
Write-StatusMessage "Report period       : $($dtStart.ToString('yyyy-MM-dd')) to $($dtEnd.ToString('yyyy-MM-dd'))"
Write-StatusMessage "Output              : $OutputPath"

#endregion

#region ── Fetch Ticket Data ─────────────────────────────────────────────────────

Write-StatusMessage 'Fetching tickets from Freshservice...'

$filterQuery = "`"created_at:>'$($dtStart.ToString('yyyy-MM-dd'))' AND created_at:<'$($dtEnd.AddDays(1).ToString('yyyy-MM-dd'))'`""

$tickets = Invoke-FreshserviceApi -Endpoint 'tickets' -QueryParams @{
    updated_since = $dtStart.ToString('yyyy-MM-ddTHH:mm:ssZ')
    order_by      = 'created_at'
    order_type    = 'asc'
}

# Filter to the requested date range (API filter is approximate, refine client-side)
$tickets = $tickets | Where-Object {
    $created = [datetime]::Parse($_.created_at)
    $created -ge $dtStart -and $created -le $dtEnd.AddDays(1)
}

$totalTickets = $tickets.Count
Write-StatusMessage "Total tickets in range: $totalTickets"

if ($totalTickets -eq 0) {
    Write-Warning 'No tickets found for the specified date range. The report will be generated with empty data.'
}

#endregion

#region ── Fetch Agents ──────────────────────────────────────────────────────────

Write-StatusMessage 'Fetching agent directory...'

$agents = @{}
try {
    $agentList = Invoke-FreshserviceApi -Endpoint 'agents'
    foreach ($a in $agentList) {
        $displayName = if ($a.first_name -or $a.last_name) {
            ("$($a.first_name) $($a.last_name)").Trim()
        }
        else {
            $a.email
        }
        $agents[$a.id] = $displayName
    }
    Write-StatusMessage "Loaded $($agents.Count) agent(s)."
}
catch {
    Write-StatusMessage "WARNING: Could not fetch agents: $_"
}

#endregion

#region ── Calculate Metrics ──────────────────────────────────────────────────────

Write-StatusMessage 'Calculating report metrics...'

# Freshservice priority mapping: 1=Low, 2=Medium, 3=High, 4=Urgent
$priorityMap = @{ 1 = 'Low'; 2 = 'Medium'; 3 = 'High'; 4 = 'Urgent' }

# Freshservice status mapping: 2=Open, 3=Pending, 4=Resolved, 5=Closed
$statusMap = @{ 2 = 'Open'; 3 = 'Pending'; 4 = 'Resolved'; 5 = 'Closed' }

# ── Tickets by Priority ──
$byPriority = $tickets | Group-Object -Property priority | ForEach-Object {
    [PSCustomObject]@{
        Priority  = if ($priorityMap.ContainsKey([int]$_.Name)) { $priorityMap[[int]$_.Name] } else { "Unknown ($($_.Name))" }
        Count     = $_.Count
        Pct       = if ($totalTickets -gt 0) { [math]::Round(($_.Count / $totalTickets) * 100, 1) } else { 0 }
    }
} | Sort-Object @{ Expression = {
    switch ($_.Priority) { 'Urgent' { 1 } 'High' { 2 } 'Medium' { 3 } 'Low' { 4 } default { 5 } }
}}

# ── Tickets by Status ──
$byStatus = $tickets | Group-Object -Property status | ForEach-Object {
    [PSCustomObject]@{
        Status = if ($statusMap.ContainsKey([int]$_.Name)) { $statusMap[[int]$_.Name] } else { "Unknown ($($_.Name))" }
        Count  = $_.Count
        Pct    = if ($totalTickets -gt 0) { [math]::Round(($_.Count / $totalTickets) * 100, 1) } else { 0 }
    }
}

# ── Resolution Time ──
$resolvedTickets = $tickets | Where-Object {
    $_.status -in @(4, 5) -and $_.created_at -and ($_.stats.resolved_at -or $_.resolved_at)
}

$resolutionTimes = @()
foreach ($t in $resolvedTickets) {
    $created  = [datetime]::Parse($t.created_at)
    $resolved = if ($t.stats.resolved_at) { [datetime]::Parse($t.stats.resolved_at) }
                elseif ($t.resolved_at)   { [datetime]::Parse($t.resolved_at) }
                else { $null }

    if ($resolved -and $resolved -gt $created) {
        $resolutionTimes += ($resolved - $created).TotalHours
    }
}

$avgResolutionHours = if ($resolutionTimes.Count -gt 0) {
    [math]::Round(($resolutionTimes | Measure-Object -Average).Average, 1)
} else { 0 }

$medianResolutionHours = if ($resolutionTimes.Count -gt 0) {
    $sorted = $resolutionTimes | Sort-Object
    $mid = [math]::Floor($sorted.Count / 2)
    if ($sorted.Count % 2 -eq 0) {
        [math]::Round(($sorted[$mid - 1] + $sorted[$mid]) / 2, 1)
    } else {
        [math]::Round($sorted[$mid], 1)
    }
} else { 0 }

# ── SLA Compliance ──
$slaEligible = $tickets | Where-Object { $null -ne $_.is_escalated }
$slaCompliant = $slaEligible | Where-Object { $_.is_escalated -eq $false }
$slaCompliancePct = if ($slaEligible.Count -gt 0) {
    [math]::Round(($slaCompliant.Count / $slaEligible.Count) * 100, 1)
} else { 'N/A' }

# ── First Response Time ──
$firstResponseTimes = @()
foreach ($t in $tickets) {
    if ($t.stats.first_responded_at -and $t.created_at) {
        $created   = [datetime]::Parse($t.created_at)
        $responded = [datetime]::Parse($t.stats.first_responded_at)
        if ($responded -gt $created) {
            $firstResponseTimes += ($responded - $created).TotalHours
        }
    }
}

$avgFirstResponseHours = if ($firstResponseTimes.Count -gt 0) {
    [math]::Round(($firstResponseTimes | Measure-Object -Average).Average, 1)
} else { 0 }

# ── Top Agents by Volume ──
$topAgents = $tickets |
    Where-Object { $_.responder_id } |
    Group-Object -Property responder_id |
    Sort-Object Count -Descending |
    Select-Object -First 10 |
    ForEach-Object {
        $agentId = [long]$_.Name
        $agentName = if ($agents.ContainsKey($agentId)) { $agents[$agentId] } else { "Agent #$agentId" }

        # Calculate this agent's avg resolution
        $agentResolved = $_.Group | Where-Object { $_.status -in @(4,5) }
        $agentAvgRes = 'N/A'
        if ($agentResolved.Count -gt 0) {
            $times = @()
            foreach ($t in $agentResolved) {
                $c = [datetime]::Parse($t.created_at)
                $r = if ($t.stats.resolved_at) { [datetime]::Parse($t.stats.resolved_at) }
                     elseif ($t.resolved_at)   { [datetime]::Parse($t.resolved_at) }
                     else { $null }
                if ($r -and $r -gt $c) { $times += ($r - $c).TotalHours }
            }
            if ($times.Count -gt 0) {
                $agentAvgRes = "$([math]::Round(($times | Measure-Object -Average).Average, 1))h"
            }
        }

        [PSCustomObject]@{
            Agent              = $agentName
            TicketsHandled     = $_.Count
            Resolved           = $agentResolved.Count
            AvgResolutionTime  = $agentAvgRes
        }
    }

# ── Daily Volume ──
$dailyVolume = $tickets |
    Group-Object -Property { ([datetime]::Parse($_.created_at)).ToString('yyyy-MM-dd') } |
    Sort-Object Name |
    ForEach-Object {
        [PSCustomObject]@{
            Date  = $_.Name
            Count = $_.Count
        }
    }

#endregion

#region ── Build HTML Report ──────────────────────────────────────────────────────

Write-StatusMessage 'Building HTML report...'

$reportDate = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
$periodLabel = "$($dtStart.ToString('MMM dd, yyyy')) — $($dtEnd.ToString('MMM dd, yyyy'))"

# Generate inline SVG bar chart for daily volume
function New-DailyVolumeChart {
    [CmdletBinding()]
    param([array]$Data)

    if ($Data.Count -eq 0) { return '<p class="no-data">No daily volume data available.</p>' }

    $maxCount = ($Data | Measure-Object -Property Count -Maximum).Maximum
    if ($maxCount -eq 0) { $maxCount = 1 }

    $barWidth   = 28
    $barGap     = 4
    $chartHeight = 200
    $labelHeight = 60
    $totalWidth  = ($Data.Count * ($barWidth + $barGap)) + 40
    $svgHeight   = $chartHeight + $labelHeight + 40

    $sb = [System.Text.StringBuilder]::new()
    [void]$sb.AppendLine("<div style='overflow-x:auto;'>")
    [void]$sb.AppendLine("<svg width='$totalWidth' height='$svgHeight' xmlns='http://www.w3.org/2000/svg'>")

    $x = 20
    foreach ($day in $Data) {
        $barH = [math]::Max(2, [math]::Round(($day.Count / $maxCount) * $chartHeight))
        $barY = $chartHeight - $barH + 20

        # Bar
        [void]$sb.AppendLine("  <rect x='$x' y='$barY' width='$barWidth' height='$barH' rx='3' fill='#6c8cff' opacity='0.85'/>")
        # Count label above bar
        [void]$sb.AppendLine("  <text x='$($x + $barWidth/2)' y='$($barY - 6)' text-anchor='middle' fill='#e1e4ed' font-size='11' font-family='Segoe UI,sans-serif'>$($day.Count)</text>")
        # Date label below
        $shortDate = ([datetime]::Parse($day.Date)).ToString('MM/dd')
        [void]$sb.AppendLine("  <text x='$($x + $barWidth/2)' y='$($chartHeight + 40)' text-anchor='middle' fill='#8b8fa3' font-size='10' font-family='Segoe UI,sans-serif' transform='rotate(-45 $($x + $barWidth/2) $($chartHeight + 40))'>$shortDate</text>")

        $x += $barWidth + $barGap
    }

    [void]$sb.AppendLine('</svg>')
    [void]$sb.AppendLine('</div>')
    return $sb.ToString()
}

function ConvertTo-HtmlTable {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][array]$Data,
        [string]$EmptyMessage = 'No data available.'
    )

    if ($Data.Count -eq 0) { return "<p class='no-data'>$EmptyMessage</p>" }

    $properties = $Data[0].PSObject.Properties.Name
    $sb = [System.Text.StringBuilder]::new()
    [void]$sb.AppendLine('<table>')
    [void]$sb.AppendLine('<thead><tr>')
    foreach ($prop in $properties) { [void]$sb.AppendLine("  <th>$prop</th>") }
    [void]$sb.AppendLine('</tr></thead><tbody>')

    foreach ($row in $Data) {
        [void]$sb.AppendLine('<tr>')
        foreach ($prop in $properties) {
            $val = $row.$prop
            [void]$sb.AppendLine("  <td>$val</td>")
        }
        [void]$sb.AppendLine('</tr>')
    }

    [void]$sb.AppendLine('</tbody></table>')
    return $sb.ToString()
}

# Format resolution time for display
function Format-Hours {
    param([double]$Hours)
    if ($Hours -lt 1)  { return "$([math]::Round($Hours * 60))m" }
    if ($Hours -lt 24) { return "${Hours}h" }
    $days = [math]::Floor($Hours / 24)
    $rem  = [math]::Round($Hours % 24, 1)
    return "${days}d ${rem}h"
}

$avgResDisplay    = if ($avgResolutionHours -gt 0) { Format-Hours $avgResolutionHours } else { 'N/A' }
$medResDisplay    = if ($medianResolutionHours -gt 0) { Format-Hours $medianResolutionHours } else { 'N/A' }
$avgFRDisplay     = if ($avgFirstResponseHours -gt 0) { Format-Hours $avgFirstResponseHours } else { 'N/A' }
$slaDisplay       = if ($slaCompliancePct -ne 'N/A') { "$slaCompliancePct%" } else { 'N/A' }

$html = @"
<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="UTF-8" />
<meta name="viewport" content="width=device-width, initial-scale=1" />
<title>Freshservice Report — $Domain — $periodLabel</title>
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

    .kpi-grid {
        display: grid;
        grid-template-columns: repeat(auto-fit, minmax(170px, 1fr));
        gap: 1rem;
        margin-bottom: 2rem;
    }
    .kpi {
        background: var(--surface);
        border: 1px solid var(--border);
        border-radius: 8px;
        padding: 1.2rem;
        text-align: center;
    }
    .kpi .value { font-size: 2rem; font-weight: 700; color: var(--accent); }
    .kpi .label { font-size: 0.82rem; color: var(--muted); margin-top: 0.3rem; text-transform: uppercase; letter-spacing: 0.5px; }

    .two-col {
        display: grid;
        grid-template-columns: 1fr 1fr;
        gap: 1.5rem;
        margin-bottom: 2rem;
    }
    @media (max-width: 768px) { .two-col { grid-template-columns: 1fr; } }

    section { margin-bottom: 2.5rem; }
    section h2 {
        font-size: 1.2rem;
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
    <h1>Freshservice Ticket Report</h1>
    <p><strong>$Domain</strong>.freshservice.com &mdash; $periodLabel</p>
    <p style="font-size:0.85rem;">Generated: $reportDate</p>
</header>

<div class="kpi-grid">
    <div class="kpi"><div class="value">$totalTickets</div><div class="label">Total Tickets</div></div>
    <div class="kpi"><div class="value">$avgFRDisplay</div><div class="label">Avg First Response</div></div>
    <div class="kpi"><div class="value">$avgResDisplay</div><div class="label">Avg Resolution</div></div>
    <div class="kpi"><div class="value">$medResDisplay</div><div class="label">Median Resolution</div></div>
    <div class="kpi"><div class="value">$slaDisplay</div><div class="label">SLA Compliance</div></div>
    <div class="kpi"><div class="value">$($resolvedTickets.Count)</div><div class="label">Tickets Resolved</div></div>
</div>

<div class="two-col">
<section>
<h2>Tickets by Priority</h2>
$(ConvertTo-HtmlTable -Data $byPriority -EmptyMessage 'No priority data.')
</section>

<section>
<h2>Tickets by Status</h2>
$(ConvertTo-HtmlTable -Data $byStatus -EmptyMessage 'No status data.')
</section>
</div>

<section>
<h2>Daily Ticket Volume</h2>
$(New-DailyVolumeChart -Data $dailyVolume)
</section>

<section>
<h2>Top Agents by Ticket Volume</h2>
$(ConvertTo-HtmlTable -Data $topAgents -EmptyMessage 'No agent data available.')
</section>

<footer>
    <p>Generated by <strong>Get-FreshserviceReport.ps1</strong> from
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

#region ── Summary ───────────────────────────────────────────────────────────────

$summary = [PSCustomObject]@{
    Domain             = "$Domain.freshservice.com"
    Period             = $periodLabel
    TotalTickets       = $totalTickets
    TicketsResolved    = $resolvedTickets.Count
    AvgFirstResponse   = $avgFRDisplay
    AvgResolutionTime  = $avgResDisplay
    SLACompliance      = $slaDisplay
    AgentsActive       = $topAgents.Count
    ReportPath         = $OutputPath
}

Write-Output ''
Write-Output '=================================='
Write-Output '  Freshservice Report Complete'
Write-Output '=================================='
Write-Output ''
Write-Output "  Instance           : $($summary.Domain)"
Write-Output "  Period             : $($summary.Period)"
Write-Output "  Total Tickets      : $($summary.TotalTickets)"
Write-Output "  Resolved           : $($summary.TicketsResolved)"
Write-Output "  Avg First Response : $($summary.AvgFirstResponse)"
Write-Output "  Avg Resolution     : $($summary.AvgResolutionTime)"
Write-Output "  SLA Compliance     : $($summary.SLACompliance)"
Write-Output "  Active Agents      : $($summary.AgentsActive)"
Write-Output "  Report             : $($summary.ReportPath)"
Write-Output ''

$summary

#endregion
