# Windows PowerShell 5.1. Upgrade the existing local FlowRun lab.
$ErrorActionPreference = 'Stop'
Set-Location (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
function Invoke-ComposeStep {
    & docker compose @args
    if ($LASTEXITCODE -ne 0) { throw "Compose $($args[0]) failed. Fix the error and rerun install.ps1." }
}
function Invoke-BalancerStep([string]$Action) {
    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\deploy\stage06\run.ps1 $Action
    if ($LASTEXITCODE -ne 0) { throw "Stage 6 $Action failed." }
}
Invoke-ComposeStep config --quiet
& kubectl --context docker-desktop get nodes
if ($LASTEXITCODE -ne 0) { throw 'Start Docker Desktop Kubernetes first.' }
& git check-ignore -q 'backups/pre-rbac.dump'
if ($LASTEXITCODE -ne 0) { throw 'Make sure backups/ is ignored in Git.' }
Invoke-ComposeStep up -d --no-recreate --wait --wait-timeout 300
Invoke-ComposeStep build task-api frontend

# Take a custom-format dump through the current PostgreSQL leader.
New-Item -ItemType Directory -Force .\backups | Out-Null
$dump = 'pre-rbac-' + (Get-Date -Format 'yyyyMMdd-HHmmss') + '.dump'
$remote = '/tmp/' + $dump
try {
    Invoke-ComposeStep exec -T postgres sh -ec ('umask 077; export PGPASSWORD=$POSTGRES_PASSWORD; pg_dump -h 127.0.0.1 -U flowrun -d flowrun -Fc -f ' + $remote)
    Invoke-ComposeStep exec -T postgres pg_restore --list $remote | Out-Null
    Invoke-ComposeStep cp "postgres:$remote" "./backups/$dump"
    if ((Get-Item "./backups/$dump").Length -lt 1) { throw 'Backup is empty.' }
    Write-Host "Backup saved to backups/$dump"
} finally {
    Invoke-ComposeStep exec -T postgres rm -f $remote
}

# The stage 6 bridge shares the network namespace of the old API.
Invoke-BalancerStep Stop
Invoke-ComposeStep up -d --no-deps --force-recreate --wait task-api frontend
Invoke-ComposeStep restart gateway
Invoke-ComposeStep exec task-api python manage.py setup
Invoke-ComposeStep exec -T task-api python verify_rbac.py
$ready = $false
foreach ($i in 1..15) {
    try {
        $health = Invoke-RestMethod -Uri 'http://127.0.0.1:8080/api/health' -TimeoutSec 3
        if ($health.status -eq 'ok') { $ready = $true; break }
    } catch { Start-Sleep -Seconds 1 }
}
if (-not $ready) { throw 'Gateway health check failed.' }
try {
    Invoke-WebRequest -UseBasicParsing -Uri 'http://127.0.0.1:8080/api/tasks' -TimeoutSec 5 | Out-Null
    throw 'Gateway unexpectedly accepted an anonymous request.'
} catch {
    if ([int]$_.Exception.Response.StatusCode -ne 401) { throw }
}
Write-Host 'GATEWAY RBAC OK'
Invoke-BalancerStep Start
Write-Host 'STAGE 7 RBAC OK'
