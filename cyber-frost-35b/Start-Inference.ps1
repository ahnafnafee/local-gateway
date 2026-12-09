param(
    [ValidateRange(0,8192)][int]$ExpertCacheMiB = 2048,
    [ValidateRange(0,1)][double]$ExpertCpuShare = 0.85,
    [ValidateRange(1,40)][int]$CpuExpertLayers = 40,
    [ValidateRange(128,2048)][int]$MicroBatch = 512,
    [ValidateRange(1,32)][int]$DecodeThreads = 8,
    [ValidateRange(1,32)][int]$PrefillThreads = 16,
    [ValidateRange(0,3)][int]$DraftTokens = 2,
    [ValidateSet('mmap','none')][string]$LoadMode = 'mmap',
    [ValidateRange(131072,262144)][int]$Context = 131072,
    [string]$ModelId = 'cyber-frost-35b'
)
$ErrorActionPreference = 'Stop'
$backends = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'local-backends.json') -Raw | ConvertFrom-Json
$backend = $backends | Where-Object ModelId -eq $ModelId
if (-not $backend) { throw "Unknown local model '$ModelId'." }
if ($backend.ExclusiveGroup) {
    foreach ($peer in ($backends | Where-Object { $_.ExclusiveGroup -eq $backend.ExclusiveGroup -and $_.Port -ne $backend.Port })) {
        $listener = Get-NetTCPConnection -LocalAddress '127.0.0.1' -LocalPort $peer.Port -State Listen -ErrorAction SilentlyContinue
        if ($listener) { throw "Port $($peer.Port) is in use. Stop $($peer.ModelId) before loading $ModelId." }
    }
}
$model = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot $backend.CommandPath))
$server = Join-Path $PSScriptRoot $backend.Executable
$keyFile = Join-Path $env:LOCALAPPDATA 'CyberFrost35B/gateway-key.txt'
if ((Get-Item -LiteralPath $model).Length -ne $backend.ModelBytes) {
    throw "The pinned GGUF download for '$ModelId' is incomplete."
}
if (-not $PSBoundParameters.ContainsKey('MicroBatch') -and $null -ne $backend.DefaultMicroBatch) {
    $MicroBatch = [int]$backend.DefaultMicroBatch
}
if (-not $PSBoundParameters.ContainsKey('ExpertCpuShare') -and $null -ne $backend.DefaultExpertCpuShare) {
    $ExpertCpuShare = [double]$backend.DefaultExpertCpuShare
}
if ($backend.AdaptiveVram) {
    $freeMiB = 0
    $nvidiaSmi = Get-Command nvidia-smi.exe -ErrorAction SilentlyContinue
    if ($nvidiaSmi) {
        $reading = & $nvidiaSmi.Source --id=0 --query-gpu=memory.free --format=csv,noheader,nounits 2>$null
        if ($LASTEXITCODE -eq 0) { [void][int]::TryParse("$reading".Trim(), [ref]$freeMiB) }
    }
    if (-not $PSBoundParameters.ContainsKey('DraftTokens') -and $freeMiB -lt 5700) {
        $DraftTokens = 0
    }
    if (-not $PSBoundParameters.ContainsKey('MicroBatch') -and $freeMiB -lt 6800) {
        $MicroBatch = 512
    }
    if (-not $PSBoundParameters.ContainsKey('ExpertCacheMiB')) {
        # Reserve space for dense weights, 128K KV, compute buffers, and other GPU use.
        $reserveMiB = if ($DraftTokens -gt 0) { 5700 } else { 5100 }
        $cacheMiB = [math]::Floor(($freeMiB - $reserveMiB) / 256) * 256
        $ExpertCacheMiB = [int][math]::Clamp($cacheMiB, 0.0, 2048.0)
    }
    "Launching $ModelId with microbatch $MicroBatch, expert CPU share $ExpertCpuShare, $ExpertCacheMiB MiB expert cache, and MTP depth $DraftTokens."
}
$serverArgs = @(
    '-m', $model, '--alias', $ModelId,
    '--host', '127.0.0.1', '--port', $backend.Port, '--api-key-file', $keyFile,
    '-c', $Context, '-np', '1', '--no-context-shift',
    '-dev', 'CUDA0', '-ngl', 'all', '--fit', 'off',
    '-ncmoe', $CpuExpertLayers, '-ot', 'per_layer_token_embd=CPU',
    '--load-mode', $LoadMode,
    '-fa', 'on', '-ctk', 'q8_0', '-ctv', 'q8_0',
    '-b', '2048', '-ub', $MicroBatch, '-t', $DecodeThreads, '-tb', $PrefillThreads,
    '--cache-ram', '1536', '--ctx-checkpoints', '4',
    '--jinja', '--reasoning', 'off', '--no-mmproj', '--no-ui'
)
if ($LoadMode -eq 'mmap') {
    $serverArgs += @('--lazy-mode', 'on')
}
if ($ExpertCacheMiB -gt 0) {
    $serverArgs += @(
        '--moe-cache-mib', $ExpertCacheMiB,
        '--moe-cache-cpu-share', $ExpertCpuShare.ToString([cultureinfo]::InvariantCulture)
    )
}
if ($DraftTokens -gt 0) {
    $serverArgs += @('--spec-type', 'draft-mtp', '--spec-draft-n-max', $DraftTokens)
}
& $server @serverArgs
exit $LASTEXITCODE
