# testdata/golden —— 行为对照语料（MoonBit 版录制）

> docs/plans/go-full-migration.md §3.2。MoonBit 二进制是行为规范；本目录存放
> 它的真实轨迹录制，Go 版按阶段消费：provider（阶段 1）/ kernel（阶段 2）/
> tools（阶段 3）/ session（阶段 4）/ web（阶段 5）。录制纪律：MoonBit 侧
> 行为变更后重录受影响用例（见 docs/plans/go-behavior-baseline.md 的变更纪律）。

## 隐私事故记录（2027-01-02，F2 修复背景）

本仓库是 **public**。首批 anthropic-basic 语料录制时未做环境隔离，`request.json`
的 system 段嵌入了录制机操作者的全局指令文件全文、32 个全局技能的名称/描述/路径
（含内网 Gitea 地址与同事姓名）及本机用户路径；该批语料所在分支曾被短暂推上
GitHub 远端。远端分支已被删除，但已推送的 commit SHA 在平台 GC 前仍可按 SHA 访问，
按已发生暴露处理。语料已用隔离环境全部重录（见下节），含敏感字节的旧提交只存在
于本地（清洗后的分支重推时不再包含）。

## 录制环境隔离（固定步骤，缺一不可）

pi-moon 的家目录由 `USERPROFILE`（回落 `HOME`）解析，技能与指令文件从 agent-dir、
家目录与 cwd 祖先链发现；因此录制必须把二进制放进一个与操作者机器无关的环境：

1. **隔离根**：一个不含用户名、不含仓库路径的中性目录，如
   `C:/Users/Public/pi-moon-golden-iso/`，下设 `home/`（空目录）、`agent/`、`run/`。
2. **家目录重定向**：运行二进制时 `USERPROFILE` 与 `HOME` 都指向 `home/`
   （空目录 ⇒ 无全局指令文件、无全局技能）。
3. **PI_\* 环境变量全清**：宿主 shell 里的 `PI_*`（`PI_CODING_AGENT_DIR` 等）
   一律 unset，防止配置重定向与宿主会话路径渗入 prompt。
4. **绝对 `--agent-dir`**：指向 `agent/`，其中只放 mock 场景必需的最小
   `models.json` + `settings.json`。相对路径会把宿主目录名带进技能 `<location>`。
5. **隔离 cwd**：在 `run/` 里起二进制（cwd 会进 system 的
   `Current working directory` 行）；`run/` 的祖先链上不得有指令文件或
   扩展目录（隔离根天然满足）。
6. **重录后隐私清扫（逐字节，零命中才算完成）**：对 case 目录全体文件 grep：
   操作者用户名、`orca`、`workspaces`、`AppData`、`scoop`、指令文件内容特征词、
   全部操作者已装技能名、真实姓名、内网地址与 IP、内网网关域名。所有出现的
   路径必须只指向隔离根。结构词（`skill` / `SKILL.md` / `<available_skills>`）
   是 prompt 组装的固有行为内容，不算命中。

## 目录格式

`provider/<case>/`：

| 文件 | 内容 |
| --- | --- |
| `manifest.json` | 录制元数据：二进制 commit、moon 版本、模型、旗标、prompt、上游（mock 模式）、轮数、隔离环境描述 |
| `round-<n>/request.json` | 规范化请求体（2 空格缩进，键序 = 二进制发出的键序） |
| `round-<n>/request.headers.json` | 二进制发出的请求头（host / content-length / connection 是代理改写项，不入档） |
| `round-<n>/response.headers.json` | 上游响应状态码 + 头 |
| `round-`<n>`/response.sse` | 原始响应字节，逐字节等于二进制收到的字节 |
| `round-<n>/response.chunks.jsonl` | 写块账本 `{i, t_rel_ms, bytes}`（分块边界与时间戳） |
| `round-<n>/client-close.json` | 仅客户端中途断连时出现：断连时刻的块数 / 相对时间 / 已收字节（录制器对 idle 超时 / abort 类用例的落盘保证） |
| `usage.json` | 会话累计 / 末步 usage（六字段 + cost），自 `run.stderr.txt` 末两行导出 |
| `run.stdout.txt` / `run.stderr.txt` | 二进制的原始 stdout / stderr（stdout 只有模型回答，stderr 是诊断与 usage） |
| `error.json` | 仅错误用例：kind + 文案（后续错误类语料补） |

`events.jsonl`（协议无关事件流）由 Go 侧回放器在消费时生成比对，不在录制产物
内——录制器只落它看到的字节，不重新实现协议解析，避免与 phase 1 的实现双头漂移。
阶段 1 详规需定义其对照物（人工审定的 fixture + 终态锚点 + MoonBit 侧局部序）。

**易变字段**：`manifest.json` 的 `recorded_at` 与各 `response.headers.json` 的
`date` 每次录制必然不同，重录 diff 时忽略；其余内容在同环境下应逐字节稳定。

## 录制流程（provider 线，Windows 示例）

```sh
# 0. 按上文「录制环境隔离」建好隔离根：home/ agent/ run/ 与最小净化配置

# 1. 构建 MoonBit 二进制（行为规范本体）
moon build --release
BIN=_build/native/release/build/cmd/pi-moon/pi-moon.exe

# 2. 起假上游（真上游同理：把 --upstream 指向它即可）
node scripts/mock-anthropic-messages.mjs --port 18471 --log <iso>/mock.log

# 3. 起录制代理（透明转发 + 落盘）
node scripts/record-golden.mjs --port 18472 --upstream http://127.0.0.1:18471 \
  --out testdata/golden/provider/<case> \
  --commit <git sha> --model <model-id> --args "<旗标>" --meta <meta.json>

# 4. 隔离环境运行（bash 重定向是逐字节的；PowerShell 须 ≥7.4，PS 5.1 会把
#    stdout/stderr 重编码为 UTF-16 + CRLF，语料即失真）：
cd <iso>/run && unset $(printenv | cut -d= -f1 | grep '^PI_')
USERPROFILE='C:\Users\Public\pi-moon-golden-iso\home' \
HOME='C:\Users\Public\pi-moon-golden-iso\home' \
"$BIN" --agent-dir 'C:\Users\Public\pi-moon-golden-iso\agent' \
  --model <model-id> --no-session -p "<prompt>" \
  > <case>/run.stdout.txt 2> <case>/run.stderr.txt

# 5. 隐私清扫（固定步骤第 6 条）+ 核对：manifest.rounds 与目录数一致；
#    response.chunks.jsonl 字节合计 == response.sse 字节数；usage.json 与
#    stderr 末两行一致；本轮帧锚点齐全
```

录制完成后核对：`manifest.json` 的 `rounds` 与目录数一致；`response.sse`
与 `response.chunks.jsonl` 字节数对得上；`usage.json` 与 stderr 末两行一致。

## 现有用例

| 用例 | 覆盖 | 消费阶段 |
| --- | --- | --- |
| `provider/anthropic-basic` | anthropic-messages 全链路两轮工具往返：最小净化配置下的 system prompt 组装（工具指引 + 内置 session 技能块 + unattended 尾注）、bash/powershell 工具 schema、流式解析（thinking 块 + signature_delta、text、tool_use 四片 input_json_delta 拼片）、tool_result 回传、stop_reason 映射、两拍 usage 合计（731 in / 54 out，思考 9）、stdout/stderr 口径 | 1 |

本用例在 `C:/Users/Public/pi-moon-golden-iso/` 隔离环境录制（manifest.isolation
记录完整环境描述），语料内全部路径只指向该隔离根，不含操作者机器的任何
用户名、仓库路径、全局指令内容或技能清单。
