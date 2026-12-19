# Run from the FlowRun project root. Only static.conf is patched.
$ErrorActionPreference='Stop'
$k=@('--context=docker-desktop','-n','flowrun-s6')
$execArgs=@('exec','deployment/edge','-c','frontend','--')
$path=(Resolve-Path '.\gateway\static.conf').Path
$utf=[Text.UTF8Encoding]::new($false)
$original=[IO.File]::ReadAllText($path)
$cm=kubectl @k get configmap edge-policy -o json | ConvertFrom-Json
if ($LASTEXITCODE -ne 0) { throw 'Cannot read edge-policy' }
function Normalize-Text([string]$s) { return $s.Replace("`r`n","`n").TrimEnd() }
$cfg=Normalize-Text $original
if ($cfg -notmatch 'listen\s+127\.0\.0\.1:8181;' -or $cfg -notmatch '127\.0\.0\.1:8082') { throw 'Check frontend ports in static.conf' }
if (!$cfg.Contains('log_format flowrun_ui ')) {
    $cfg=$cfg.Replace('http {',('http {'+"`n"+'    log_format flowrun_ui ''frontend method=$request_method status=$status'';'))
    $cfg=$cfg.Replace('listen 127.0.0.1:8181;',('listen 127.0.0.1:8181;'+"`n"+'        access_log /dev/stdout flowrun_ui;'))
}
if (!$cfg.Contains('access_log /dev/stdout flowrun_ui;')) { throw 'Unexpected frontend configuration' }
$live=Normalize-Text $cm.data.'static.conf'
if ($live -cne (Normalize-Text $original) -and $live -cne $cfg) { throw 'Local and live configurations differ. No change made.' }
$cfg+="`n"
$cfg | kubectl @k exec -i deployment/edge -c frontend -- sh -ec 'cat > /tmp/flowrun-check.conf && nginx -e stderr -t -c /tmp/flowrun-check.conf'
if ($LASTEXITCODE -ne 0) { throw 'NGINX test failed. No changes applied.' }
$tmp=New-TemporaryFile
try {
    $patch=@{metadata=@{resourceVersion=$cm.metadata.resourceVersion};data=@{'static.conf'=$cfg}} | ConvertTo-Json -Depth 5
    [IO.File]::WriteAllText($tmp.FullName,$patch,$utf)
    kubectl @k patch configmap edge-policy --type merge --patch-file $tmp.FullName
    if ($LASTEXITCODE -ne 0) { throw 'ConfigMap patch failed' }
    [IO.File]::WriteAllText($path,$cfg,$utf)
} finally { Remove-Item -LiteralPath $tmp.FullName }
for ($i=0;$i -lt 36;$i++) {
    $current=kubectl @k @execArgs cat /policy/static.conf
    if ($LASTEXITCODE -eq 0 -and (Normalize-Text ($current -join "`n")) -ceq (Normalize-Text $cfg)) { break }
    Start-Sleep -Seconds 5
}
if ($i -eq 36) { throw 'Waiting for ConfigMap timed out. No reload.' }
kubectl @k @execArgs nginx -e stderr -t -c /policy/static.conf
if ($LASTEXITCODE -ne 0) { throw 'Live configuration test failed' }
kubectl @k @execArgs nginx -e stderr -c /policy/static.conf -s reload
if ($LASTEXITCODE -ne 0) { throw 'NGINX reload failed' }
Start-Sleep -Seconds 2
kubectl @k @execArgs wget -qO /dev/null http://127.0.0.1:8181/
if ($LASTEXITCODE -ne 0) { throw 'Frontend request failed' }
kubectl @k logs deployment/edge -c frontend --tail=10 | Select-String 'frontend method=GET status=200'
