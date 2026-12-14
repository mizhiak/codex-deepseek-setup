# start-shim.ps1 - launch the DeepSeek model-rewrite shim
# The shim writes its own log file, so no stdio redirection is used here
# (redirection binds to this shell's lifetime and kills the child when it exits).

$ErrorActionPreference = 'SilentlyContinue'
$shim = Join-Path $PSScriptRoot 'deepseek-shim.py'
$port = 10810
$log  = Join-Path $PSScriptRoot 'shim.log'

if (-not (Test-Path $shim)) {
    Write-Host "[start-shim] missing script: $shim"
    exit 1
}

$existing = Get-NetTCPConnection -LocalPort $port -State Listen -ErrorAction SilentlyContinue
if ($existing) {
    Write-Host "[start-shim] already listening on $port (pid=$($existing.OwningProcess))"
    exit 0
}

$candidates = @(
    "$env:USERPROFILE\.workbuddy\binaries\python\versions\3.13.12\python.exe",
    "D:\dsh\DSH Desktop\.build\office-runtime\primary-runtime\dependencies\python\python.exe",
    "$env:USERPROFILE\.dsh\dsh-runtimes\dsh-primary-runtime\dependencies\python\python.exe",
    "$env:LOCALAPPDATA\Programs\Python\Python313\python.exe",
    "$env:LOCALAPPDATA\Programs\Python\Python312\python.exe",
    "C:\Python313\python.exe",
    "C:\Python312\python.exe"
)

foreach ($py in $candidates) {
    if (-not (Test-Path $py)) { continue }
    Write-Host "[start-shim] trying: $py"
    Start-Process -FilePath $py -ArgumentList @($shim) -WindowStyle Hidden
    Start-Sleep -Seconds 3
    $ok = Get-NetTCPConnection -LocalPort $port -State Listen -ErrorAction SilentlyContinue
    if ($ok) {
        Write-Host "[start-shim] up on $port (pid=$($ok.OwningProcess))"
        Write-Host "[start-shim] log: $log"
        exit 0
    }
}

Write-Host "[start-shim] FAILED - no working python candidate"
exit 1
