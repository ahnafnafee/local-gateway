$ErrorActionPreference = 'Stop'
$env:LITELLM_LOCAL_MODEL_COST_MAP = 'True'
$env:LITELLM_MODE = 'PRODUCTION'
$env:PYTHONIOENCODING = 'utf-8'
$keyDirectory = Join-Path $env:LOCALAPPDATA 'CyberFrost35B'
$keyFile = Join-Path $keyDirectory 'gateway-key.txt'
New-Item -ItemType Directory -Force -Path $keyDirectory | Out-Null
if (-not (Test-Path -LiteralPath $keyFile)) {
    $key = 'sk-' + [Convert]::ToHexString([Security.Cryptography.RandomNumberGenerator]::GetBytes(32)).ToLowerInvariant()
    New-Item -ItemType File -Path $keyFile -Value $key | Out-Null
}
$env:LITELLM_MASTER_KEY = (Get-Content -LiteralPath $keyFile -Raw).Trim()
$config = Join-Path $PSScriptRoot 'litellm.yaml'
$gateway = Join-Path $PSScriptRoot 'gateway-venv313/Scripts/litellm.exe'
& $gateway --config $config --host 127.0.0.1 --port 4001
exit $LASTEXITCODE
