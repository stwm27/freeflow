# FlowRun lab. Run from Windows PowerShell 5.1 or PowerShell 7.
# Default: one pass. -Watch: keep polling until Ctrl+C.
[CmdletBinding()]
param([switch]$Watch, [ValidateRange(5,3600)][int]$IntervalSeconds=15)

$ErrorActionPreference = 'Stop'
$logging = Split-Path -Parent $PSScriptRoot
$inbox = Join-Path $logging 'inbox'
$state = Join-Path $inbox '.cursor'
$utf8 = [System.Text.UTF8Encoding]::new($false)
$kube = '--context=docker-desktop --namespace=flowrun-s6 --request-timeout=12s'
[void][IO.Directory]::CreateDirectory($state)

# docker logs writes real container events to both stdout and stderr.
# No shell or user log text is used to construct the commands.
function Read-FlowCommand([string]$Tool, [string]$Arguments) {
    $p = [Diagnostics.Process]::new()
    $p.StartInfo.FileName = $Tool
    $p.StartInfo.Arguments = $Arguments
    $p.StartInfo.UseShellExecute = $false
    $p.StartInfo.RedirectStandardOutput = $true
    $p.StartInfo.RedirectStandardError = $true
    $p.StartInfo.StandardOutputEncoding = $utf8
    $p.StartInfo.StandardErrorEncoding = $utf8
    try {
        [void]$p.Start()
        $out = $p.StandardOutput.ReadToEndAsync()
        $err = $p.StandardError.ReadToEndAsync()
        if (!$p.WaitForExit(30000)) { $p.Kill(); throw "$Tool timed out" }
        if ($p.ExitCode -ne 0) { throw "$Tool exited with code $($p.ExitCode)" }
        if ($Tool -eq 'docker' -and $Arguments.StartsWith('logs ')) {
            return $out.Result + "`n" + $err.Result
        }
        return $out.Result
    } finally { $p.Dispose() }
}

# Only fields from known event formats are copied. Do not copy raw URLs,
# request bodies, tokens, SQL, stack traces or arbitrary log messages.
function Convert-FlowMessage([string]$Service, [string]$Line) {
    $level = 'INFO'
    if ($Line -match '(?i)\b(fatal|critical|error|exception|panic)\b') { $level = 'ERROR' }
    elseif ($Line -match '(?i)\bwarn(ing)?\b') { $level = 'WARN' }
    $e = @{level=$level; event_type='component_log'; message="$Service log (text omitted)"}
    if ($Service -eq 'worker' -and $Line -match '\bRun (\d{1,19}) finished: (succeeded|failed)\b') {
        $e.run_id=$Matches[1]; $e.result=$Matches[2]; $e.event_type='run_finished'
        $e.message="Run $($e.run_id) finished: $($e.result)"
        if ($e.result -eq 'failed') { $e.level='ERROR' }
    } elseif ($Service -eq 'scheduler' -and $Line -match 'Published run (\d{1,19})\b') {
        $e.run_id=$Matches[1]; $e.event_type='run_published'; $e.message="Published run $($e.run_id)"
    } elseif ($Line -match '\b(Worker started|Scheduler started|Application startup complete|Pipeline started|Kibana is now available|ready to accept connections|Server startup complete)\b') {
        $e.event_type='started'; $e.message=$Matches[1]
    } elseif ($Service -eq 'waf' -and $Line -match 'flowrun rule=(ACL-01|10001|COUNTER-ERROR) ip=([a-f0-9:.]+) status=(\d{3})') {
        $e.rule_id=$Matches[1]; $e.client_ip=$Matches[2]; $e.http_status=[int]$Matches[3]
        $e.event_type=@{'ACL-01'='acl_denied';'10001'='rate_limited';'COUNTER-ERROR'='counter_error'}[$e.rule_id]
        $e.message="Edge rule $($e.rule_id)"; $e.level='WARN'
    } elseif ($Service -eq 'waf' -and $Line -match 'ModSecurity: Access denied.*?\[id "(10002|10003)"\]') {
        $e.rule_id=$Matches[1]; $e.event_type='waf_denied'; $e.level='WARN'; $e.http_status=403
        $e.message="ModSecurity rule $($e.rule_id)"
        if ($Line -match '\[client ([a-f0-9:.]+)\]') { $e.client_ip=$Matches[1] }
    } elseif ($Service -eq 'waf' -and $Line -match 'edge ip=([a-f0-9:.]+) status=(\d{3}) backend=(api-a|api-b|-) upstream=([0-9-]+)') {
        $e.client_ip=$Matches[1]; $e.http_status=[int]$Matches[2]; $e.backend=$Matches[3]
        $e.event_type='edge_response'; $e.message="Edge HTTP $($e.http_status)"; $e.level='INFO'
        if ($e.http_status -eq 401 -and $e.backend -ne '-' -and $Line -match 'request: "POST /api/auth/login/?(?:\?[^" ]*)? HTTP/') {
            $e.event_type='login_failed'; $e.message='Login rejected at API'
        }
    } elseif ($Service -eq 'api-balancer' -and $Line -match 'proxy peer=\S+ client=([a-f0-9:.]+) status=(\d{3}) backend=(api-a|api-b)') {
        $e.client_ip=$Matches[1]; $e.http_status=[int]$Matches[2]; $e.backend=$Matches[3]
        $e.event_type='proxy_response'; $e.message="HAProxy HTTP $($e.http_status)"
    } elseif ($Service -in @('api-a','api-b','task-api')) {
        if ($Line -match '\brbac_denied uid=(\d+) role=(admin|operator|viewer)\b') {
            $e.event_type='rbac_denied'; $e.role=$Matches[2]; $e.message='Role denied'; $e.level='WARN'
        } elseif ($Line -match '\blogin_failed\s*$') {
            $e.event_type='api_login_denied'; $e.message='API rejected credentials'; $e.level='WARN'
        } elseif ($Line -match '"(GET|POST|DELETE|PUT|PATCH|HEAD|OPTIONS) ([^ ?"]+)[^"]* HTTP/[0-9.]+" (\d{3})') {
            $e.event_type='api_response'; $e.method=$Matches[1]; $path=$Matches[2]; $e.http_status=[int]$Matches[3]
            $e.route='other'
            if ($path -in @('/health','/hello','/tasks','/users','/auth/login','/auth/logout','/runs')) { $e.route=$path }
            $e.message="$($e.method) $($e.route) HTTP $($e.http_status)"
        }
    } elseif ($Service -match '^postgres-[12]$' -and $Line -match '(?i)\b(leader|secondary|replica|standby|primary|streaming|promoted|demoted)\b') {
        $e.event_type='postgres_ha'; $e.message="Patroni/PostgreSQL mentions $($Matches[1])"
    } elseif ($Service -match '^rabbitmq-[123]$' -and $Line -match '(?i)\b(accepting AMQP connection|closing AMQP connection|authenticated and granted access|quorum queue|starting RabbitMQ|missed heartbeats)\b') {
        $e.event_type='rabbitmq_log'; $e.message=$Matches[1]
    } elseif ($Service -eq 'redis' -and $Line -match '(?i)\b(DB saved on disk|background saving started|background saving terminated|loading RDB|RDB age|server initialized)\b') {
        $e.event_type='redis_log'; $e.message=$Matches[1]
    } elseif ($Service -eq 'postgres-firewall' -and $Line -match 'PostgreSQL firewall rules applied') {
        $e.event_type='firewall_ready'; $e.message='PostgreSQL firewall rules applied'
    } elseif ($Service -in @('postgres','rabbitmq-proxy','api-balancer') -and $Line -match '(?i)\bServer [a-z0-9_-]+/(postgres-[12]|rabbitmq-[123]|api-[ab]) is (UP|DOWN)\b') {
        $e.event_type='backend_status'; $e.backend=$Matches[1]; $e.message="$($e.backend) $($Matches[2])"
        if ($Matches[2] -eq 'DOWN') { $e.level='WARN' }
    } elseif ($Line -match '(?i)\b(connection refused|connection reset|authentication failed|permission denied|out of memory|timed out|database error|publishing failed|no route to host)\b') {
        $e.event_type='component_error'; $e.message=$Matches[1]; $e.level='ERROR'
    }
    if ($e.http_status -ge 500) { $e.level='ERROR' }
    elseif ($e.http_status -ge 400 -and $e.level -eq 'INFO') { $e.level='WARN' }
    return $e
}

function Get-FlowDocker {
    $list = Read-FlowCommand docker 'ps --no-trunc --format {{.ID}}/{{.Names}}'
    foreach ($row in $list -split '\r?\n') {
        if ($row -notmatch '^([a-f0-9]{64})/(flowrun-[a-zA-Z0-9_.-]+)$') { continue }
        $id=$Matches[1]; $name=$Matches[2]
        $short=$name -replace '-[0-9]+$',''
        if ($short -notmatch '^flowrun-(?:(?:monitoring|logging)-)?(task-api|worker|scheduler|postgres(?:-[12]|-firewall)?|redis|etcd|rabbitmq-(?:[123]|proxy)|s6-bridge|s6-relay|prometheus|grafana|redis-exporter|pg-exporter-[12]|node-exporter|elasticsearch|kibana|logstash|frontend|gateway)$') { continue }
        [pscustomobject]@{Platform='docker'; Service=$Matches[1]; Instance=$name; Key=$id; Target=$id}
    }
}
function Get-FlowPods {
    $pods = (Read-FlowCommand kubectl "$kube get pods -o json" | ConvertFrom-Json).items
    foreach ($pod in $pods) {
        $name=$pod.metadata.name
        if ($name -notmatch '^(api-a|api-b|api-balancer|edge)-[a-z0-9]+-[a-z0-9]+$') { continue }
        $workload=$Matches[1]
        foreach ($cs in $pod.status.containerStatuses) {
            if (!$cs.state.running -or $cs.name -notmatch '^[a-z0-9-]+$') { continue }
            $service=$cs.name
            if ($service -eq 'api' -or $workload -eq 'api-balancer') { $service=$workload }
            $key="$($pod.metadata.uid)-$($cs.name)-$($cs.restartCount)"
            if ($key -notmatch '^[a-z0-9-]+$') { continue }
            [pscustomobject]@{Platform='kubernetes'; Service=$service; Instance="$name/$($cs.name)"; Key=$key; Target="$name -c $($cs.name)"}
        }
    }
}

# Keep the latest source timestamp and count at that timestamp. Re-read a
# one-second overlap because CLI timestamp precision can differ by platform.
function Read-FlowSource($Source) {
    $file=Join-Path $state $Source.Key
    $last=''; $count=0; $range='--tail=200'
    if ([IO.File]::Exists($file)) {
        $last,$number=[IO.File]::ReadAllText($file).Split('|')
        $count=[int]$number
        $from=[DateTimeOffset]::Parse($last.Substring(0,19)+'Z').AddSeconds(-1).UtcDateTime.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'")
        $range=if ($Source.Platform -eq 'docker') { "--since=$from" } else { "--since-time=$from" }
    }
    if ($Source.Platform -eq 'docker') {
        $raw=Read-FlowCommand docker "logs --timestamps $range $($Source.Target)"
    } else {
        $raw=Read-FlowCommand kubectl "$kube logs $($Source.Target) --timestamps=true $range"
    }
    $latest=$last; $atLatest=$count; $skip=$count; $n=0
    $buf=[Text.StringBuilder]::new()
    foreach ($line in $raw -split '\r?\n') {
        if ($line -notmatch '^(\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d)(?:\.(\d{1,9}))?Z (.*)$') { continue }
        $stamp=$Matches[1]+'.'+([string]$Matches[2]).PadRight(9,'0')+'Z'
        if ($stamp -lt $last) { continue }
        if ($stamp -eq $last -and $skip -gt 0) { $skip--; continue }
        $e=Convert-FlowMessage $Source.Service $Matches[3]
        $e['@timestamp']=$stamp; $e.service=$Source.Service; $e.instance=$Source.Instance; $e.platform=$Source.Platform
        [void]$buf.AppendLine(($e | ConvertTo-Json -Compress))
        if ($stamp -gt $latest) { $latest=$stamp; $atLatest=0 }
        if ($stamp -eq $latest) { $atLatest++ }
        $n++
    }
    if ($n -gt 0) {
        [IO.File]::AppendAllText($dest,$buf.ToString(),$utf8)
        [IO.File]::WriteAllText($file,"$latest|$atLatest",$utf8)
    }
    return $n
}

$lock=[IO.File]::Open((Join-Path $state 'collector.lock'),'OpenOrCreate','Write','None')
try {
    do {
        $now=[DateTime]::UtcNow
        $dest=Join-Path $inbox ("flowrun-"+$now.ToString('yyyy-MM-dd')+'.ndjson')
        $sources=@(); $failures=0; $total=0
        foreach ($get in @('Get-FlowDocker','Get-FlowPods')) {
            try {
                $part=@(& $get)
                if (!$part.Count) { throw 'No matching running containers' }
                $sources+=$part
            } catch { $failures++; Write-Warning "$get - $($_.Exception.Message)" }
        }
        foreach ($source in $sources) {
            try {
                $added=Read-FlowSource $source
                $total+=$added
                Write-Host ("{0,-12} {1,-21} +{2}" -f $source.Platform,$source.Service,$added)
            } catch { $failures++; Write-Warning "$($source.Instance) - $($_.Exception.Message)" }
        }
        $report=@{'@timestamp'=[DateTime]::UtcNow.ToString('o'); platform='windows'; service='collector'
            instance=[Environment]::MachineName; event_type='collection_pass'; level='INFO'
            message="sources=$($sources.Count) events=$total errors=$failures"; collected=$total; errors=$failures}
        if ($failures) { $report.level='WARN' }
        [IO.File]::AppendAllText($dest,($report | ConvertTo-Json -Compress)+"`n",$utf8)
        Write-Host $report.message
        if ($Watch) { Start-Sleep -Seconds $IntervalSeconds }
    } while ($Watch)
} finally { $lock.Dispose() }
if ($failures) { exit 1 }
