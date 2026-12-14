# repair-after-update.ps1 — Codex / DSH 更新后的一键修复
#
# 用法:  powershell -NoProfile -ExecutionPolicy Bypass -File repair-after-update.ps1
#
# 做的事:
#   1. 把 config.toml 里过期的 Codex 版本路径改成当前安装版本
#   2. 确认 model_provider / model / base_url 仍指向 DeepSeek + 本地适配层
#   3. 确认 .env 里 DEEPSEEK_API_KEY 存在
#   4. 拉起 deepseek-shim 并验证 10810 在监听
#   5. 端到端实测一次（gpt-* 模型名 -> shim -> DeepSeek）

$ErrorActionPreference = 'Continue'
$codexHome = Join-Path $env:USERPROFILE '.codex'
$cfgPath   = Join-Path $codexHome 'config.toml'
$envPath   = Join-Path $codexHome '.env'
$shimDir   = Join-Path $codexHome 'shim'
$shimStart = Join-Path $shimDir 'start-shim.ps1'

function Say($msg) { Write-Host $msg }

Say "=== 1. 检查 Codex 安装版本 ==="
$pkg = Get-AppxPackage -Name 'OpenAI.Codex' -ErrorAction SilentlyContinue
if (-not $pkg) {
    Say "  [!] 未检测到已安装的 Codex 桌面版 (Appx)"
    $ver = $null
} else {
    $ver = $pkg.Version.ToString()
    Say "  当前版本: $ver"
    Say "  安装路径: $($pkg.InstallLocation)"
}

if ($ver -and (Test-Path $cfgPath)) {
    Say ""
    Say "=== 2. 修正 config.toml 里的版本路径 ==="
    $txt = Get-Content $cfgPath -Raw -Encoding utf8
    $stale = [regex]::Matches($txt, 'OpenAI\.Codex_([\d.]+)_x64') |
             ForEach-Object { $_.Groups[1].Value } | Sort-Object -Unique
    $need = $stale | Where-Object { $_ -ne $ver }
    if (-not $need) {
        Say "  路径已是最新，无需修改"
    } else {
        Copy-Item $cfgPath "$cfgPath.bak.repair-$(Get-Date -Format 'yyyyMMddHHmmss')" -Force
        foreach ($old in $need) {
            $txt = $txt -replace [regex]::Escape("OpenAI.Codex_${old}_x64"), "OpenAI.Codex_${ver}_x64"
            Say "  $old -> $ver"
        }
        [IO.File]::WriteAllText($cfgPath, $txt, (New-Object System.Text.UTF8Encoding($false)))
        Say "  已写回"
    }
}

Say ""
Say "=== 3. 校验 provider / model 配置 ==="
if (Test-Path $cfgPath) {
    $py = (Get-Command python -ErrorAction SilentlyContinue)
    $txt = Get-Content $cfgPath -Raw -Encoding utf8
    $checks = @{
        'model_provider = "deepseek"'      = 'provider 指向 deepseek'
        'deepseek-flash'                   = '模型名 deepseek-flash'
        'base_url = "http://127.0.0.1:10810"' = 'base_url 指向适配层'
    }
    foreach ($k in $checks.Keys) {
        if ($txt -like "*$k*") { Say "  OK   $($checks[$k])" }
        else { Say "  [!]  缺失: $($checks[$k])  (期望 `"$k`")" }
    }
}

Say ""
Say "=== 4. 校验 .env 密钥 ==="
if (Test-Path $envPath) {
    $hasKey = (Get-Content $envPath -Encoding utf8) -match '^DEEPSEEK_API_KEY=.+'
    if ($hasKey) { Say "  OK   DEEPSEEK_API_KEY 存在" } else { Say "  [!]  .env 里没有 DEEPSEEK_API_KEY" }
    $hasNoProxy = (Get-Content $envPath -Encoding utf8) -match 'NO_PROXY=.*api\.deepseek\.com'
    if ($hasNoProxy) { Say "  OK   NO_PROXY 含 api.deepseek.com" } else { Say "  [!]  NO_PROXY 未包含 api.deepseek.com" }
} else {
    Say "  [!]  缺少 $envPath"
}

Say ""
Say "=== 5. 启动适配层 ==="
$listening = Get-NetTCPConnection -LocalPort 10810 -State Listen -ErrorAction SilentlyContinue
if ($listening) {
    Say "  已在运行 (pid=$($listening.OwningProcess))"
} else {
    if (Test-Path $shimStart) {
        & powershell -NoProfile -ExecutionPolicy Bypass -File $shimStart
        Start-Sleep -Seconds 3
        $listening = Get-NetTCPConnection -LocalPort 10810 -State Listen -ErrorAction SilentlyContinue
        if ($listening) { Say "  已启动 (pid=$($listening.OwningProcess))" }
        else { Say "  [!]  启动失败，检查 start-shim.ps1 里的 python 路径" }
    } else {
        Say "  [!]  缺少 $shimStart"
    }
}

Say ""
Say "=== 6. 端到端实测 ==="
$key = (Get-Content $envPath -Encoding utf8 -ErrorAction SilentlyContinue |
        Where-Object { $_ -like 'DEEPSEEK_API_KEY=*' }) -replace '^DEEPSEEK_API_KEY=', ''
if (-not $key) { $key = [Environment]::GetEnvironmentVariable('DEEPSEEK_API_KEY','User') }
if ($key) {
    $body = '{"model":"gpt-6.2-sol","input":"say PING","stream":false}'
    $tmp = Join-Path $env:TEMP 'shim_repair_body.json'
    [IO.File]::WriteAllText($tmp, $body)
    $out = & curl.exe -s -o NUL -w "%{http_code}" --max-time 40 `
        -X POST 'http://127.0.0.1:10810/responses' `
        -H "Authorization: Bearer $key" -H 'Content-Type: application/json' `
        --data-binary "@$tmp" 2>$null
    if ($out -eq '200') { Say "  OK   适配层返回 200（gpt-6.2-sol 已被改写成 deepseek-flash）" }
    else { Say "  [!]  返回 $out —— 检查 DEEPSEEK_API_KEY 是否有效 / DeepSeek 是否可达" }
    Remove-Item $tmp -Force -ErrorAction SilentlyContinue
} else {
    Say "  [!]  找不到密钥，跳过实测"
}

Say ""
Say "完成。若 Codex 桌面版已打开，重启一次让它读取新配置。"
