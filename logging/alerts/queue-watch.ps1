# FlowRun lab. Save as logging/alerts/queue-watch.ps1. Run one copy.
param([switch]$Once)
$ErrorActionPreference='Stop'
$root=Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
$inbox=Join-Path $root 'logging/inbox'
if (!(Test-Path $inbox)) { throw 'Expected logging/inbox in the FlowRun project' }
$utf8=[Text.UTF8Encoding]::new($false)
$blocked=$null
$previous=$null
Push-Location $root
try {
    do {
        $raw=docker compose exec -T rabbitmq-1 rabbitmqctl list_queues -p / name messages_ready consumers --timeout 12
        $ok=$LASTEXITCODE -eq 0
        $row=@($raw | Where-Object { $_ -match '^\s*flowrun\.tasks\s+\d+\s+\d+\s*$' })
        $now=[datetime]::UtcNow
        $e=@{'@timestamp'=$now.ToString('o');service='queue-watch';instance='rabbitmq-1';level='INFO';event_type='queue_sample';message='Queue observed'}
        if ($previous -and ($now-$previous).TotalSeconds -gt 50) { $blocked=$null }
        $previous=$now
        if (!$ok -or $row.Count -ne 1) {
            $blocked=$null
            $e.level='WARN'
            $e.event_type='probe_error'
            $e.message='Cannot read flowrun.tasks'
        } else {
            $parts=$row[0].Trim() -split '\s+'
            $e.ready=[long]$parts[1]
            $e.consumers=[int]$parts[2]
            if ($e.ready -gt 0 -and $e.consumers -eq 0) {
                if (!$blocked) { $blocked=$now }
                $e.blocked_seconds=[math]::Floor(($now-$blocked).TotalSeconds)
                if ($e.blocked_seconds -ge 60) {
                    $e.event_type='worker_unavailable'
                    $e.level='ERROR'
                    $e.message='Tasks waiting with no consumer for at least 60 seconds'
                }
            } else { $blocked=$null }
        }
        $path=Join-Path $inbox ("queue-"+$now.ToString('yyyy-MM-dd')+'.ndjson')
        [IO.File]::AppendAllText($path,($e|ConvertTo-Json -Compress)+"`n",$utf8)
        Write-Host "$($now.ToString('HH:mm:ss')) UTC $($e.event_type) ready=$($e.ready) consumers=$($e.consumers) seconds=$($e.blocked_seconds)"
        if (!$Once) { Start-Sleep -Seconds 15 }
    } while (!$Once)
} finally { Pop-Location }
