param(
    [ValidateSet('start', 'stop', 'status', 'help')]
    [string]$Action = 'status',
    [string]$Model
)

$ErrorActionPreference = 'Stop'
$root = $PSScriptRoot
$config = Join-Path $root 'litellm.yaml'
$logDirectory = Join-Path $root 'logs'
$keyFile = Join-Path $env:LOCALAPPDATA 'CyberFrost35B\gateway-key.txt'

function Read-ModelRoutes {
    $python = Join-Path $root 'gateway-venv313\Scripts\python.exe'
    $readConfig = @'
import json
import sys
import yaml
from urllib.parse import urlsplit

with open(sys.argv[1], encoding="utf-8") as source:
    config = yaml.safe_load(source)

routes = []
for entry in config["model_list"]:
    params = entry["litellm_params"]
    endpoint = urlsplit(params.get("api_base") or "")
    local_port = endpoint.port if endpoint.hostname in ("127.0.0.1", "localhost") else None
    routes.append({
        "Name": entry["model_name"],
        "Upstream": params["model"].split("/", 1)[-1],
        "Port": local_port,
    })
print(json.dumps(routes))
'@
    $routeJson = & $python -c $readConfig $config
    if ($LASTEXITCODE -ne 0) { throw "Could not read routes from $config." }
    $routeJson | ConvertFrom-Json
}

function Get-ManagedBackends($Routes) {
    $definitions = Get-Content -LiteralPath (Join-Path $root 'local-backends.json') -Raw | ConvertFrom-Json
    foreach ($definition in $definitions) {
        $matches = @($Routes | Where-Object Port -eq $definition.Port)
        if (-not $matches) { continue }
        @{
            Name = ($matches.Name | Sort-Object -Unique) -join ', '
            LogName = "backend-$($definition.Port)"
            Port = $definition.Port
            Script = $definition.Script
            Executable = [IO.Path]::GetFullPath((Join-Path $root $definition.Executable))
            RuntimeExecutable = if ($definition.RuntimeExecutable) {
                [IO.Path]::GetFullPath($definition.RuntimeExecutable, $root)
            }
            ProcessFilter = ($definition.ProcessNames | ForEach-Object { "Name = '$_'" }) -join ' OR '
            CommandPath = [IO.Path]::GetFullPath((Join-Path $root $definition.CommandPath))
            ModelId = $definition.ModelId
            ExclusiveGroup = $definition.ExclusiveGroup
            ExpectedModels = @($matches.Upstream | Sort-Object -Unique)
        }
    }
}

function Test-ServiceProcess($Service, $Process) {
    if (-not $Process.CommandLine) { return $false }
    $command = $Process.CommandLine.Replace('/', '\')
    $comparison = [StringComparison]::OrdinalIgnoreCase
    return $command.Contains($Service.CommandPath, $comparison) -and (
        $Process.ExecutablePath -eq $Service.Executable -or
        ($Service.RuntimeExecutable -and $Process.ExecutablePath -eq $Service.RuntimeExecutable) -or
        $command.Contains($Service.Executable, $comparison)
    )
}

function Get-ServiceProcesses($Service) {
    Get-CimInstance Win32_Process -Filter $Service.ProcessFilter |
        Where-Object { Test-ServiceProcess $Service $_ }
}

function Get-ServiceState($Service) {
    $processes = @(Get-ServiceProcesses $Service)
    $listeners = @(Get-NetTCPConnection -State Listen -LocalPort $Service.Port -ErrorAction SilentlyContinue)
    if ($listeners | Where-Object { $_.LocalAddress -ne '127.0.0.1' -or $_.OwningProcess -notin $processes.ProcessId }) {
        return @{ State = 'port conflict' }
    }
    if (-not $listeners) {
        $state = if ($processes) { 'starting' } else { 'stopped' }
        return @{ State = $state }
    }

    $url = "http://127.0.0.1:$($Service.Port)/v1"
    try {
        $key = (Get-Content -LiteralPath $keyFile -Raw).Trim()
        $response = Invoke-RestMethod -Uri "$url/models" -Headers @{ Authorization = "Bearer $key" } -TimeoutSec 3
        if (-not @($Service.ExpectedModels | Where-Object { $_ -notin $response.data.id }).Count) {
            return @{ State = 'running'; Pid = $listeners[0].OwningProcess; Url = $url }
        }
        if ($Service.Name -eq 'LiteLLM' -and $response.object -eq 'list') {
            return @{ State = 'route list differs from config'; Pid = $listeners[0].OwningProcess }
        }
    } catch {
        # A bound port can precede model readiness.
    }
    return @{ State = 'not ready'; Pid = $listeners[0].OwningProcess }
}

function Show-Status {
    $rows = @(
        [pscustomobject]@{ Name = 'Service / model'; Status = 'Status'; Pid = 'PID'; Endpoint = 'Endpoint' }
        foreach ($service in $services) {
            $state = Get-ServiceState $service
            [pscustomobject]@{ Name = $service.Name; Status = $state.State; Pid = [string]$state.Pid; Endpoint = $state.Url }
        }
        foreach ($route in $unmanagedRoutes) {
            [pscustomobject]@{ Name = $route.Name; Status = 'configured route (backend unmanaged)'; Pid = ''; Endpoint = '' }
        }
    )
    $nameWidth = ($rows.Name | Measure-Object -Property Length -Maximum).Maximum
    $statusWidth = ($rows.Status | Measure-Object -Property Length -Maximum).Maximum
    $pidWidth = ($rows.Pid | Measure-Object -Property Length -Maximum).Maximum
    $format = "{0,-$nameWidth}  {1,-$statusWidth}  {2,$pidWidth}  {3}"
    foreach ($row in $rows) {
        ($format -f $row.Name, $row.Status, $row.Pid, $row.Endpoint).TrimEnd()
    }
}

function Stop-LocalService($Service) {
    $listeners = @(Get-NetTCPConnection -State Listen -LocalPort $Service.Port -ErrorAction SilentlyContinue)
    $processes = @(Get-ServiceProcesses $Service)
    # Stop the listener first so wrappers can exit before checking their IDs.
    foreach ($process in ($processes | Sort-Object { $_.ProcessId -in $listeners.OwningProcess } -Descending)) {
        $current = Get-CimInstance Win32_Process -Filter "ProcessId = $($process.ProcessId)"
        if ($current -and $current.CreationDate -eq $process.CreationDate -and (Test-ServiceProcess $Service $current)) {
            try {
                Stop-Process -Id $process.ProcessId -ErrorAction Stop
            } catch {
                if (Get-Process -Id $process.ProcessId -ErrorAction SilentlyContinue) { throw }
            }
        }
    }
}

if ($Action -eq 'help') {
    Write-Output 'Usage: local-gateway [start|stop|status] [model]'
    Write-Output 'Specify a model to load or unload it. With multiple models, start alone starts only LiteLLM.'
    exit 0
}

$mutex = [Threading.Mutex]::new($false, 'Local\CyberFrost35B-GatewayControl')
$locked = $false
try {
    try { $locked = $mutex.WaitOne(0) } catch [Threading.AbandonedMutexException] { $locked = $true }
    if (-not $locked -and $Action -ne 'status') { throw 'Another local-gateway operation is in progress.' }

    $allRoutes = @(Read-ModelRoutes)
    $selectedRoutes = if ($Model) { @($allRoutes | Where-Object Name -eq $Model) } else { $allRoutes }
    if ($Model -and -not $selectedRoutes) { throw "No LiteLLM model matches '$Model'." }
    $allBackends = @(Get-ManagedBackends $allRoutes)
    $backends = @($allBackends | Where-Object Port -in $selectedRoutes.Port)
    $unmanagedRoutes = @($selectedRoutes | Where-Object { $_.Port -notin $backends.Port })
    if ($Model -and $Action -in 'start','stop' -and $unmanagedRoutes) {
        throw "$Model is routed by LiteLLM but has no registered local backend to $Action."
    }
    $gateway = @{
        Name = 'LiteLLM'
        LogName = 'LiteLLM'
        Port = 4001
        Script = 'Start-Gateway.ps1'
        Executable = Join-Path $root 'gateway-venv313\Scripts\litellm.exe'
        ProcessFilter = "Name = 'python.exe' OR Name = 'litellm.exe'"
        CommandPath = $config
        ExpectedModels = @($allRoutes.Name | Sort-Object -Unique)
    }
    $services = $backends + @($gateway)

    switch ($Action) {
        'start' {
            $toStart = if (-not $Model -and $allBackends.Count -gt 1) { @($gateway) } else { $services }
            foreach ($service in $toStart) {
                if ((Get-ServiceState $service).State -eq 'port conflict') {
                    throw "Port $($service.Port) is occupied by another process."
                }
                if ($service.ExclusiveGroup) {
                    foreach ($peer in ($allBackends | Where-Object { $_.ExclusiveGroup -eq $service.ExclusiveGroup -and $_.Port -ne $service.Port })) {
                        if (Get-ServiceProcesses $peer) {
                            throw "$($peer.Name) is already loaded. Run local-gateway stop $($peer.ModelId) first."
                        }
                    }
                }
            }
            $launched = @()
            try {
                foreach ($service in $toStart) {
                    $state = (Get-ServiceState $service).State
                    if ($state -eq 'running') { continue }
                    if ($state -eq 'route list differs from config') {
                        Write-Output 'Reloading LiteLLM to apply the configured routes...'
                        Stop-LocalService $service
                        $state = (Get-ServiceState $service).State
                        if ($state -ne 'stopped') { throw 'The previous LiteLLM process is still running.' }
                    }
                    if ($state -eq 'stopped') {
                        New-Item -ItemType Directory -Path $logDirectory -Force | Out-Null
                        $log = Join-Path $logDirectory "$($service.LogName)-$(Get-Date -Format yyyyMMdd-HHmmss)"
                        $scriptPath = Join-Path $root $service.Script
                        Write-Output "Starting $($service.Name)..."
                        $launchArgs = @('-NoLogo', '-NoProfile', '-File', ('"' + $scriptPath + '"'))
                        if ($service.ModelId) { $launchArgs += @('-ModelId', $service.ModelId) }
                        $launcher = Start-Process -FilePath (Join-Path $PSHOME 'pwsh.exe') `
                            -ArgumentList $launchArgs `
                            -WorkingDirectory $root -WindowStyle Hidden -PassThru `
                            -RedirectStandardOutput "$log.out.log" -RedirectStandardError "$log.err.log"
                        $launched += $service
                    } else {
                        $launcher = $null
                    }

                    $deadline = [datetime]::UtcNow.AddSeconds(90)
                    do {
                        Start-Sleep -Milliseconds 800
                        $state = (Get-ServiceState $service).State
                        if ($state -eq 'running') { break }
                        if ($state -eq 'port conflict' -or ($launcher -and $launcher.HasExited) -or [datetime]::UtcNow -ge $deadline) {
                            throw "$($service.Name) failed to become ready. See $logDirectory."
                        }
                    } while ($true)
                }
            } catch {
                [array]::Reverse($launched)
                foreach ($service in $launched) { Stop-LocalService $service }
                throw
            }
        }
        'stop' {
            if (-not $Model) { Stop-LocalService $gateway }
            foreach ($service in $backends) { Stop-LocalService $service }
        }
    }
    Show-Status
} catch {
    [Console]::Error.WriteLine($_.Exception.Message)
    exit 1
} finally {
    if ($locked) { $mutex.ReleaseMutex() }
    $mutex.Dispose()
}
