# Codex 动态模型与思考等级分工

不固定型号、不固化价目表，也不把任务绑定到某个思考等级。
准备委派时，先读取当前客户端已配置且可显式选择的子代理模型与思考等级。
拆分工作后，根据每个子任务的能力要求与实际成本单独选型，并向委派工具传入完整模型 ID。
主模型负责规划、拆分、协调依赖、整合和最终验收。边界明确、可独立验收且有净收益的
实现、调查、文档和测试默认由子模型执行，有依赖时按顺序交接。
只有当前会话可用列表与本机当前配置都能确认的模型 ID 才允许调用；旧缓存、历史会话、
后台默认值或名称猜测都不能作为可用依据。`gpt-6-luna`、`gpt-5.6-luna` 及其他未配置的
`*-luna` 变体被明确禁用，不能通过继承默认模型或故障回退绕过。

这是由 Codex 执行的技能和全局指令。另附可选的 Windows 本机 HTTP 请求守卫，
用于在请求进入 CC Switch 之前拒绝已禁用的 Luna 模型。完整可安装规则见 `assets/AGENTS.md`。

## 一句话安装（推荐）

把下面这句话发给目标设备上的 Codex：

> 请根据 https://github.com/Tom9402/model-routing/blob/main/SKILL.md，安装并启用 model-routing，自动选择模型和思考等级，并验证全局规则已经启用。

无需手动下载文件。Codex 需要可访问 GitHub 和写入自身配置目录。
安装同时复制技能、写入全局规则，不需要再手动配置型号或思考等级。

## 一条命令安装

在 **Windows PowerShell 5.1 或 PowerShell 7** 中运行：

```powershell
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12; & ([scriptblock]::Create((Invoke-WebRequest -UseBasicParsing https://raw.githubusercontent.com/Tom9402/model-routing/main/install.ps1).Content))
```

该命令下载并执行本仓库的安装脚本，需要信任仓库维护者。安装器下载同一提交版本的文件，
安装 skill、启用全局分工规则并验证一致性。重复运行即可更新，变更前会备份旧文件。

### “安装即生效”指什么

- 安装完成后全局规则已启用，新任务加载后自动采用，无需每次调用技能。
- 通过 Codex 安装时，当前代理应读取验证后的规则并在后续操作中采用。
- 已打开的其他任务不保证热更新，请新开任务；终端安装也请新开 Codex 任务。
- 安装不会改变你为主任务选择的模型或思考等级，不会凭空增加账号模型权限。
- 通用技能安装器如果只复制技能目录，未必启用全局规则，请使用上面的方式或运行包内安装器。
- 全局规则约束遵守规则的 Codex 代理委派，不是网络层拦截器。客户端后台固定请求或旧模型
  缓存需要在该设备上清理，或安装下文的本机请求守卫。守卫不修改 WindowsApps 安装包。

## 本机 Luna 请求守卫（Windows）

主安装器只复制技能文件并启用全局规则，不启动后台服务。如果需要在本机全局拦截
Codex Desktop/CLI 发往 CC Switch 的未配置 Luna 请求，请确认 Python 3.11 或更高版本在 `PATH` 中，
然后运行已安装副本：

```powershell
& "$env:USERPROFILE\.codex\skills\model-routing\scripts\install-guard.ps1"
```

若设置了自定义 `CODEX_HOME`，请从该目录下的
`skills\model-routing\scripts\install-guard.ps1` 运行。脚本会：

- 在 `127.0.0.1:15722` 启动本地 HTTP 守卫，并把 `config.toml` 中指向 CC Switch
  `127.0.0.1:15721` 或 `localhost:15721` 的当前活动 provider 基地址改为该守卫；其他
  provider 和其他字段保持不变。守卫只转发到 CC Switch，不直接访问外网。
- 对 `gpt-6-luna`、`gpt-5.6-luna`、带供应商前缀的同名模型以及同系列 `gpt-*-luna`
  变体返回 HTTP 403，错误代码为 `model_disabled_by_local_guard`，请求不会到达 CC Switch。
- 模型 API 端点（responses、chat/completions、messages 等）在转发前要求合法 JSON 和顶层
  `model` 字符串。无效 JSON、缺失模型、不支持的编码或超限请求体直接拒绝，不会在无法识别
  模型时放行。流式 SSE 响应会实时转发。
- 将 `[desktop]` 的 `ambient-suggestions-enabled` 设为 `false`，减少已知后台触发路径。
- 每约 0.5 秒检查 `config.toml`，尽力在 CC Switch 把当前活动 provider 写回 15721 时改回
  15722。切换后的短暂窗口内请求可能绕过守卫；切换到非 15721 地址的 provider 也不会被
  改写，因此不能承诺每个时刻都拦截所有请求。
- 变更前备份 `config.toml`，并创建 Windows 启动快捷方式
  `Model Routing Luna Guard.lnk`，使登录后自动恢复守卫。重复安装会检测旧进程和脚本版本，
  必要时重启，并在失败时回滚配置、快捷方式和旧进程。

守卫日志位于 `$CODEX_HOME/logs/model-routing-guard.log`，每行一个 JSON 事件，只记录事件、
请求方法和路径、被拒绝的模型名、错误类别及配置文件路径，不记录请求体、提示词或授权头。
健康检查：

```powershell
Invoke-RestMethod http://127.0.0.1:15722/__model_routing_health
```

安装后需要重启一次 Codex Desktop，让已运行进程重新读取 `base_url`。守卫只检查经过该
基地址的请求，其中模型端点执行严格 JSON 校验和失败关闭策略，非模型接口按原样转发；
绕过 Codex 配置直连 CC Switch 的其他程序不在它的拦截范围。

## 怎么选择

| 环节 | 自动处理 | 信息不足时 |
|---|---|---|
| 模型与等级发现 | 优先用 `list_agent_models` 或等效接口读取当前会话配置，获取完整模型 ID 和支持的等级 | 用工具明确列出的候选。等级未知时仅省略等级，无可选模型时主代理接手 |
| 未配置与禁用模型 | 仅接受当前可用列表与本机当前配置都能确认的模型，拒绝 `gpt-6-luna`、`gpt-5.6-luna` 等未配置 Luna 变体 | 取消委派并报告，不用缓存、默认值或回退绕过 |
| 能力判断 | 参考任务相关能力说明、可靠评测和已验证表现 | 标记未知，不按型号名、价格或发布时间推断强弱 |
| 成本比较 | 获取实际供应商和套餐价格，综合输入、输出、缓存、思考费用、延迟及重试 | 不套用其他平台价格；未知不当作免费或最便宜 |
| 联合路由 | 针对每个子任务筛选模型与等级，并用 `model` 显式传入完整 ID | 优先名单内已验证组合。只有用户明确允许时才继承宿主默认模型 |
| 升级与回退 | 推理不足时比较提高等级或换模型；调用故障时动态重选 | 升级和回退合计最多额外两次，之后主代理接手 |

简单任务倾向较低思考强度，复杂调试和高风险审查提高能力门槛与必要思考强度，
但不一律选最贵模型或最高等级。不同模型同名等级不视为等价。
用户明确指定模型、等级或预算时优先遵守，不擅自修改主任务设置。

发现信息在任务内复用；模型/权限/等级支持变化或切换宿主时刷新，长任务跨日及成本敏感
决策前重新核对。公开模型目录不等于账号子代理权限，不通过付费遍历测试型号。
价格来源使用用户实际供应商，未指定供应商时不猜测；本包不绑定特定供应商。
权限拒绝、共同环境故障、凭据或余额问题不通过换模型绕过。

## 安装位置与已有配置

- skill：`$CODEX_HOME/skills/model-routing`。
- 全局规则：`$CODEX_HOME/AGENTS.md` 中的 `<!-- model-routing:start -->` 与 `<!-- model-routing:end -->` 区块。
- 未设置 `CODEX_HOME` 时使用用户主目录下的 `.codex`。
- 保留区块外指令。旧版无标记规则或损坏标记会停止安装，由 Codex 阅读完整文件、备份并确认边界后迁移。
- 主安装器不修改 `config.toml`，不安装模型，不读取凭据文件或聊天记录，不上传本机数据。
  可选的 `install-guard.ps1` 会按上文备份并修改 `config.toml` 的基地址及桌面建议开关。
  备份只保存在本机，包含被替换文件原有内容。

包使用稳定规则 ID `tom-model-routing-v1` 识别已有安装，当前策略版本为
`dynamic-routing-v5`；规则 ID 不代表仍使用旧的固定型号策略。版本 5 增加了未配置模型
拒绝、Luna 明确禁用名单以及禁止通过继承默认值或故障回退绕过的约束。

## 验证与维护

让 Codex 使用 `$model-routing` 检查安装。包内 `scripts/verify.ps1` 检查文件与规则区块
一致性，不会调用收费模型。真实委派是否可用取决于当前会话工具、模型参数、账号与宿主。
应在有用的独立任务中核对请求组合、执行记录和验收结果，不以子代理自报身份作为证据。

维护者可在仓库根目录运行隔离安装回归测试：

```powershell
& ./tests/install.Tests.ps1
```

测试覆盖全新安装、重复安装、更新保留外部指令、损坏及旧版规则拒绝、篡改检测、守卫配置
改写、隔离启动与快捷方式、失败回滚及隔离 HTTP 拦截；不修改真实全局配置、不调用收费模型。
它不能证明模型能力评估或成本估算总是最优。

自定义可修改 `assets/AGENTS.md` 后重新安装，或编辑全局专属区块。
更新会替换该区块，请先保留自己的定制。Windows 安装流程可用隔离目录测试；
macOS/Linux 尚未测试，可让 Codex 按 SKILL.md 适配。

## 移除

让 Codex 移除全局文件中的完整 model-routing 标记区块，以及对应的 `skills/model-routing`
目录，保留其他内容。不要删除整份 `AGENTS.md`，也不要盲目恢复备份覆盖后续修改。

若已启用本机守卫，移除时先停止 `model-routing-guard.py` 进程，删除启动目录中的
`Model Routing Luna Guard.lnk`，再把 `config.toml` 的
`http://127.0.0.1:15722/v1` 恢复为 `http://127.0.0.1:15721/v1`，并按需要恢复
`ambient-suggestions-enabled`。
