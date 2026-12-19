# Keep this window open. The HTTPS UI (8443) is managed by stage08.
$ErrorActionPreference = 'Stop'
$kubectl = (Get-Command kubectl -CommandType Application).Source
$routes = @(
    @{Deploy='api-a'; Ports=@('19101:9103')},
    @{Deploy='api-b'; Ports=@('19102:9103')},
    @{Deploy='edge'; Ports=@('19113:9113','19114:9114')},
    @{Deploy='api-balancer'; Ports=@('18405:8405')}
)
$k = @('--context','docker-desktop','--namespace','flowrun-s6')
& $kubectl @k get deployments api-a api-b api-balancer edge
if ($LASTEXITCODE -ne 0) { throw 'Start stage08 first.' }
foreach ($route in $routes) {
    foreach ($pair in $route.Ports) {
        $port = [int]($pair.Split(':')[0])
        $test = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, $port)
        try { $test.Start() }
        catch { throw "Local port $port in use. Close the old port-forward and retry." }
        finally { $test.Stop() }
    }
}
Write-Host 'Monitoring only on 127.0.0.1. Ctrl+C stops these four forwards.'
try {
    while ($true) {
        foreach ($route in $routes) {
            if ($route.Process -and !$route.Process.HasExited) { continue }
            $params = $k + @('port-forward','--address','127.0.0.1',("deployment/" + $route.Deploy)) + $route.Ports
            Write-Host ("Forwarding " + $route.Deploy + " " + ($route.Ports -join " "))
            $route.Process = Start-Process -FilePath $kubectl -ArgumentList $params -NoNewWindow -PassThru
        }
        Start-Sleep -Seconds 4
    }
} finally {
    foreach ($route in $routes) {
        if ($route.Process -and !$route.Process.HasExited) {
            $route.Process.Kill()
        }
    }
}
