param([ValidateSet("Start","Check","Rotate","Open","Stop")][string]$Action = "Start")
$ErrorActionPreference = 'Stop'
$Root = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
Set-Location $Root
$Ns = 'flowrun-s6'
$K = @('--context','docker-desktop','--namespace',$Ns)
$Pki = Join-Path $Root '.secrets\flowrun-edge'
$Edge = 'flowrun-edge:dec18'
$Clients = @('edge-rate','edge-good','edge-deny')
$Report = New-Object System.Collections.Generic.List[string]
function Confirm-Exit([string]$Step) {
    if ($LASTEXITCODE -ne 0) { throw "$Step failed (exit $LASTEXITCODE)." }
}
function Invoke-Kube {
    & kubectl @K @args
    Confirm-Exit "kubectl $($args[0])"
}
function Invoke-Docker {
    & docker @args
    Confirm-Exit "docker $($args[0])"
}
function Write-Result([string]$Line) {
    Write-Host $Line
    $Report.Add($Line)
}
function Save-Results([string]$Name) {
    $out = Join-Path $Root 'docs\evidence\stage-08'
    New-Item -ItemType Directory -Force $out | Out-Null
    $Report | Set-Content -Encoding UTF8 (Join-Path $out "$Name.txt")
}
function Invoke-StageSix([string]$Mode) {
    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\deploy\stage06\run.ps1 $Mode
    Confirm-Exit "Stage 6 $Mode"
}
function Invoke-Pki([string]$Mode) {
    Invoke-Docker run --rm --network none --user 0:0 -v "$($Pki):/pki" --entrypoint sh $Edge /opt/flowrun/pki.sh $Mode
}
function Set-Resource {
    $doc = Invoke-Kube create @args --dry-run=client -o json
    $doc | & kubectl @K apply --server-side -f -
    Confirm-Exit 'Kubernetes resource update'
}
function Set-TlsSecret {
    Set-Resource secret tls edge-tls "--cert=$Pki\live\tls.crt" "--key=$Pki\live\tls.key"
}
function Set-Policy([string[]]$Addresses) {
    $lines = @('# Only explicit client addresses are added during verification.')
    foreach ($ip in $Addresses) {
        if ($ip -notmatch '^\d{1,3}(\.\d{1,3}){3}$') { throw 'Expected an IPv4 client address.' }
        $lines += "$ip 1;"
    }
    $lines | Set-Content -Encoding ASCII "$Pki\clients.conf"
    Set-Resource configmap edge-policy "--from-file=$Pki\clients.conf" "--from-file=$Root\gateway\static.conf"
}
function Wait-Edge {
    & kubectl @K rollout status deployment/edge --timeout=100s
    if ($LASTEXITCODE -ne 0) {
        & kubectl @K get pods -o wide
        & kubectl @K logs deployment/edge -c waf --tail=10
        & kubectl @K logs deployment/edge -c frontend --tail=5
        throw 'HTTPS gateway did not become ready.'
    }
}
function Get-CertHash([string]$Path) {
    $cert = New-Object System.Security.Cryptography.X509Certificates.X509Certificate2 -ArgumentList (Resolve-Path $Path).Path
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try { return [BitConverter]::ToString($sha.ComputeHash($cert.RawData)).Replace('-','').ToLowerInvariant() }
    finally { $sha.Dispose(); $cert.Dispose() }
}
function Get-LiveHash {
    $line = Invoke-Kube exec deployment/edge -c waf '--' python3 /opt/flowrun/check.py fingerprint
    if ($line -notmatch '^SHA256=([a-f0-9]{64})$') { throw 'Unexpected certificate result.' }
    return $Matches[1]
}
function Test-Health {
    $value = Invoke-Kube exec deployment/edge -c waf '--' python3 /opt/flowrun/check.py health
    Write-Result $value
}
function Invoke-Rotation {
    if (-not (Test-Path "$Pki\pending.crt")) {
        $old = Get-LiveHash
        if ($old -ne (Get-CertHash "$Pki\live\tls.crt")) { throw 'Unexpected initial certificate.' }
        Invoke-Pki prepare
    }
    $old = Get-CertHash "$Pki\pending.crt"
    $next = Get-CertHash "$Pki\live\tls.crt"
    if ($old -eq $next) { throw 'Rotation did not change the certificate.' }
    Write-Result "Old SHA256=$old"
    Set-TlsSecret
    Write-Host 'Waiting for Kubernetes to update the mounted certificate...'
    $mounted = $false
    foreach ($i in 1..50) {
        $fp = Invoke-Kube exec deployment/edge -c waf '--' openssl x509 -in /tls/tls.crt -noout -fingerprint -sha256
        if (($fp.Split('=')[-1].Replace(':','').ToLowerInvariant()) -eq $next) { $mounted = $true; break }
        Start-Sleep -Seconds 3
    }
    if (-not $mounted) { throw 'TLS secret not projected yet. Retry Rotate.' }
    Invoke-Kube exec deployment/edge -c waf '--' nginx -e stderr -t
    Invoke-Kube exec deployment/edge -c waf '--' nginx -e stderr -s reload
    Start-Sleep -Seconds 2
    $actual = Get-LiveHash
    if ($actual -ne $next) { throw 'Unexpected live fingerprint. Previous certificate has not been revoked.' }
    Write-Result "New SHA256=$actual"
    Test-Health
    Invoke-Pki revoke
    Write-Result 'CRL OK: previous revoked (OpenSSL 23), current valid'
    Save-Results 'rotation'
}
function Test-Client([string]$Name,[string]$Mode) {
    if ($Mode -eq 'rules') {
        $ticket = Invoke-Docker compose exec -T task-api python manage.py test-session
        if (($ticket -isnot [string]) -or ($ticket -cnotmatch '^[A-Za-z0-9_-]{43}$')) { throw 'Viewer session failed.' }
        $lines = $ticket | & kubectl @K exec -i $Name '--' python3 -u /opt/flowrun/check.py rules
        $ticket = $null
        Confirm-Exit 'Viewer and WAF tests'
    } else {
        $lines = Invoke-Kube exec $Name '--' python3 -u /opt/flowrun/check.py $Mode
    }
    foreach ($line in $lines) { Write-Result $line }
}
function Remove-Clients {
    Invoke-Kube delete pod -l flowrun-test=edge --ignore-not-found --timeout=30s
}
function Wait-EdgeClients {
    # Deployment readiness does not test the service route from the client pods.
    # No HTTP request here: preserve all ten slots in each client's rate window.
    $probe = @'
import socket
import ssl
import time

ctx = ssl.create_default_context(cafile='/trust/ca.crt')
ctx.minimum_version = ssl.TLSVersion.TLSv1_2
deadline = time.monotonic() + 45
attempt = 0
while True:
    attempt += 1
    try:
        with socket.create_connection(('edge', 8443), timeout=3) as sock:
            with ctx.wrap_socket(sock, server_hostname='edge') as tls:
                print('service/edge:8443 TLS ready from', tls.getsockname()[0],
                      'via', tls.getpeername()[0], 'attempt', attempt)
        break
    except ssl.SSLCertVerificationError:
        raise
    except OSError as exc:
        if time.monotonic() >= deadline:
            raise SystemExit(f'Cannot reach service/edge:8443: {type(exc).__name__}: {exc}')
        if attempt == 1:
            print('Waiting for service/edge:8443:', type(exc).__name__, flush=True)
        time.sleep(1)
'@
    foreach ($client in $Clients) {
        $probe | & kubectl @K exec -i $client '--' python3 -u -
        Confirm-Exit "TLS route from $client"
    }
}
function Show-EdgeDiagnostics {
    Write-Host 'Edge diagnostics before cleanup'
    & kubectl @K get pods -o wide
    & kubectl @K get service edge -o wide
    & kubectl @K get endpointslices -l 'kubernetes.io/service-name=edge' -o wide
    & kubectl @K logs deployment/edge -c waf --tail=20
}
function Test-Edge {
    Remove-Clients
    try {
        foreach ($client in $Clients) {
            (Get-Content -Raw "$PSScriptRoot\client.yaml").Replace('CLIENT_NAME',$client) | & kubectl @K create -f -
            Confirm-Exit 'Create test client'
        }
        Invoke-Kube wait --for=condition=Ready pod -l flowrun-test=edge --timeout=80s
        $ips = foreach ($client in $Clients) { Invoke-Kube get pod $client -o 'jsonpath={.status.podIP}' }
        if (($ips | Sort-Object -Unique).Count -ne 3) { throw 'Expected three distinct pod IPs.' }
        Set-Policy -Addresses @($ips[0],$ips[1])
        Invoke-Kube rollout restart deployment/edge
        Wait-Edge
        Wait-EdgeClients
        Test-Client 'edge-deny' 'deny'
        Test-Client 'edge-rate' 'rate'
        Test-Client 'edge-good' 'rules'
        Write-Host 'Checking the 60-second window. Please wait 61 seconds.'
        Start-Sleep -Seconds 61
        Test-Client 'edge-rate' 'after'
        $logs = Invoke-Kube logs deployment/edge -c waf --tail=150
        foreach ($id in @('ACL-01','10001','10002','10003')) {
            $needle = if ($id -in @('10002','10003')) { '[id "' + $id + '"]' } else { "rule=$id " }
            $match = $logs | Select-String -SimpleMatch $needle | Select-Object -First 1
            if (-not $match) { throw "Missing WAF log for $id." }
            $safe = ($match.Line -split ', client: ')[0]
            Write-Result $safe
        }
        # Sample before the temporary edge pod is replaced by the normal policy.
        $metrics = Invoke-Kube exec deployment/edge -c frontend '--' wget -qO- http://127.0.0.1:9114/metrics
        foreach ($line in $metrics) {
            if ($line -like 'flowrun_edge_denials_total*') { Write-Result $line }
        }
        foreach ($expected in @('ACL-01"\} [1-9]', '10001"\} [1-9]', 'local_403"\} (?:[2-9]|[1-9][0-9])')) {
            if (-not ($metrics -match $expected)) { throw "Missing denial counter: $expected" }
        }
        Write-Result 'ACL AND WAF OK'
    } catch {
        Show-EdgeDiagnostics
        throw
    } finally {
        # No client address may outlive its test pod in the allow list.
        try {
            Set-Policy -Addresses @()
            Invoke-Kube rollout restart deployment/edge
            Wait-Edge
        } catch {
            & kubectl @K scale deployment/edge --replicas=0
            throw
        } finally { Remove-Clients }
    }
    Test-Health
}
function Test-PublicPorts {
    foreach ($port in @(8000,8080,15672,18080)) {
        $client = New-Object Net.Sockets.TcpClient
        try {
            $open = $false
            try { $client.Connect('127.0.0.1',$port); $open=$true } catch [System.Net.Sockets.SocketException] {}
            if ($open) { throw "Unexpected listener on 127.0.0.1:$port. Close the old port-forward or service." }
        } finally { $client.Dispose() }
    }
    Write-Result 'No localhost listeners on 8000, 8080, 15672, 18080'
}
$nsJson = & kubectl --context docker-desktop get namespace $Ns --ignore-not-found -o json
Confirm-Exit 'Docker Desktop Kubernetes'
$owner = $null
if ($nsJson) { $owner = (($nsJson | ConvertFrom-Json).metadata.labels).'flowrun-stage' }
if ($nsJson -and $owner -ne 's6') { throw 'Unexpected namespace owner.' }
if ($Action -eq 'Open') {
    Invoke-Kube port-forward --address 127.0.0.1 service/edge 8443:8443
    return
}
if ($Action -eq 'Stop') {
    if ($owner -eq 's6') {
        Invoke-Kube delete -f "$PSScriptRoot\edge.yaml" --ignore-not-found --timeout=90s
        Remove-Clients
        Invoke-Kube delete configmap edge-policy edge-trust --ignore-not-found
        Invoke-Kube delete secret edge-tls edge-identity --ignore-not-found
    }
    Invoke-StageSix Stop
    Invoke-Docker compose stop
    return
}
& git check-ignore -q '.secrets/flowrun-edge/ca/ca.key'
if ($LASTEXITCODE -ne 0) { throw 'Make sure .secrets/ is ignored in Git.' }
Write-Result ("FlowRun " + $Action + " " + (Get-Date -Format 'yyyy-MM-dd HH:mm:ss zzz'))
if ($Action -eq 'Rotate') { Invoke-Rotation; return }
if ($Action -eq 'Check') {
    Test-PublicPorts
    Test-Edge
    Save-Results 'checks'
    Write-Host 'CHECK OK. Use Open to forward HTTPS.'
    return
}

Invoke-Docker compose config --quiet
Invoke-Docker build -t $Edge .\gateway
Invoke-Docker build -t flowrun-ui:dec18 .\frontend
Invoke-Docker compose build task-api
New-Item -ItemType Directory -Force $Pki | Out-Null
Invoke-Pki init
Write-Host ("CA SHA256=" + (Get-CertHash "$Pki\public\ca.crt"))
if (-not $owner) {
    & kubectl --context docker-desktop create namespace $Ns
    Confirm-Exit 'Create lab namespace'
    & kubectl --context docker-desktop label namespace $Ns flowrun-stage=s6
    Confirm-Exit 'Label lab namespace'
}
Invoke-Kube delete -f "$PSScriptRoot\edge.yaml" --ignore-not-found --timeout=90s
Invoke-StageSix Stop
# Stop only the two former HTTP services of this project. Keep volumes and the old RabbitMQ container.
$project = ((Invoke-Docker compose config --format json) | ConvertFrom-Json).name
if (-not $project) { throw 'Missing Compose project name.' }
foreach ($svc in @('gateway','frontend')) {
    $ids = Invoke-Docker ps -q --filter "label=com.docker.compose.project=$project" --filter "label=com.docker.compose.service=$svc"
    foreach ($container in $ids) { Invoke-Docker stop $container }
}
Invoke-Docker compose up -d --wait --wait-timeout 300
Invoke-Docker compose exec task-api python manage.py setup
Invoke-Docker compose exec -T task-api python verify_rbac.py
Test-PublicPorts
Set-Resource secret generic edge-identity "--from-file=token=$Pki\ca\token" "--from-file=edge.conf=$Pki\ca\edge.conf"
Set-Resource configmap edge-trust "--from-file=ca.crt=$Pki\public\ca.crt"
Set-TlsSecret
Set-Policy -Addresses @()
Invoke-StageSix Start
Invoke-Kube apply -f "$PSScriptRoot\edge.yaml"
Wait-Edge
Test-Health
if ((Test-Path "$Pki\pending.crt") -or -not (Test-Path "$Pki\previous.crt")) {
    Invoke-Rotation
}
Test-Edge
Write-Result 'STAGE 7 TLS + STAGE 8 WAF OK'
Save-Results 'start'
Write-Host 'Open https://127.0.0.1:8443 after configuring local trust. Leave this terminal open. Ctrl+C ends forwarding.'
Invoke-Kube port-forward --address 127.0.0.1 service/edge 8443:8443
