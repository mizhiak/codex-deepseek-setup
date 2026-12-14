# Codex 桌面版接入 DeepSeek 完整方案

把 OpenAI Codex 桌面版（AppX 打包）改成走 DeepSeek，并解决由此引发的一系列问题。

本文记录全部操作、踩过的坑和最终稳定配置，可照着重现。

---

## 一、背景

Codex 桌面版是 OpenAI 的编程 Agent 客户端。它有三层与模型相关的东西：

1. **模型列表** —— 编译进二进制里的 bundled catalog，UI 的下拉框只列这些
2. **provider 配置** —— `~/.codex/config.toml` 的 `[model_providers.*]`，可以指向任意兼容 OpenAI 协议的服务
3. **工具定义** —— 每轮请求随 `tools` 字段发给模型

想用 DeepSeek，必须同时处理这三层。只改 provider 会掉进坑里。

---

## 二、环境

| 项目 | 值 |
|---|---|
| Codex 桌面版 | 26.1209.2770.0（AppX，装在 `C:\Program Files\WindowsApps\`） |
| Codex CLI | 0.177.1（`<InstallLocation>\app\resources\codex.exe`） |
| 配置文件 | `C:\Users\<user>\.codex\config.toml` |
| 密钥文件 | `C:\Users\<user>\.codex\.env` |
| 日志 | `C:\Users\<user>\.codex\logs_2.sqlite`（表 `logs`） |
| 会话记录 | `C:\Users\<user>\.codex\sessions\YYYY\MM\DD\rollout-*.jsonl` |
| 适配层 | `C:\Users\<user>\.codex\shim\` |

**关键前提**：AppX 应用**不继承用户级环境变量**，密钥必须写进 `~/.codex/.env`。

---

## 三、整体架构

```
┌─────────────────┐
│ Codex 桌面版     │  model = gpt-6.2-sol（UI 只能选 gpt-*）
│ (ChatGPT.exe)   │  provider = deepseek
└────────┬────────┘
         │ POST http://127.0.0.1:10810/responses
         │ body: {model: "gpt-6.2-sol", tools: []}   ← 注意 tools 是空的
         ▼
┌─────────────────┐
│ deepseek-shim    │  1. model 改写：gpt-6.2-sol → deepseek-flash
│ (Python 常驻)    │  2. tools 为空时注入 14 个标准工具定义
└────────┬────────┘
         │ POST https://api.deepseek.com/responses
         ▼
┌─────────────────┐
│ api.deepseek.com │  只认 deepseek-flash / deepseek-v4-pro
└─────────────────┘
```

**为什么需要适配层**：Codex 的模型列表硬编码，UI 只能选 `gpt-*`。当它把 `gpt-6.2-sol` 发到 DeepSeek，会被拒绝；同时因为"模型名是 gpt 但 provider 是自定义"，Codex 会**把 tools 数组整个抽空**，模型拿不到工具定义，只能把工具调用写成文本（DSML 标记）。

---

## 四、操作步骤

### 4.1 配置 provider

`~/.codex/config.toml`：

```toml
model_provider = "deepseek"
model = "deepseek-flash"
approval_policy = "never"
sandbox_mode = "danger-full-access"

[model_providers.deepseek]
name = "DeepSeek"
base_url = "http://127.0.0.1:10810"
env_key = "DEEPSEEK_API_KEY"
wire_api = "responses"
```

注意：

- `wire_api` 只能写 `"responses"`。Codex ≥ 0.167 已移除 `"chat"`，写了会报
  `Error loading config.toml: wire_api = "chat" is no longer supported`
- 不要写 `model_reasoning_effort`，留空走默认；需要用 `-c model_reasoning_effort="ultra"` 临时指定

### 4.2 写密钥

`~/.codex/.env`：

```
HTTP_PROXY=http://127.0.0.1:10808
HTTPS_PROXY=http://127.0.0.1:10808
ALL_PROXY=http://127.0.0.1:10808
NO_PROXY=localhost,127.0.0.1,::1,api.deepseek.com
DEEPSEEK_API_KEY=sk-xxxxxxxxxxxxxxxx
```

**`NO_PROXY` 必须包含 `api.deepseek.com`**，否则请求被代理绕到境外，表现为无限 `waiting for network`。

### 4.3 部署适配层

文件放在 `~/.codex/shim/`：

```
deepseek-shim.py        主程序
start-shim.ps1          启动脚本（多路径探测 Python）
repair-after-update.ps1 升级后一键修复
shim.log                运行日志
tools_template.json     工具定义模板（自动学习）
```

核心逻辑（`deepseek-shim.py`）：

```python
TARGET_MODEL = 'deepseek-flash'

# 1. 改写 model
obj['model'] = TARGET_MODEL

# 2. tools 为空则注入模板
tools = obj.get('tools') or []
if tools:
    if load_tools() is None:
        save_tools(tools)          # 从真实请求学一份
else:
    tpl = load_tools()
    if tpl:
        obj['tools'] = tpl
        obj.setdefault('tool_choice', 'auto')
```

启动脚本按稳定性依次探测 Python：

```powershell
$candidates = @(
    "$env:USERPROFILE\.workbuddy\binaries\python\versions\3.13.12\python.exe",
    "D:\dsh\...\dependencies\python\python.exe",
    "$env:USERPROFILE\.dsh\dsh-runtimes\...\python.exe",
    "$env:LOCALAPPDATA\Programs\Python\Python313\python.exe",
    "C:\Python313\python.exe"
)
```

### 4.4 开机自启

`%APPDATA%\Microsoft\Windows\Start Menu\Programs\Startup\deepseek-shim.vbs`：

```vbs
Set ws = CreateObject("WScript.Shell")
ws.Run "powershell -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File ""C:\Users\<user>\.codex\shim\start-shim.ps1""", 0, False
```

### 4.5 写入行为准则

`~/.codex/AGENTS.md` 会被 Codex 每轮注入 system prompt。用于约束输出风格（不加铺垫、不回避、直接执行）。

验证是否真的进了 prompt：让 shim 在转发前检测请求体里的关键词：

```python
markers = {'准则': '操作准则', '铺垫': '不先征询确认'}
found = [k for k, v in markers.items() if v in raw_body_text]
log('[shim]   AGENTS.md in prompt: %s' % (found or 'NO'))
```

命中即说明注入成功。

### 4.6 重启验证

```powershell
Get-Process ChatGPT, codex -ErrorAction SilentlyContinue | Stop-Process -Force
Start-Sleep 4
$pkg = Get-AppxPackage -Name 'OpenAI.Codex'
Start-Process (Join-Path $pkg.InstallLocation 'app\ChatGPT.exe')
```

---

## 五、踩坑记录

### 5.1 `wire_api = "chat"` 已废弃

```
Error loading config.toml: `wire_api = "chat"` is no longer supported.
```

只能用 `"responses"`。DeepSeek 支持该端点。

### 5.2 AppX 不继承用户环境变量

```
Missing environment variable: `DEEPSEEK_API_KEY`.
```

即使 `setx` 设置了也没用。必须写进 `~/.codex/.env`。

验证方法：清空进程环境变量后仍能跑通，即证明走的是 `.env`。

### 5.3 模型列表改不动

尝试过三条路，全部失败：

| 尝试 | 结果 |
|---|---|
| 往 `~/.codex/models_cache.json` 注入自定义模型 | UI 不显示 |
| 往 `~/.codex/models.json` 写定义 | 完全不读 |
| 降级 Codex 到 26.1111 | 同样是内置列表 |

原因：模型目录 `bundled models.json` 编译在 `codex.exe` 里，约 371 MB 的二进制中包含 14 个模型定义。

`codex debug models` 可以直接看到这份内置列表。

**副作用**：往 `models_cache.json` 注入时把 `available_access_programs` 写成了 `{}`，而 Codex 要求必须有 `cyber` 字段：

```
failed to load models cache: missing field `cyber` at line 110 column 5
```

这会导致整个缓存解析失败，进而 `Failed to run pre-sampling compact`，上下文无法压缩，越跑越慢。**教训：不要动 models_cache.json。**

### 5.4 `tools` 数组被抽空（核心问题）

Codex 对"`gpt-*` 模型名 + 自定义 provider"这个组合，会发这样的请求：

```json
{
  "model": "gpt-6.2-sol",
  "input": [...],
  "tool_choice": "auto",
  "parallel_tool_calls": true
  // 注意：没有 tools 字段
}
```

模型拿到 `tool_choice: auto` 却没有任何工具定义，只能把调用意图写进正文：

```
<||DSML|| calls>
<||DSML|| invoke name="exec">
<||DSML|| parameter name="command" string="true">rg --files</||DSML|| parameter>
</||DSML|| invoke>
</||DSML|| calls>
```

这是 DeepSeek 训练时的工具调用语法（DSML），Codex 不认，当成普通文本显示，任务卡死。

**对照实验**（同一个 shim、同一时刻）：

| 请求的 model | tools 数量 | 结果 |
|---|---|---|
| `deepseek-flash` | 14 | `function_call` 正常 |
| `gpt-6.2-sol` | 0 | 文本 DSML |

**解法**：shim 检测到 `tools` 为空就注入模板。

### 5.5 工具模板的来源与污染

模板只能从真实请求里学（`tools` 非空的那次）。但：

- `gpt-*` 模型名的请求永远是 `tools=0`，学不到
- 简单任务（如 "say ok"）也可能 `tools=0`

**正确做法**：把 config 的 `model` 临时设成 `deepseek-flash`，跑一个明确需要工具的任务（"数一下目录里几个文件"），CLI 会发完整工具集，shim 自动捕获。

**踩过的坑**：用 curl 手工发测试请求时带了一个假工具 `probe_tool`，shim 把它当成模板学到了，导致桌面版只剩 1 个假工具，全部功能失效。

**教训**：`tools_template.json` 一旦污染，必须删掉重新用真实 CLI 请求生成。

### 5.6 PowerShell 编码把 shim 搞崩

用 `Get-Content -Raw` + 正则替换 + `WriteAllText` 改 Python 文件时，中文注释变成乱码，且注释吞掉了下一行代码：

```python
def log_message(self, fmt, *args):
    # 绮剧畝鏃ュ織...        sys.stderr.write('[shim] ...')   ← 代码被注释吞了
```

导致 `IndentationError`，shim 起不来。

**教训**：不要用 PowerShell 处理带中文的源码文件。要么用 write 工具整体重写，要么注释全用英文。

### 5.7 日志重定向杀死子进程

```powershell
Start-Process -FilePath $py -ArgumentList @($shim) -RedirectStandardError $log
```

这种写法把 stderr 绑到当前 shell 的管道上。**shell 一退出，管道断开，shim 写日志时崩溃**。

现象：启动后几秒正常，随后端口消失，日志无新内容。

**解法**：让 shim 自己开文件写日志，不做重定向：

```python
LOG_PATH = os.path.join(os.path.dirname(os.path.abspath(__file__)), 'shim.log')
_logf = open(LOG_PATH, 'a', encoding='utf-8', buffering=1)
```

### 5.8 PowerShell 环境变量大小写冲突

DSH harness 会同时注入 `NO_PROXY` 和 `no_proxy`、`HTTP_PROXY` 和 `http_proxy`。PowerShell 的环境变量字典大小写不敏感，`Start-Process` 直接报：

```
已添加项。字典中的关键字:"NO_PROXY"所添加的关键字:"no_proxy"
```

**解法**：启动子进程前清掉小写版本：

```powershell
foreach ($n in @('no_proxy','http_proxy','https_proxy','all_proxy')) {
    [Environment]::SetEnvironmentVariable($n, $null, 'Process')
}
```

或者用 `[System.Diagnostics.Process]::Start()` + `ProcessStartInfo` 精确控制。

### 5.9 CLI 启动路径随升级消失

每次升级，`C:\Program Files\WindowsApps\OpenAI.Codex_<version>_x64__...` 目录变名，硬编码的路径全部失效。

**正确获取路径**：

```powershell
$pkg = Get-AppxPackage -Name 'OpenAI.Codex'
$exe = Join-Path $pkg.InstallLocation 'app\resources\codex.exe'
```

config.toml 里的 `notify`、`mcp_servers.*.command` 也带版本号，升级后要同步更新，否则日志刷 `MCP server startup failed ... os error 3`。

### 5.10 降级需要管理员权限

```powershell
winget install --id OpenAI.ChatGPT --version 26.1111.2228.0
# 安装程序失败，退出代码为: 0x80073d28
# The package installation failed because administrator privileges are required.
```

AppX 降级必须提权：

```powershell
$msix = "$env:LOCALAPPDATA\Temp\WinGet\OpenAI.ChatGPT.26.1111.2228.0\ChatGPT-x64.msix"
Start-Process powershell -Verb RunAs -ArgumentList @(
    '-NoProfile','-Command',
    "Add-AppxPackage -Path '$msix'"
)
```

`winget` 会先把包下到本地（约 1 GB），再走 `Add-AppxPackage`。

### 5.11 `curl` 访问 DeepSeek 报 TLS 错误

```
schannel: next InitializeSecurityContext failed: CRYPT_E_REVOCATION_OFFLINE (0x80092013)
```

Windows `curl` 做证书吊销检查时连不上 CA。加 `--ssl-no-revoke` 即可。Codex 自身用 Rust 的 TLS 栈，不受影响。

### 5.12 插件装了但 UI 不显示

`codex plugin add x@marketplace` 装完，config.toml 的 `[plugins.*]` 也写进去了，但 UI 的插件页只有 1 个。

**原因**：桌面版只在**启动时**扫描一次插件目录。装插件的时间晚于启动时间，就看不到。

**验证**：

```powershell
& $exe plugin list          # CLI 能看到全部
```

查实际加载的技能：

```python
# 通过 app-server JSON-RPC
{"jsonrpc":"2.0","id":2,"method":"skills/list","params":{}}
```

返回 `result.data[0].skills` 里是完整列表（注意不是 `data` 顶层）。

**解法**：装完插件重启桌面版。

---

## 六、维护

### 6.1 升级后一键修复

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File "$env:USERPROFILE\.codex\shim\repair-after-update.ps1"
```

脚本做六件事：

1. 读当前安装版本
2. 把 config.toml 里过期的版本路径改成当前版本
3. 校验 `model_provider` / `model` / `base_url`
4. 校验 `.env` 里的密钥和 `NO_PROXY`
5. 拉起 shim 并确认端口监听
6. 端到端实测（发一个 `gpt-*` 请求，验证返回 200）

### 6.2 升级后必查项

每次 Codex 升级，重点确认：

```powershell
# 1. model 是否被 UI 改回 gpt-*
Select-String -Path "$env:USERPROFILE\.codex\config.toml" -Pattern '^model\s*='

# 2. 工具模板是否还匹配新版本的工具集
(Get-Content "$env:USERPROFILE\.codex\shim\tools_template.json" -Raw | ConvertFrom-Json).Count

# 3. shim 最近的成功率
Get-Content "$env:USERPROFILE\.codex\shim\shim.log" |
    Select-String 'dsml=True|dsml=False' | Group-Object {$_ -match 'dsml=True'} | Select-Object Count
```

### 6.3 日志诊断

shim 日志每行含义：

```
[shim] model gpt-6.2-sol -> deepseek-flash  tools=0 -> INJECTED 14 tools
[shim]   AGENTS.md in prompt: ['准则', '铺垫']
[shim] POST /responses
[shim] resp status=200 bytes=60700 dsml=False items=reasoning,function_call
```

判读规则：

| 现象 | 结论 |
|---|---|
| `INJECTED N tools` | 注入生效 |
| `NO TEMPLATE YET` | 模板丢了，需重新捕获 |
| `dsml=True` | 模型输出退化成文本，工具没送到 |
| `items=` 里有 `function_call` | 正常 |
| 只有 `message` | 模型只回文本 |
| 有 `POST` 无 `resp` | 卡在等上游响应 |

---

## 七、故障排查速查

| 症状 | 排查方向 |
|---|---|
| `Missing environment variable` | 密钥没在 `~/.codex/.env` |
| 无限 `Reconnecting` | `NO_PROXY` 没含目标域名，或 `HTTPS_PROXY` 把国内请求绕出去了 |
| `The supported API model names are ...` | shim 没生效，请求直连了 DeepSeek |
| 输出里全是 `<||DSML||` | `tools` 为空，模板没注入 |
| 回复极慢 | 上下文过大 / `effort` 档位过高 / `Responses` 流式被破坏 |
| `failed to load models cache` | `models_cache.json` 被改坏了，删掉自定义条目 |
| `Failed to run pre-sampling compact` | 同上，压缩依赖模型缓存 |
| `MCP server startup failed ... os error 3` | config 里路径带旧版本号 |
| UI 看不到新装的插件 | 没重启桌面版 |
| 端口 10810 不通 | shim 没起来，跑 `start-shim.ps1` |

---

## 八、已知限制

1. **UI 里的模型名永远是 `gpt-*`** —— 内置列表改不动，但实际请求被 shim 改写成 `deepseek-flash`
2. **UI 每次选模型会覆盖 config 的 `model`** —— 靠 shim 注入工具兜底
3. **DeepSeek 的 DSML 退化是概率性的** —— 即使注入成功，模型偶尔仍可能输出文本化调用，重试即可
4. **`AGENTS.md` 是软约束** —— 靠模型遵守，`deepseek-flash` 的服从度低于 GPT 系列
5. **`modex_cache.json` 不能碰** —— 字段缺失会让整个缓存失效

---

## 九、文件清单

```
~/.codex/
├── config.toml                      主配置
├── .env                             密钥与代理
├── AGENTS.md                        行为准则（每轮注入）
├── shim/
│   ├── deepseek-shim.py             适配层主程序
│   ├── start-shim.ps1               启动脚本
│   ├── repair-after-update.ps1      升级后修复
│   ├── tools_template.json          工具定义模板
│   └── shim.log                     运行日志
└── plugins/cache/                   插件缓存
```
