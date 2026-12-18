param([ValidateSet("Start","Check","Open","Stop","Failover","Load")][string]$Action="Start")
$ErrorActionPreference = 'Stop'
$Root = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
Set-Location $Root
$Ns = 'flowrun-s6'
$Bridge = 'flowrun-s6-bridge'
$Relay = 'flowrun-s6-relay'
$Tls = Join-Path $Root '.secrets\flowrun-s6'
$K = @('--context','docker-desktop','--namespace',$Ns)
function Assert-StageCommand([string]$Step) {
    if ($LASTEXITCODE -ne 0) { throw "Stage 6 failed at $Step (exit $LASTEXITCODE)." }
}
function Invoke-StageKubectl {
    & kubectl @K @args
    Assert-StageCommand "kubectl $($args[0])"
}
function Invoke-StageDocker {
    & docker @args
    Assert-StageCommand "docker $($args[0])"
}
function Remove-StageRelay {
    $id = Invoke-StageDocker ps -aq --filter ('name=^/' + $Relay + '$') --filter 'label=flowrun.stage=06'
    if ($id) { Invoke-StageDocker rm -f $id }
}
function Remove-StageBridge {
    $id = Invoke-StageDocker ps -aq --filter ('name=^/' + $Bridge + '$') --filter "label=flowrun.stage=06"
    if ($id) { Invoke-StageDocker rm -f $id }
}
function Wait-StageDeployments {
    foreach ($name in @('api-a','api-b','api-balancer')) {
        & kubectl @K rollout status "deployment/$name" --timeout=100s
        if ($LASTEXITCODE -ne 0) {
            & kubectl @K get pods -o wide
            & kubectl @K get events --sort-by=.metadata.creationTimestamp | Select-Object -Last 10
            if ($name -ne 'api-balancer') {
                & kubectl @K logs "deployment/$name" -c check-data --tail=5
                & kubectl @K logs "deployment/$name" -c tunnel --tail=5
            }
            throw "Deployment not ready: $name"
        }
    }
}
# Only send the short-lived viewer token on standard input.
$TestReader = 'import sys; token=sys.stdin.readline().strip(); exec(sys.stdin.read())'
function Get-StageTestInput([string]$FileName) {
    $ticket = Invoke-StageDocker compose exec -T task-api python manage.py test-session
    if (($ticket -isnot [string]) -or ($ticket -cnotmatch '^[A-Za-z0-9_-]{43}$')) {
        throw 'Cannot get viewer session. Run the RBAC setup first.'
    }
    $ticket
    Get-Content -Raw (Join-Path $PSScriptRoot $FileName)
}
function Test-StageBackends {
    Invoke-StageKubectl get pods -o wide
    foreach ($n in @("api-a","api-b")) {
        Write-Host "Testing $n"
        Get-Content -Raw "$PSScriptRoot\dbcheck.py" | & kubectl @K exec -i "deployment/$n" -c api -- python -
        Assert-StageCommand "$n data"
    }
    Start-Sleep -Seconds 3
    Get-StageTestInput 'smoke.py' | & kubectl @K exec -i deployment/api-a -c api -- python -c $TestReader
    Assert-StageCommand 'HTTP round robin'
}
if ($Action -eq 'Stop') {
    $owned = & kubectl --context docker-desktop get namespace $Ns --ignore-not-found -o 'jsonpath={.metadata.labels.flowrun-stage}'
    Assert-StageCommand 'namespace lookup'
    if ($owned -eq 's6') {
        Invoke-StageKubectl delete -f "$PSScriptRoot\stack.yaml" --ignore-not-found --timeout=90s
        Invoke-StageKubectl delete pod flowrun-path-check --ignore-not-found --timeout=10s
        Invoke-StageKubectl delete secret api-db bridge-client --ignore-not-found
        Invoke-StageKubectl delete configmap configs --ignore-not-found
    }
    Remove-StageRelay
    Remove-StageBridge
    Write-Host 'Stage 6 stopped. Original Compose services are unchanged.'
    return
}
if ($Action -eq 'Open') {
    Invoke-StageKubectl port-forward --address 127.0.0.1 service/edge 8443:8443
    return
}
if ($Action -eq 'Load') {
    $job = 'read-test-' + (Get-Date -Format 'HHmmss')
    Get-StageTestInput 'load.py' | & kubectl @K run $job --restart=Never --rm -i --image=flowrun-task-api:s6 --image-pull-policy=Never --command -- python -c $TestReader
    Assert-StageCommand 'HTTP load test'
    return
}
if ($Action -eq 'Check') { Test-StageBackends; return }
if ($Action -eq 'Failover') {
    Test-StageBackends
    try {
        Invoke-StageKubectl scale deployment/api-a --replicas=0
        Invoke-StageKubectl rollout status deployment/api-a --timeout=60s
        Start-Sleep -Seconds 7
        Get-StageTestInput 'single.py' | & kubectl @K exec -i deployment/api-b -c api -- python -c $TestReader
        Assert-StageCommand 'surviving API'
    } finally {
        Invoke-StageKubectl scale deployment/api-a --replicas=1
        Wait-StageDeployments
    }
    Test-StageBackends
    return
}
if (-not (Test-Path '.\docker-compose.yml')) { throw 'Extract deploy into the FlowRun project root.' }
Invoke-StageKubectl get nodes
$api = Invoke-StageDocker compose ps -q task-api
if (-not $api) { throw 'Start the original Compose stack first.' }
$info = (Invoke-StageDocker inspect --format '{{json .NetworkSettings.Networks}}' $api) | ConvertFrom-Json
if ($info.'flowrun-app'.IPAddress -ne '172.28.20.10' -or $info.'flowrun-data'.IPAddress -ne '172.28.30.10') { throw 'Task API addresses differ from the expected Compose configuration.' }
foreach ($netTest in @(@('postgres-firewall','172.28.30.100'),@('redis','172.28.30.101'))) {
    $cid = Invoke-StageDocker compose ps -q ($netTest[0])
    $net = (Invoke-StageDocker inspect --format '{{json .NetworkSettings.Networks}}' $cid) | ConvertFrom-Json
    if ($net.'flowrun-data'.IPAddress -ne $netTest[1]) { throw "Unexpected IP for $($netTest[0])" }
}
& git check-ignore -q -- .secrets/flowrun-s6/server/server.pem
if ($LASTEXITCODE -ne 0) { throw 'Add .secrets/ to .gitignore before starting.' }
$owned = & kubectl --context docker-desktop get namespace $Ns --ignore-not-found -o 'jsonpath={.metadata.labels.flowrun-stage}'
Assert-StageCommand 'namespace lookup'
if (-not $owned) {
    & kubectl --context docker-desktop create namespace $Ns
    Assert-StageCommand 'new dedicated namespace'
    & kubectl --context docker-desktop label namespace $Ns flowrun-stage=s6
    Assert-StageCommand 'label namespace'
} elseif ($owned -ne 's6') { throw 'Namespace not managed by this script.' }
$apiImage = Invoke-StageDocker inspect --format '{{.Image}}' $api
$proxy = Invoke-StageDocker compose ps -q rabbitmq-proxy
$proxyImage = Invoke-StageDocker inspect --format '{{.Image}}' $proxy
Invoke-StageDocker tag $apiImage flowrun-task-api:s6
Invoke-StageDocker tag $proxyImage flowrun-haproxy:s6
New-Item -ItemType Directory -Force $Tls | Out-Null
if (-not (Test-Path "$Tls\ready")) {
    $pg = Invoke-StageDocker compose ps -q postgres-1
    $pgImage = Invoke-StageDocker inspect --format '{{.Image}}' $pg
    Get-Content -Raw "$PSScriptRoot\certs.sh" | & docker run --rm -i --network none --user 0:0 --entrypoint sh -v "${Tls}:/out" $pgImage -c "tr -d '\r' | sh -e"
    Assert-StageCommand 'local TLS certificates'
}
$cfg = "${PSScriptRoot}:/conf:ro"
$server = "$Tls\server:/tls:ro"
$client = "$Tls\client:/tls:ro"
foreach ($case in @(@('bridge',$server),@('tunnel',$client))) {
    $file = '/conf/' + $case[0] + '.cfg'
    Invoke-StageDocker run --rm --network "container:$api" --user 0:0 -v $cfg -v ($case[1]) --entrypoint haproxy flowrun-haproxy:s6 -c -f $file
}
Invoke-StageDocker run --rm -e EDGE_KEY=validationonly --add-host api-a.flowrun-s6.svc.cluster.local:127.0.0.1 --add-host api-b.flowrun-s6.svc.cluster.local:127.0.0.1 -v $cfg --entrypoint haproxy flowrun-haproxy:s6 -c -f /conf/http.cfg
Invoke-StageDocker run --rm --network none -v $cfg --entrypoint haproxy flowrun-haproxy:s6 -c -f /conf/relay.cfg
Remove-StageRelay
Remove-StageBridge
Invoke-StageDocker run -d --name $Bridge --label flowrun.stage=06 --network "container:$api" --user 0:0 --cap-drop ALL --security-opt no-new-privileges -v $cfg -v $server --entrypoint haproxy flowrun-haproxy:s6 -W -db -f /conf/bridge.cfg
$settings = Get-Content -Raw "$PSScriptRoot\credentials.py" | & docker compose exec -T task-api python -
Assert-StageCommand 'read current environment'
$settings | & kubectl @K apply --server-side -f -
$settings = $null
Assert-StageCommand 'API secret'
$clientData = & kubectl @K create secret generic bridge-client "--from-file=$Tls\client" --dry-run=client -o json
Assert-StageCommand 'compose TLS secret'
$clientData | & kubectl @K apply --server-side -f -
$clientData = $null
Assert-StageCommand 'TLS secret'
$running = Invoke-StageDocker inspect --format '{{.State.Running}}' $Bridge
if ($running -ne 'true') {
    & docker logs --tail 12 $Bridge
    throw 'TLS bridge stopped'
}
# Only the encrypted streams are relayed. No raw database port is published.
Invoke-StageDocker run -d --name $Relay --label flowrun.stage=06 --network flowrun-app --cap-drop ALL --security-opt no-new-privileges -p 127.0.0.1:15432:15432 -p 127.0.0.1:16379:16379 -v $cfg --entrypoint haproxy flowrun-haproxy:s6 -W -db -f /conf/relay.cfg
Invoke-StageKubectl delete pod flowrun-path-check --ignore-not-found --timeout=15s
Invoke-StageKubectl create -f "$PSScriptRoot\probe.yaml"
try {
    Invoke-StageKubectl wait --for=condition=Ready pod/flowrun-path-check --timeout=35s
    $result = Get-Content -Raw "$PSScriptRoot\probe.py" | & kubectl @K exec -i flowrun-path-check -- python -
    $probeCode = $LASTEXITCODE
    $result | ForEach-Object { Write-Host $_ }
    if ($probeCode -ne 0) {
        & docker logs --tail 8 $Bridge
        & docker logs --tail 8 $Relay
        throw 'No working bridge route. Send the FAIL lines.'
    }
} finally {
    & kubectl @K delete pod flowrun-path-check --ignore-not-found --timeout=15s
}
if ($result -contains 'ROUTE=direct') {
    $tunnel = 'tunnel.cfg'
    Remove-StageRelay
} elseif ($result -contains 'ROUTE=host') {
    $tunnel = 'tunnel-host.cfg'
} else { throw 'No valid route selected' }
$config = & kubectl @K create configmap configs "--from-file=$PSScriptRoot\http.cfg" "--from-file=tunnel.cfg=$PSScriptRoot\$tunnel" "--from-file=$PSScriptRoot\dbcheck.py" --dry-run=client -o json
Assert-StageCommand 'read configs'
$config | & kubectl @K apply -f -
Assert-StageCommand 'config map'
$existing = Invoke-StageKubectl get deployment api-a --ignore-not-found -o name
Invoke-StageKubectl apply -f "$PSScriptRoot\stack.yaml"
if ($existing) { Invoke-StageKubectl rollout restart deployment/api-a deployment/api-b deployment/api-balancer }
Wait-StageDeployments
Test-StageBackends
Write-Host 'STAGE 6 SMOKE OK'
