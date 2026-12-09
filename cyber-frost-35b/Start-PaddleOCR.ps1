param(
    [Parameter(Mandatory)][string]$ModelId
)

$ErrorActionPreference = 'Stop'
$backends = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'local-backends.json') -Raw | ConvertFrom-Json
$backend = $backends | Where-Object ModelId -eq $ModelId
if (-not $backend -or -not $backend.ProjectorPath) { throw "Unknown PaddleOCR model '$ModelId'." }

$model = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot $backend.CommandPath))
$projector = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot $backend.ProjectorPath))
$server = Join-Path $PSScriptRoot $backend.Executable
$keyFile = Join-Path $env:LOCALAPPDATA 'CyberFrost35B/gateway-key.txt'
if ((Get-Item -LiteralPath $model).Length -ne $backend.ModelBytes -or
    (Get-Item -LiteralPath $projector).Length -ne $backend.ProjectorBytes) {
    throw "The pinned GGUF download for '$ModelId' is incomplete."
}

& $server --model $model --mmproj $projector --alias $ModelId `
    --host 127.0.0.1 --port $backend.Port --api-key-file $keyFile `
    --ctx-size 16384 --parallel 1 --n-gpu-layers all --no-ui
exit $LASTEXITCODE
