# Read-only queries. Saves only selected health and counter values, never credentials.
$ErrorActionPreference = 'Stop'
Set-Location (Resolve-Path "$PSScriptRoot\..\..")
$script:report = @()
function Read-Metric([string]$Expression, [string]$Filter = '.') {
    $rows = & docker compose -f monitoring.yml exec -T prometheus promtool query instant http://localhost:9090 $Expression
    if ($LASTEXITCODE -ne 0) { throw "Prometheus query failed for $Expression" }
    $rows = @($rows | Where-Object { $_ -match $Filter })
    $script:report += $rows
    foreach ($row in $rows) { Write-Host $row }
    return $rows
}
function Require-Up([string]$Metric, [string]$Filter, [int]$Expected) {
    $lines = @(Read-Metric $Metric $Filter)
    if ($lines.Count -ne $Expected -or @($lines | Where-Object { $_ -notmatch '=> 1(?:\.0+)?\s+@' }).Count) {
        throw "Expected $Expected healthy series for $Metric $Filter. Check the forwards and monitoring.yml."
    }
}
Require-Up up 'job="flowrun-api"' 2
Require-Up up 'job="flowrun-edge"' 1
Require-Up up 'job="haproxy-api"' 1
Require-Up nginx_up 'job="nginx"' 2
Require-Up pg_up 'job="postgres"' 2
Require-Up redis_up 'job="redis"' 1
Require-Up up 'job="worker"' 1
Require-Up up 'job="scheduler"' 1
$requests = @(Read-Metric flowrun_api_requests_total 'job="flowrun-api"')
foreach ($replica in 'api-a','api-b') {
    $found = @($requests | Where-Object {
        $_.Contains('replica="' + $replica + '"') -and $_.Contains('route="/health"') -and $_.Contains('status="200"')
    })
    if (!$found.Count) { throw "Missing health counter on $replica" }
}
$duration = @(Read-Metric flowrun_api_request_duration_seconds_count 'job="flowrun-api"')
if ($duration.Count -lt 2) { throw 'Missing request duration metrics' }
$blocks = @(Read-Metric flowrun_edge_denials_total 'job="flowrun-edge"')
if ($blocks.Count -ne 4) { throw 'Missing gateway counters' }
foreach ($metric in 'flowrun_scheduler_published_total','flowrun_scheduler_errors_total','flowrun_task_runs_total') {
    $samples = @(Read-Metric $metric)
    if (!$samples.Count) { throw "Missing $metric" }
}
$down = @(Read-Metric up '=> 0(?:\.0+)?\s+@')
if ($down.Count) { throw 'Some configured targets are down.' }
$dir = New-Item -ItemType Directory -Force docs/evidence/stage-09
$file = Join-Path $dir.FullName ("metrics-" + (Get-Date -Format 'yyyyMMdd-HHmmss') + ".txt")
$script:report | Set-Content -Encoding UTF8 $file
Write-Host "METRICS OK. Saved $file"
