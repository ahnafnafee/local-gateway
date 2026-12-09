param(
    [Parameter(Mandatory)][string]$ModelId
)

$ErrorActionPreference = 'Stop'
$backends = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'local-backends.json') -Raw | ConvertFrom-Json
$backend = $backends | Where-Object ModelId -eq $ModelId
if (-not $backend -or $backend.Script -ne 'Start-OXR.ps1') { throw "Unknown OXR model '$ModelId'." }

$python = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot $backend.Executable))
$server = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot $backend.CommandPath))
$weights = Join-Path (Split-Path -Parent $server) 'model/model.safetensors'
$keyFile = Join-Path $env:LOCALAPPDATA 'CyberFrost35B/gateway-key.txt'
if ((Get-Item -LiteralPath $weights).Length -ne $backend.ModelBytes) {
    throw "The pinned checkpoint for '$ModelId' is incomplete."
}

$env:HF_HUB_OFFLINE = '1'
$env:PYTHONIOENCODING = 'utf-8'
& $python $server --port $backend.Port --api-key-file $keyFile
exit $LASTEXITCODE
