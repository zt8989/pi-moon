# pi-moon 全量迁移到 Go：分阶段迁移总计划

> 状态：**已拍板**（D1–D11 与舍弃清单 X1–X13（X13 已定案关闭）于 2027-01-02 由 owner 确认，r11 更新附录 F.B（#22–#35 恢复开启），见 §0.3 与附录 E / F / G）· 日期 2027-01-02
> 基线：`origin/master` = `2963739`（2027-01-01，P1–P4 已合入）；集成分支 `zt8989/go-migration` 已建并推远端（查证日指向 `bee1492`，自主分支切出，已含阶段 0 脚手架 / CI / golden 首批语料），阶段分支 `zt8989/go-phase0` 已建；本计划文档在 `zt8989/plan-go-migration`（在 master 之上三个文档提交）
> 输入：[docs/research/go-migration.md](../research/go-migration.md)（调研，b3ad875）· owner 指令（全量迁移到 Go；基于 zendev-sh/goai；可适当舍弃特性；流程 = GLM-5.4 规划 → pi 编码 → GLM-5.4 评审循环）· **工具行为双态：核心默认 = pi 上游 tools 源码（`earendil-works/pi` @ `fb582c9`，v1.12.0）；插件 `oppi` = oppi 派生行为（`huggingface/oppi` @ `7524422`，`extension/oppi.ts`；规范参照 = MoonBit P1–P4 实现）**
> 性质：本轮只出计划；pi-moon 主线（MoonBit 树）不在本计划改动范围。本文所有外部事实除注明外均于 2027-01-02 用 `gh api` 与本地克隆（goai `7673054`；pi `fb582c9`；oppi `7524422`）核实。
> 工作量口径（沿用调研）：单人、熟悉本仓库；S ≤ 3 人日；M ≈ 1–2 人周；L ≈ 3–4 人周；xL ≥ 2 人月；误差 ±40%。

## 0. 结论与决策请求

### 0.1 一句话

把 pi-moon 的全部运行能力（28.8K 行 MoonBit 源码、18.1K 行测试）迁到 Go：provider 层基于 zendev-sh/goai（**直接依赖上游 tag，不 fork、不 vendor、不打补丁**；它不覆盖的特性按舍弃处理），其余按包自底向上直译，**以 MoonBit 实现（冻结基线）与 golden 语料为行为规范；仅工具行为与工具相关 prompt（阶段 3）改为双态：核心默认按 pi 上游形态，oppi 派生的 P1–P4 做成插件、启用后覆盖默认（D10 / D11）**；分 8 个阶段（0–7）**全程在独立分支体系上推进**（阶段分支 `zt8989/go-phase<n>` → 集成分支 `zt8989/go-migration`），全部阶段完成并总验收后由一次终局 PR 合入 master；**MoonBit 主线已立即完全冻结**（在途的 oppi P1–P4 修复收尾后仍合入，其最终实现 = Go 移植的行为规范参照，之后不再有任何 MoonBit 改动）；终局 PR = 加入 `go/` 全部代码 + 删除 MoonBit 代码（§5.5）；单人口径 4.5–6 人月（含评审返工）。**全部历史 issue（含已关闭）的 Go 处置见附录 F；已关闭 PR 的覆盖以时间线为界，见附录 G。**

### 0.2 与调研结论的对齐与分歧

| 调研结论 | 本计划 | 处理 |
| --- | --- | --- |
| ① 全量忠实移植 ≈ 5–6.5 人月，不建议一次性；建议先重建 provider 层（1.5–2 人月） | **分歧，但按 owner 已拍板的全量迁移编排** | 保留调研的「绞杀」精神：每阶段有独立验收面，切换前 MoonBit 二进制始终是发布物，任一阶段验收不过就停在该阶段、不往下推（此时调研的「provider + 内核有 Go 版、MoonBit 继续做主路径」就是该停止点的合理终态）。goai 作基座后 provider 层从 L 降到 M–L，总量估 4.5–6 人月 |
| ② provider 基座 = openai-go v4 + anthropic-sdk-go v2 自组装；goai 仅作参考实现与测试对照 | **分歧，按 owner 指令以 goai 为基座**（§4 方案甲） | 调研方案记为备选乙。goai 不依赖任何官方 SDK，两条线都是自带 HTTP+SSE，**openai-go v4 的 HTTPS 强制在方案甲下不存在**；usage 六字段口径与 pi-moon 一致（已核实，附录 B） |
| ③ `moonbitlang/async` 将被 `core/async` 取代，继续投 MoonBit 有 2–4 人周的强制迁移成本 | 对齐 | 作为支持迁移的论据，并据此定义「MoonBit 主线立即完全冻结、终局 PR 删除 MoonBit 代码」（§5.4 / §5.5） |
| ④ TUI 已移除；现代码无 CJK 宽度 / diff / ReadConsoleInputW | 对齐 | 不列入迁移差距。Go 侧把 UTF-16 截断换成按 rune 截断是改善，登记为行为差异（附录 C）而非回归 |
| ⑤ 调研与 r1–r4 以 MoonBit 实现为全部行为的规范（P1–P4 作为移植规范） | **部分分歧（owner 定案）：工具实现双态——核心默认按 pi 上游 `core/tools/*.ts`；oppi 派生的 P1–P4 做成插件，启用后覆盖默认，规范参照 = MoonBit P1–P4 实现**；provider / loop / session / Web 等其余章节维持 pi-moon 现状 + golden | §0.4；两态验收见 §3.1 阶段 3 |

### 0.3 决策项（已拍板）

| # | 决策 | 拍板结果 | 备注 |
| --- | --- | --- | --- |
| D1 | Go 代码放哪 | **仓内 `go/` 目录（单仓双树）** | §1.1 |
| D2 | provider 基座 | **goai 直接依赖上游 tag（锁定版本，`go.sum` 入库）；不 fork、不 vendor、不打任何补丁**；goai 不覆盖的特性一律舍弃（§2 X11、X12），应用层能绕过的才绕过；官方 SDK 自组装不采用，HTTPS 强制问题不存在（goai 明文直连） | §4 |
| D3 | 舍弃清单 | 按建议列：舍弃 js 后端（owner 确认无 `--target js` 用户）；ext / rtools 降级到阶段 6；compact 语义全部保留移植；其余 X4、X6–X10 按建议 | §2 |
| D4 | `go/` 树何时进 master | **废除「随阶段进 master」。全程在独立分支体系：阶段分支 `zt8989/go-phase<n>` 评审后合入集成分支 `zt8989/go-migration`（已建并推远端）；全部阶段完成并总验收后，go-migration → master 一次性终局 PR；终局 PR = 加入 `go/` 全部代码 + 删除 MoonBit 代码 + 保留物 / 文档 / CI 改造（§5.5）** | §5.1 |
| D5 | MoonBit 功能冻结点 | **立即完全冻结（连 bugfix 也不再有）**；在途的 oppi P1–P4 修复收尾后仍合入，定位为「Go 移植的行为规范参照」（truncate 边界、unattended 时序等以合入后的 MoonBit 实现为准），之后不再有任何 MoonBit 改动；冻结后发现的行为缺陷只在 Go 版修并登记规范偏差 | §5.4 |
| D9 | 终局 PR 的删除范围 | **删除**：`moon.mod` / `moon.work` / 各 `moon.pkg` / `core/` / `cmd/`（含 `*.mbt`、`*.mbti`、`tty.c`）及 MoonBit 构建附属物；**保留**：`web/chat-demo`、`testdata/golden`、`scripts` 的 `.mjs` 工具、`docs`（相应更新）、`.github/workflows`（改造为纯 Go）；`core/` 下的两个 bun 宿主脚本先迁出再删 | §5.5 |
| D10 | 工具行为：核心默认 | **按 pi 上游形态**（`packages/coding-agent/src/core/tools/*.ts`，@ `fb582c9`，v1.12.0）：无默认超时、滚动缓冲 + 超限临时文件、尾部截断 2000 行 / 50KB、默认暴露面 `read / bash / edit / write`、`edit` 归一化匹配、`read` 缩放、`find` 尊重 `.gitignore`；T1–T6 全部按 pi 侧，P1–P4 不带入默认；provider / loop / session / Web 维持 pi-moon 现状 + golden 语料 | §0.4 |
| D11 | 工具行为：插件 | **oppi 派生行为（P1 默认超时 300s、P2 文件直写、P3 头尾截断、P4 prompt 瘦身与 unattended 尾注）做成插件**：对标 `huggingface/oppi` 的 extension 形态（`registerTool` 覆盖内置工具 + 改写 system prompt），Go 版内置插件包 `go/internal/plugins/oppi`，`--plugin oppi` / settings `plugins` 启用后覆盖核心默认；规范参照 = MoonBit P1–P4 实现，oppi.ts 为来源与对照；接缝在阶段 2 预留。**r8 确认**：默认暴露面按 pi 四件套执行（powershell 保持内置、经 `defaultTools` 可开启，README 提示）；W4 / W5 / W6 并入插件（插件开启态可过 `scenarios.py` 全部 12 场景）；`oppi.ts` 不直接复用，插件逻辑按 MoonBit P1–P4 移植进 `go/internal/plugins/oppi`，与阶段 6 bun 宿主扩展为同一接缝的两条通道 | §0.4、§3.1 阶段 2 / 3 |

### 0.4 工具行为：核心默认 = pi 上游形态，插件 = oppi 派生行为（owner 定案，r7；仅限工具与工具相关 prompt）

- **定案（X13 关闭）**：Go 版核心工具的**默认行为按 pi 上游形态**——无默认超时、内存滚动缓冲 + 超限落临时文件、尾部截断（最后 2000 行 / 50KB）、默认暴露面 `read / bash / edit / write`（powershell 是内置但不在默认表）、`edit` 归一化后匹配、`read` 大图缩放、`find` 走 `fd` 且尊重 `.gitignore`；T1–T6 全部按 pi 侧，**P1–P4 不带入默认**。oppi 派生行为（P1 默认超时 300s、P2 文件直写、P3 头尾截断、P4 prompt 瘦身与 unattended 尾注）**做成插件**（D11）：对标 `huggingface/oppi` 的 extension 形态，启用后覆盖核心默认；未启用时核心与 pi 一致。**r8 确认**：默认暴露面按 pi 四件套执行，powershell 保持内置、经 `defaultTools` 可开启，README 提示；W4（`\r` 折叠）/ W5（别名与缺参全表）/ W6（`edits[]` + diff 回显 + 图片带路径）并入插件，插件开启态可过 `scenarios.py` 全部 12 场景，issue #82 的 W4 / W5 / W6 标注「随 oppi 插件落地」；`oppi.ts` 不直接复用，插件逻辑按 MoonBit P1–P4 移植进 Go 包，与阶段 6 bun 宿主扩展为同一接缝两条通道。
- **基准三件套**：
  - pi 上游（**默认形态**的基准）：`github.com/earendil-works/pi` main @ `fb582c9`（2027-01-01，v1.12.0），本地 `C:/Users/zhouteng/orca/projects/pi`；工具源码 `packages/coding-agent/src/core/tools/`，执行层 `core/{bash-executor,exec}.ts`，图片处理 `utils/image-process.ts`；用例 `packages/coding-agent/test/bash-*.test.ts` 等。
  - oppi 插件（**插件形态**的来源与对照）：`github.com/huggingface/oppi` main @ `7524422`（2026-12-28，Apache-2.0，528★）。`extension/oppi.ts`（464 行）用 `pi.registerTool` ×4 替换四个默认工具（bash / read / edit / write），并用 `pi.on("before_agent_start")` 返回 `{systemPrompt}` 改写 system prompt；对照测试 `tests/scenarios.py`（12 个场景，Docker 内用同一脚本化工具调用分别驱动 **pi 与 oppi 两个 harness**、各自检查模型看到的结果——正好对应 Go 版的默认态与插件开启态）、`tests/mock_llm.py`（脚本化的 OpenAI Chat Completions mock：按序返回 assistant 回合并录制每个请求体）、`tests/session_env.test.mjs`。
  - MoonBit P1–P4 实现（**插件的行为规范参照**）：提交 c3de1b4 / 7892229 / 23ad2c4 / 04f8285 / b42550a / 8495a94 / 2963739（含评审修复 F1–F6）与 `docs/plans/oppi-p1-p4-notes.md`、`docs/tools.md`。它本身派生自 oppi.ts；两者细节不同处（截断上限 2000 行 / 50KB vs 12000 字符、标记措辞、`ToolProgress` 尾读）**以 MoonBit P1–P4 为准**（经过评审修复的实现），oppi.ts 作来源与对照。
- **调研依据**：`docs/research/oppi-optimization.md`（`zt8989/research-oppi` 分支 @ `3ac25b6`，阶段 0 一并合入集成分支）§1.4 的七条「不要」与七条「高分共性」是工具行为设计的负面 / 正面清单（下表，逐条标注归属默认态还是插件态）。
- **范围**：工具相关的 prompt 段落同样双态——默认态按 pi 的 `toolGuidelines` / `promptGuidelines` 组成，插件开启态按 P4（指引瘦成两行、`<available_skills>` 整块、per-turn unattended 尾注）；内置 `session` 技能物化是核心功能（承载 `session get/patch` 指引），两态都保留。其余 prompt 段落（AGENTS.md 上下文、skills、cwd）与 provider / loop / session / Web / compact 维持 MoonBit 冻结实现 + golden。
- **基准升级**：每阶段开工前评估两件上游的新提交，升级走独立 PR 并重跑两态工具对照测试。

**双态对照表**（关注点 → pi 上游 = Go 默认 → oppi 改写 / MoonBit P1–P4 = Go 插件启用后 → Go 落点）：

| 关注点 | pi 上游 = **Go 默认形态** | oppi 改写 = **Go 插件 `oppi` 启用后**（规范参照 = MoonBit P1–P4） | Go 落点 |
| --- | --- | --- | --- |
| 默认超时 | bash `timeout` 可选，**无默认超时** | P1：`defaultTimeoutSeconds` 缺省 300s、`0` 关闭、上限 24h、非法值回落并记诊断；超时值写进描述与 prompt；未超时且 ≥ 30s 附 `[took Ns]`（oppi 同） | 默认：`internal/tools`（pi 语义）；插件：覆盖 bash 定义 + 配置项 |
| 超时停谁 | —（无默认超时；显式超时时杀进程树） | P1：Unix 只杀 shell 本体与前台子进程（后台存活），Windows 整树杀；文案按平台说实话并给两条出路（oppi：SIGINT→2s→SIGKILL 非后台成员；Windows `taskkill /F /T`） | 插件：`Setpgid` + 组信号；Windows Job Object |
| 输出处理 | 内存滚动缓冲（上限 2×）+ 超限落临时文件（`output-accumulator.ts`） | P2：stdout/stderr 直写同一文件（`<OS 临时目录>/pi-moon-bash.<pid>.<rand>/output-<n>.log`）、调用返回时机 = shell 退出、只读退出那一刻之前的字节、每 100ms 尾读进度（`ToolProgress`）、8MB 上限、截断 / 超时保留文件、未截断尽力删 | 默认：`internal/tools`（pi 语义）；插件：覆盖执行机制 |
| 截断 | **尾部截断**（最后 2000 行 / 50KB，先到为准）+ 截断时存临时文件 | P3：`truncate_middle` 头 1/3 + 尾 2/3 按行切、2000 行 / 50KB、字节数口径；标记给省略行数 / 字节、完整输出路径、`grep` / `sed` 提示（格式只在工具包一处定义）；Web 卡片补回标记 | 默认：`truncate.ts` 直译；插件：`truncate_middle` + 标记 |
| 进度条 | — | oppi：每行只留最后一个 `\r` 之后的文本（W4；MoonBit 未做） | 插件（W4，r8 并入） |
| 工具集与 schema | `DEFAULT_TOOL_NAMES = read / bash / edit / write`；powershell 内置、不在默认表；grep / find / ls 可经 `defaultTools` / `-t` 开启 | oppi：恰好四个工具、schema 精简；MoonBit：仅 shell（bash + Windows powershell） | **默认按 pi 四件套（r8 确认：powershell 保持内置、经 `defaultTools` 可开启，README 提示）**；插件开启态的暴露面按 P4（四个工具） |
| 参数校验 | pi 校验器（别名被静默忽略） | oppi：`alias()` + `requireArgs()` 缺参报全表（W5；MoonBit 未做） | 插件（W5，r8 并入） |
| edit | 归一化后匹配（`normalizeToLF`） | oppi：保留 pi 匹配 + `edits[]` 多处 + 回显 `details.diff`（W6；MoonBit 仅严格匹配、单处） | 默认：pi 语义（含归一化匹配）；插件（W6，r8 并入）：`edits[]` + diff 回显 |
| read | 大图经 `image-process.ts` 缩放 | oppi：图片文本 `Image <path> [mime]` 带文件名（W6）；MoonBit 不缩放、不带路径 | 默认：pi 语义；插件（W6，r8 并入）：带路径 |
| 失败语义 | 工具失败是错误结果 | 大声失败（缺参 / 未知参数点名期望） | 默认按 pi；插件（W5）：大声失败 |
| 流式更新 | 每个输出块发更新 | oppi 不发流式更新；MoonBit P2 保留 `ToolProgress`（Web 卡片数据源） | 默认：pi 语义（有更新）；插件：按 MoonBit P2 保留 `ToolProgress` |
| 工具相关 prompt | toolGuidelines / promptGuidelines 组成 | P4：指引瘦成两行 + `<available_skills>` 整块 + prompt budget ≤ 2150 字符 + per-turn unattended 尾注（`hooks.unattended` 谓词，请求尾部注入） | 默认：pi 组成；插件：P4 |

**工具行为设计的负面 / 正面清单**（`docs/research/oppi-optimization.md` §1.4；标注归属，场景名为 oppi `tests/scenarios.py`）：

| 清单 | 条目 | 归属 | Go 实现点 | 验收 |
| --- | --- | --- | --- | --- |
| 不要 1 | 不要杀 harness 起的后台进程，除非被要求 | 插件 | 超时只停前台（P1；oppi 的 SIGINT→SIGKILL 流程）；Windows 整树杀并在文案说明 | `timeout_keeps_bg`、`bg_server_no_redirect` |
| 不要 2 | 图片连同文件名一起返回 | 插件（W6） | read 图片文本 `Image <path> [mime]` | `image_read` |
| 不要 3 | 不注入覆盖任务本身的指令 | 两态 | 工具 prompt 只陈述工作方式，不覆盖任务事实（P4 的 unattended note 同一口径） | prompt 对照 |
| 不要 4 | 工具不要静默失败，要大声失败 | 插件（W5） | `requireArgs()` 报全表；未知参数点名 | `missing_arg`、`aliases` |
| 不要 5 | 不要默认丢掉模型历史里的推理 | provider（C1） | 维持 MoonBit 规范（thinking 回放 W2） | 阶段 1 |
| 不要 6 | 不提模型用不到的工具 | 两态 | 声明面 = 执行面（`resolve_tool_selection` + 启用检查） | 阶段 3 |
| 不要 7 | 不给纯文本模型发图片 | 默认（pi 已有） | 输入模态判定后图片降级为说明文字（W3） | 阶段 3 |
| 共性 1 | 必须暴露 bash / shell | 两态 | 默认表含 bash | 阶段 3 |
| 共性 2 | 工具返回谨慎，失败详细且点名期望参数 | 插件（W5） | 同不要 4 | `missing_arg` |
| 共性 3 | system prompt 与工具 schema 尽量小 | 插件（P4） | P4 的 prompt budget 断言沿用 | `prompt_wbtest` 口径 |
| 共性 4 | 每条命令设默认超时并说明 | 插件（P1） | 300s 默认 + 描述 / prompt 写明 + 超时文案 | `hang_no_timeout`、`timeout_stops_bg_node` |
| 共性 5 | 编辑后返回 diff 或片段 | 插件（W6） | edit 回显 `details.diff` | `multi_edit` |
| 共性 6 | 允许一次调用多处编辑 | 插件（W6） | `edits[]` | `multi_edit` |
| 共性 7 | 长输出就地截断，保留头尾（约 1/3 : 2/3），完整输出存文件 | 插件（P3） | `truncate_middle` + 标记 | `long_output`、`progress_bar` |

**12 场景到两态的映射**（`tests/scenarios.py` 每个 harness 一列检查，正好对应 Go 版两态）：

| 场景 | 默认态（pi 列） | 插件开启态（oppi 列） | 插件实现依据 |
| --- | --- | --- | --- |
| `hang_no_timeout` | 无默认超时 → 挂起命令不被停 | 默认 300s 停前台 | P1 |
| `timeout_stops_bg_node` | 显式超时杀进程树 | 超时停前台、后台 node 的处理按 P1 | P1 |
| `timeout_keeps_bg` | — | 后台任务存活 | P1 / P2 |
| `bg_server_no_redirect` | — | 后台服务存活、不 SIGPIPE | P2 |
| `self_kill` | 按 pi | 按 P1 / P2 执行语义 | P1 / P2 |
| `long_output` | 尾部截断 + 临时文件 | 头尾截断 + 标记 + 文件保留 | P3 |
| `progress_bar` | 尾部截断 | 头尾截断 + `\r` 折叠 | P3 + W4 |
| `write` | 按 pi | 按 pi（oppi 未改 write 语义，仅别名） | 默认 / W5 |
| `aliases` | 别名被忽略（pi 列记录其结果） | `alias()` 生效 | W5 |
| `missing_arg` | pi 校验器文案 | `requireArgs()` 报全表 | W5 |
| `multi_edit` | 单处 `oldText/newText` | `edits[]` + diff 回显 | W6 |
| `image_read` | 缩放后的图片块 | `Image <path> [mime]` | W6 |

**12 个场景在插件开启态全部必过**（r8 确认）：6 个只依赖 P1–P4（`hang_no_timeout`、`timeout_stops_bg_node`、`timeout_keeps_bg`、`bg_server_no_redirect`、`self_kill`、`long_output`），5 个依赖 W4–W6（同为 oppi 派生，owner 已采纳并入插件），`write` 两态都按 pi。issue #82 的 W4 / W5 / W6 标注「随 oppi 插件落地」。

**插件形态**（D11）：Go 版内置插件包 `go/internal/plugins/oppi`，编入二进制，`--plugin oppi`（或 settings `plugins: ["oppi"]`）启用，经阶段 2 预留的插件接缝（§3.1 阶段 2）注册：① 同名覆盖 bash / read / edit / write 四个工具定义与执行；② 替换工具相关 prompt 段落；③ 请求组装钩子注入 unattended 尾注；④ 插件配置（默认超时秒数等，等价于 MoonBit 的 `shell.defaultTimeoutSeconds`）。它与阶段 6 的 bun 宿主扩展（JS，`pi.registerTool` 行协议）是同一接缝的两条通道：内置插件走 Go 包，第三方扩展走宿主。oppi.ts 本身不能直接复用（它 import 了 pi 的 `createReadToolDefinition` 等运行时），其逻辑按 MoonBit P1–P4 移植进 Go 插件（r8 确认此路线，含 W4–W6）；与阶段 6 bun 宿主扩展「同一接缝两条通道」的定位亦确认。

**X13 定案**：默认暴露面按 pi（`read / bash / edit / write`）；`ToolProgress` 随插件保留（MoonBit P2 口径）；W7 工具心跳、W9 成本看板不进本轮（另立 issue）。

**golden 语料的定位**（不变 + 规则）：golden 仍是真实录制流量回放，录制自冻结基线的 MoonBit 二进制，且仍是 provider / loop / session / Web 各章节的行为规范。MoonBit 二进制**默认带 P1–P4**，所以工具类 golden（`testdata/golden/tools/`）是**插件开启态**的现状证据：插件开启态回放它并按 MoonBit P1–P4 断言，差异标注 `deviation-from-baseline`；默认态没有 MoonBit 录制来源，其验收靠 pi 的 `test/bash-*.test.ts` 与 `scenarios.py` 的 pi 列。**工具对照测试两态都跑**：默认态 = pi 用例 + scenarios 的 pi 列；插件开启态 = scenarios 的 oppi 列 + 从 MoonBit `tools_wbtest` 的 P1–P4 用例 + 从 `oppi.ts` 提炼的单元用例（`truncateMiddle`、`alias` / `requireArgs`、`\r` 折叠）。

## 1. 目标形态定义

### 1.1 仓库形态（D1）：推荐仓内 `go/` 目录

| 维度 | 仓内 `go/`（推荐） | 独立仓库 `pi-moon-go` |
| --- | --- | --- |
| golden 语料 | MoonBit 版录制、Go 版消费，同一提交内成对演进（`testdata/golden/`） | 需跨仓同步或复制 |
| 行为对照 | MoonBit 树已完全冻结，同一仓库里 `core/` 与 `go/internal/` 可逐文件对照直到终局 PR 删除；golden 语料由冻结基线的 MoonBit 二进制录制 | 两个仓、两套语料同步 |
| `web/chat-demo` 产物 | 一份 `dist/`，两树各自 embed | 复制或子模块 |
| 文档与术语 | GLOSSARY / ADR / docs 共用，迁移期「同一概念两种实现」可对照 | 文档分裂 |
| 工具链 | 仓根有 `moon.mod`，`go/` 有自己的 `go.mod`；`moon` 只编译含 `moon.pkg` 的目录，`go/` 对它不可见；`go test ./...` 在 `go/` 下独立运行 | Go 仓根干净 |
| 模块路径 | `github.com/zt8989/pi-moon/go`（Go 支持仓库子目录作为模块根） | `github.com/zt8989/pi-moon-go` |
| 发布 | 切换前两套二进制并存（MoonBit `pi-moon`、Go 产物暂名 `pi-moon-go`），切换后同名 | 从一开始同名 |

选仓内目录的决定性理由：本迁移的验收方式是「MoonBit 版 = 行为规范、Go 版对照」，两树在同一提交里成对出现、逐文件对照比仓库整洁重要；终局 PR 删除 MoonBit 树后仓库自然成为纯 Go 单树。

### 1.2 目录与模块布局（阶段 0 落地）

```text
go/
  go.mod                 module github.com/zt8989/pi-moon/go · go 1.26 · require github.com/zendev-sh/goai <锁定 tag>
  go.sum                 入库（goai + 8 个传递依赖模块）
  cmd/pi-moon/           main：旗标解析、横幅、子命令 session get/patch、headless / Web 启动、退出码
  internal/
    common/  message/  action/  state/       ← core/common|message|action|state（直译）
    loop/                                 ← core/loop：transition / wiring / reduce / compact_ops / safety（穷举器）
    runtime/                              ← core/runtime：单 goroutine 驱动器、EffectTable、Dispatch、EventSink、budget
    trace/  compact/  context/            ← core/trace（树 + tip + 渲染）/ core/compact / core/context
    provider/                             ← core/provider：config（pi 形状）/ protocol（枚举 + 五接缝）/ goaiwrap /
                                            compat（注入表）/ stream（idle + 累积器）/ usage / errors / effect
    tools/  sys/                          ← core/tools（八工具、截断、execute_shell）/ core/sys（fs / exec / term / tcp）
    session/                              ← core/session：JSONL writer / 回放 / 投影 / JSON Pointer / JSONPath / get / patch
    rpc/  ext/  rtools/  packages/        ← core/rpc|ext|rtools|packages（阶段 6）
    plugins/oppi                         ← 内置插件：oppi 派生行为（P1–P4），经阶段 2 预留的插件接缝覆盖核心默认（阶段 3）
    web/                                  ← cmd/pi-moon/webpage_*：server / bridge / stream / registry / dist（embed）
testdata/golden/         仓根共享：MoonBit 版录制的语料（§3.2），Go 测试用相对路径读取
scripts/record-golden.mjs   录制代理（§3.2）
.github/workflows/go.yml   Go 的 test / lint / vet（§5.3）
```

`internal/` 下的包不对外暴露：pi-moon 不是库，禁止外部 import 可以让后续重构不受兼容性约束。目录名与 `core/*`、`cmd/pi-moon` 一一对应，方便「按文件直译」与评审对照。

### 1.3 能力覆盖清单（Go 版 pi-moon 要做到的）

> 自 r5 起仅 C3（工具）的行为基准改为上游 pi 的 tools（§0.4）；其余行的「行为规范来源」仍是 MoonBit 冻结实现 + golden 语料。

| # | 能力 | Go 版形态 | 行为规范来源 |
| --- | --- | --- | --- |
| C1 | **Provider 双协议** | `openai-completions`（Chat Completions）与 `anthropic-messages`（Messages）两条必做；`openai-responses` 作为第三协议 opt-in（goai 已带实现，关闭 #61）。pi 形状配置（`models.json` 三种旧形状 / `auth.json` / `settings.json`、12 个内置 provider、解析优先级、`<ID>_API_KEY` 环境变量）、`compat` 表（六种 `thinkingFormat`、`maxTokensField`、`requiresReasoningContent`、`requiresToolResultName`、`forceAdaptiveThinking`、`thinkingLevelMap` 显式 null）、模型级 `headers`、空闲「无模型事件」语义、`--max-call-time`、错误分类表、`http <code>: <type>: <message>` 文案 | [docs/provider.md](../provider.md) |
| C2 | **Agent loop** | 三张表（迁移 / 接线 / effect）纯函数化：`Cmd` 是数据、重试由 reducer 掌管（`llm_attempts < max_llm_attempts`，同一 step 容器）、turn / step 两层容器、steer / followUp 两队列、轮数上限、`/continue` 尾消息修复、tip 规则、防死循环 budget；**usage 六字段**（input / cache_read / cache_creation / output / reasoning / total）+ 成本公式；单 goroutine 驱动器（§3.1 阶段 2） | [docs/loop.md](../loop.md) |
| C3 | **工具（双态：默认 = pi 上游形态，插件 `oppi` = P1–P4，D10 / D11）** | **默认态**按 `packages/coding-agent/src/core/tools/*.ts`：bash `timeout` 可选且无默认超时、结果形状 `output` / `truncated` / `full_output_path` / `exit_code` / `wall_time_seconds`；输出处理按 `output-accumulator.ts`（滚动缓冲 + 超限落临时文件）；截断按 `truncate.ts`（bash 尾部截断，最后 2000 行 / 50KB）；`edit` 归一化后匹配；`read` 大图缩放；`find` 走 `fd` 且尊重 `.gitignore`；默认暴露面 `read / bash / edit / write`（powershell 内置、可经 `defaultTools` / `-t` 开启）。**插件开启态**（`--plugin oppi`）按 MoonBit P1–P4 实现覆盖 bash / read / edit / write 与工具相关 prompt：300s 默认超时 + `[took Ns]`、文件直写 + 只读退出前字节 + `ToolProgress` 尾读、`truncate_middle` 头尾截断 + 可检索标记 + 文件去留规则、prompt 瘦身 + unattended 尾注；W4–W6 并入插件（r8 采纳，§0.4） | 默认态：pi `core/tools/*.ts` + `test/bash-*.test.ts`；插件态：MoonBit P1–P4 实现（`docs/tools.md`、`oppi-p1-p4-notes.md`）为规范参照，oppi `extension/oppi.ts` + `tests/scenarios.py` 为来源与对照 |
| C4 | **会话存储** | 单文件 JSONL（`<agent dir>/sessions/--<cwd 编码>--/<ISO>_<UUIDv7>.jsonl`）：header / model.init / message / compact / prompt.init / tools.changed / add / close / project 记录；append-only；回放重算 tip 与会话累计；`session get`（transcript + ref + `--jsonpath` 子集）；`session patch`（投影 + 先验证后落盘 + 字段级 JSON Pointer）；Web 的 `web-bindings.jsonl` 索引与墓碑。**双向字节级兼容**：Go 续写的文件旧二进制可读，反之亦然 | [docs/session.md](../session.md) |
| C5 | **Web 后端** | `net/http`：路由表（静态 `/chat*`、`GET /models`、`POST /anthropic/v1/messages`、`POST/DELETE /anthropic/v1/files{,/{id}}`、`POST /api/abort`、`GET /api/skills`、`DELETE /api/sessions/{id}`（忙时 409）、`/api/sessions`、`/api/new`、`/api/compact`、`/api/sessions/{id}/trace`、`/api/info`、`/v1/tools/asr` 与 `/v1/tools/tts` 回 501 等，以 `webpage_server.mbt` 为准）；出站 SSE 帧状态机（`message_start` 带真实模型、`pi_tool` / `pi_tool_delta` 自定义块、静默期 15s `: keepalive`）；多会话注册表（`x-pi-moon-session` 绑定、同会话排队 3 分钟、unattended 标记与重估、`/api/abort` 定向中断）；400ms janitor 落盘；后台回合在读者断开后继续跑完并落盘；`go:embed` 伺服 vendor chat-demo（严格 CSP、immutable 缓存）；`GET /models` 形状与请求头 `x-pi-moon-*` 契约 | `cmd/pi-moon/webpage_*.mbt`、`web/chat-demo/PI_MOON_PATCHES.md`「未改动的部分（服务端约定）」 |
| C6 | **上下文与技能** | AGENTS.md 一族发现、SKILL.md 注册表（多根 + 包）、`<skills>` prompt 段、`/skill:<name>` 展开、prompt 模板、启动横幅；**P4**：prompt 瘦身（指引两行、`<available_skills>` 整块、内置 `session` 技能首启物化、prompt budget ≤ 2150 字符）+ per-turn 自主收尾 note（`hooks.unattended` 谓词，请求**尾部**注入，head + 历史逐字节不变）——P4（指引瘦成两行、`<available_skills>` 整块、per-turn unattended 尾注）属于插件 `oppi` 的开启态（D11），默认态的 system prompt 按 pi 的 toolGuidelines / promptGuidelines 组成；内置 `session` 技能物化是核心功能，两态都保留（§0.4） | [docs/context.md](../context.md)、提交 04f8285 / b42550a / 143ac22、pi `system-prompt.ts` |
| C7 | **上下文压缩** | pi 切点算法（不切 toolResult、turn-prefix 摘要、最近合法切点）、三条触发（manual / threshold / overflow）、三个守卫、小窗口夹紧（reserve ≤ 20%、keepRecent ≤ 50%）、失败绝不改状态、摘要是普通消息、`compact` 记录整份替换 | [docs/compact.md](../compact.md) |
| C8 | **轨迹树** | `add` + `close` 增量、tip 规则（只有闭合的对话族节点推进 tip，error 不推进）、装载族推迟到第一句话；CLI stderr 的轨道树渲染（`--no-trace` 关） | [docs/loop.md](../loop.md)「轨迹树的 tip 规则」、`core/trace` |
| C9 | **async safety 性质** | P1–P5 性质语料、有限深度穷举器（21 条 action 深度 3 + 中断子集深度 5，状态指纹去重）、组合检验（宿主不自觉剧本）——三者只依赖 reducer，原样移植 | [docs/async-safety.md](../async-safety.md) |
| C10 | **ext 宿主 / rtools / packages** | 行协议直译 + bun 宿主脚本不动（阶段 6，可降级，见 §2） | [docs/extensions.md](../extensions.md)、[docs/remote-tools.md](../remote-tools.md) |
| C11 | **CLI 旗标对齐** | 27 个长旗标（附录 A）+ 短旗标（`-p/-P/-m/-t/-xt/-s/-c/-i` 等，以 `--help` 输出为准）；stdout 只有模型回答、诊断全在 stderr；`--list-models`；退出码口径（参数 / 配置 / 网络错误 = 1） | `cmd/pi-moon/main.mbt` |

### 1.4 非目标

- 不改 `web/chat-demo` 前端（含补丁）；不复活 TUI；不加新功能（Responses 服务端工具、WebSocket、Conversations、OAuth、系统代理配置项都不进迁移范围，只登记）。
- 本计划不改 MoonBit 源码；MoonBit 代码的删除在终局 PR 内完成（§5.5），合并前需 owner 批准。
- 以下**不是**迁移差距（调研 §1.3 已核实）：TUI、ReadConsoleInputW、CJK 宽度、diff 渲染。

## 2. 舍弃候选清单（供 owner 拍板）

| # | 候选 | 建议 | 理由 | 影响与善后 | 可恢复性 |
| --- | --- | --- | --- | --- | --- |
| X1 | **js 后端（`--target js` 的 Node headless CLI）** | **舍弃（已拍板：owner 确认无真实用户依赖 `--target js`）** | Go 没有等价物（`GOOS=js` 无 `os/exec`、无真实 fs）；MoonBit 侧 js 后端本身是「第二后端」，README 自述 Web UI 仅 native；`moonbitlang/async` 的 js 实现也在迁移变动中 | open #71（js 目标 Web UI）、#48（js ToolCallDraft panic）随之 wontfix；`*_js.mbt` 不迁。**迁移前需 owner 确认无真实用户使用 `--target js`** | 需要 Node 部署时用 Go 单二进制替代，无功能损失 |
| X2 | **ext 宿主与包扩展系统**（bun 宿主发现、FNV 缓存键、`--ext`、`packages`、Windows junction、pi node_modules 解析） | **降级：延后到阶段 6（已拍板）** | 扩展默认不装载（README「升级：扩展默认关闭」），迁移主线（headless + Web）不依赖它；协议本体小（`core/rpc` 235 行）但宿主边角多（`.cmd` 垫片、junction、缓存键 sidecar）。舍弃 vs 延后的区别只在阶段 6 做不做，建议先保留阶段 6 | 70 个 pi 官方示例扩展装载率是现状验收面，降级期无此面；`ext_host.mjs` 原样保留 | 高：协议与宿主脚本不变，随时可补 |
| X3 | **rtools 远程工具**（TCP 宿主、`--remote-tools`、`--managed` 拉起、`tool_host.mjs`） | **降级：与 X2 同批，阶段 6 尾部（已拍板）** | 与 ext 同构（同一条行协议），ext 做完后增量约 860 行；但它是「手脚机器」部署方案，可能正在使用 | 降级期 Go 版无 `--remote-tools`；`tool_host.mjs` 保留 | 高 |
| X4 | **trace 树的 lazygit 风格渲染**（`render_tree`，UTF-16 截断） | **降级渲染、保留数据模型** | 树与 tip 规则是内核一部分（会话 `add`/`close`、`session get`、Web `/trace` API 都依赖），不能丢；stderr 渲染是纯展示，666 行，可先做简化缩进树 | 阶段 7 若有余力再做完整渲染；`--no-trace` 语义不变 | 高 |
| X5 | **MoonBit 特有的 compact 语义细节** | **全部保留移植（已拍板）**；仅舍弃从未实现的 `customInstructions` / 分支摘要 | 每条规则都是踩坑定下来的（不切 toolResult、turn-prefix、小窗口夹紧防死循环、失败不改状态、环停下才压缩）；舍弃任何一条症状是「压缩后模型不知道在干嘛」或「压了还超」死循环，难归因。Go 版顺手把 overflow 判定换成 goai 的 9 条正则表（来自 opencode，比现状的几条更全）——这是升级不是舍弃 | 无 | — |
| X6 | **read / write / edit / grep / find / ls 五个非暴露内置工具** | **保留实现，维持不暴露**（与现状一致） | 代码量小，`-t read` 逃生口与 pi 对齐；`find` 的自写 glob 用 `bmatcuk/doublestar` 替代（`*`/`?`/`**`/`[...]` 语义一致，不读 `.gitignore` 同现状） | 无 | — |
| X7 | **`cmd/main` 离线演示**（假 provider / 假工具看两棵轨迹树，242 行） | **降级：阶段 7 视余力；默认不做** | Go 版用 `go test` 的假 effect 表 + mock 上游可覆盖同样的演示 / 验证目的 | README 的离线演示一节改写或删除 | 高 |
| X8 | **`scripts/moon.sh`、`cc-glibc231`、`vendor/tui` 子模块、`scripts/embed-*.mjs`** | **舍弃（随终局 PR 删除，§5.5）** | Go 静态单二进制不需要 glibc 包装；embed 脚本由 `go:embed` 取代；`vendor/tui` 自 TUI 移除后已未检出，`.gitmodules` 与 README 的过期文字一并清理 | 删除清单 §5.5；`embed-*.mjs` 在 owner 的「.mjs 工具保留」清单内但已无调用方，建议一并删除（owner 勾选） | — |
| X9 | **OAuth 凭证、系统代理配置项（`--proxy`）、阶梯价 / `cacheWrite1h`** | **维持现状：不支持，不进迁移范围** | 现状即不支持；它们是功能而非迁移面。注意 Go 的 `net/http` 默认读 `HTTP_PROXY/HTTPS_PROXY`（MoonBit 侧不读），这是行为差异，登记在附录 C | 后续以独立 issue 处理 | — |
| X10 | **W1–W9 中尚未实施的项** | **不是舍弃：整体改挂 Go 版里程碑（已拍板，MoonBit 侧不再实施）** | issue #82 无进展评论，基线后提交只有 P1–P4；在 MoonBit 侧做完再迁 = 双重实现。W2（thinking 回放）、W3（输入模态）在 goai 上成本更低（goai 原生支持 signature 回放与 `InputModalities`）；W8（oppi `tests/scenarios.py` 12 场景，pi 列 = 默认态、oppi 列 = 插件开启态）作为两态契约测试（§0.4 / §3.1 阶段 3）；r7 起 W1 随 P1 进插件，W4 / W5 / W6 随 oppi 插件落地（r8 采纳；#82 标注），W2 / W3 属 provider / 默认态，W7 / W9 另立 issue | #82 重标 milestone | — |

| X11 | **goai 能力边界之外的 OpenAI Responses 新特性**：Responses WebSocket 模式（`client.Responses.Connect`）、Conversations、服务端工具（web_search / file_search / computer_use 等）的类型化支持、服务端 compaction | **舍弃（不进迁移范围）** | 基座为 goai，其 Responses 实现覆盖请求体 / 流事件 / usage / 错误的 pi-moon 主需求（#61 的范围），上述新特性 goai 未提供或未类型化；官方 SDK 自组装方案及其 HTTPS 强制约束一并作废、不适用 | 日后需要时另立评估 issue（届时仍以「升级上游 tag」为唯一途径，不 fork）；`store:false` 无状态口径不变 | 低 |
| X12 | **goai 现有行为与 pi-moon 口径的 5 处差异**（原拟打补丁，现按「应用层绕过 / 舍弃」处理，见 §4.3）：① 库内 `os.Stderr` 写入；② `OPENAI_BASE_URL` / `OPENAI_API_KEY` 环境变量回落；③ OpenAI 线无 `WithBodyTransformer`；④ Responses 默认开启；⑤ `cacheReadTokens` 取「非零」而非「存在」 | **①②④ 应用层绕过；③⑤ 舍弃对应能力 / 接受差异** | 不修改依赖是硬约束；①④ 在 goai 公开 API 之内即可规避；③ 的影响面只有 OpenAI 线的几项请求体改写（空 `tools: []` 变通、工具结果 `name` 字段，Anthropic 线的改写不受影响）；⑤ 的差异只在「显式 0 且回落键非零」的边缘场景 | ③ 的两项变通降为「已知边界」并写进 README；⑤ 登记附录 C | 低 |
| X13 | **工具扩展项（已定案关闭，r7）** | **定案**：核心默认按 pi 上游形态（T1–T6 全部按 pi 侧：无默认超时、滚动缓冲 + 超限临时文件、尾部截断 2000 行 / 50KB、默认暴露面 `read / bash / edit / write`、归一化 edit、read 缩放）；oppi 派生的 P1–P4 做成插件 `oppi`（D11），`ToolProgress` 随插件保留（MoonBit P2 口径）；W4 / W5 / W6 并入插件（r8 采纳，12 场景全过）；W7 工具心跳、W9 成本看板不进本轮（另立 issue） | 两态都有来源与对照（§0.4） | 插件在阶段 3 实现；W7 / W9 开 issue | — |

## 3. 阶段划分

### 3.0 总览

| 阶段 | 目标 | 验收面 | 工作量 | 依赖 |
| --- | --- | --- | --- | --- |
| **0 脚手架与基线** | `go/` 目录、`go.mod`（1.26）、goai 上游 tag 锁定、CI、golden 录制器与首批语料 | `go build ./...` 空壳过；CI 绿；≥ 1 份完整 provider 语料 + 录制流程文档 | M | — |
| **1 provider 层** | goai 封装 + 五接缝 + compat 注入 + idle 语义 + usage 六字段 + 错误分类 + ProviderHooks；`openai-responses` opt-in | golden 语料请求体逐字节 / 事件序列 / usage / 错误分类一致；magpie 实跑 `reconcile-usage.mjs` 误差 0；mock 全模式过 | M–L | 0 |
| **2 内核直译** | common / message / action / state / loop / trace / compact / context / runtime（单 goroutine 驱动器）；**预留插件接缝**（工具行为可被插件覆盖） | 穷举器状态指纹集合与 MoonBit 一致、零违规；loop / runtime / async_safety / composition 语料全绿；假插件覆盖 bash 后不变量仍成立、未启用时逐字节一致；`go test -race` 绿 | L | 0；接口依赖 1 的 `LanguageModel` 消费面 |
| **3 tools + sys** | 八工具双态（默认 = pi 上游形态；插件 `oppi` = P1–P4）、截断、`execute_shell`、Windows Job Object、代码页 / VT | 两态分开：默认态 = pi `test/bash-*.test.ts` + `scenarios.py` pi 列；插件开启态 = `scenarios.py` oppi 列 + MoonBit P1–P4 用例 + 工具类 golden；Windows + WSL 双平台运行记录 | L | 2（接缝） |
| **4 session** | JSONL writer / 回放 / 投影 / JSON Pointer / JSONPath / get / patch / UUIDv7 | 字节级双向兼容；session / transcript / pointer / jsonpath 语料 | L | 2 |
| **5 Web 后端** | `net/http` 路由、SSE 帧状态机、注册表 / 绑定 / janitor、multipart、embed | 前端零改动；`PI_MOON_PATCHES.md` 服务端约定契约测试；`webpage_wbtest` 帧序列 | M–L | 2、4 |
| **6 ext / rtools / packages** | 行协议、bun 宿主 spawn、缓存键、远程工具 TCP 客户端 | 70/70 示例扩展装载；假宿主 + 真 bun 用例；rtools 故障剧本 | M（可降级，X2/X3） | 3 |
| **7 CLI 与切换** | 旗标、子命令、横幅、退出码、trace 渲染、README / docs 同步、发布物 | `main` / `session_cli` / `prompt` 语料；prompt budget 断言；旗标对照表；三平台二进制 | M | 1–6 |

合计约 17.5–24 人周 ≈ 4–5.5 人月，加评审返工取 4.5–6 人月。阶段 2 与 1 可并行（1 先冻结消费接口）；3 与 4 可并行；MoonBit 主线已完全冻结（D5），终局 PR（`go/` 全部代码 + 删除 MoonBit 代码）在全部阶段完成并总验收后一次性合入 master（D4 / D9）。

### 3.1 各阶段详述

#### 阶段 0 · 脚手架与基线（M）

- **目标**：让后续每个阶段都有「可直接跑的验收命令」。
- **工作项**：
  1. `go/` 目录与 `go.mod`（`go 1.26`；本机 go1.25.7 需升级，go.dev 当前稳定版 1.27.5 / 1.26.12）；空壳 `cmd/pi-moon` 与 `internal/*` 包骨架。
  2. goai 依赖：`go.mod` 直接 `require github.com/zendev-sh/goai v0.11.0`（上游 tag，2026-10-31；若阶段 0 时上游有更新 tag 则取最新 tag 并记入本计划），`go.sum` 入库；**不 fork、不 vendor、不打补丁**。升级策略见 §4.3。原拟的 5 处补丁改为应用层绕过 / 舍弃（清单见 §4.3）。
  3. CI：`.github/workflows/go.yml`（§5.3）。
  4. **golden 录制器** `scripts/record-golden.mjs`：透明代理——MoonBit 二进制把 `baseUrl` 指向它，它转发到真上游或 mock，落盘请求头 / 请求体 / 原始 SSE 字节（含分块边界与时间戳）；录制清单 `manifest.json` 记录二进制 commit、模型、旗标。
  5. **行为规范冻结**：把 `docs/*.md` + P1–P4 对账文档标记为「MoonBit 版 = 行为规范」；在 `docs/plans/` 下建 `go-behavior-baseline.md` 索引（指向各文档与提交号）。MoonBit 主线已完全冻结（D5）：冻结基线 = P1–P4 收尾全部合入后的 master 提交（查证日为 `2963739`，已含评审修复 F1–F6；若仍有收尾提交，以其为最终基线并回写索引），之后 MoonBit 侧不再有任何行为变更需要同步。索引里**工具条目另记基准列**（§0.4 三方对照表的 pi 路径 `fb582c9` 与 oppi 路径 `7524422`），其余条目只有 MoonBit 一列。
- **验收**：`cd go && go build ./... && go vet ./... && go test ./...` 通过；CI 在 windows / ubuntu 两平台绿；`testdata/golden/provider/anthropic-basic/` 一份完整语料（两轮工具往返）可用 Go 测试回放。
- **GLM 评审重点**：依赖版本锁定与升级策略是否落实（无 `replace`、无补丁）；录制器是否忠实（分块边界、keepalive、CRLF 都要保留）。

#### 阶段 1 · provider 层（M–L）

- **目标**：`internal/provider` 可替换 MoonBit 的 `core/provider`，被内核当作 effect 表使用。
- **工作项**：按 §4.2 的封装设计实现 config / protocol / goaiwrap / compat / stream / usage / errors / effect 八个文件组；`openai-responses` 第三协议（opt-in，默认仍发全量 input、不带 `previous_response_id` / `store`）；`ProviderHooks`（`should_abort` 轮询、`on_delta` 写终端、`unattended` 谓词与尾部 note 注入）；mock 上游移植为 Go `httptest`（保留 node 版供录制）。
- **验收**：
  1. golden 语料：每种协议 × `thinkingFormat` × thinking 档位的请求体，规范化 JSON 后逐字节一致；流事件序列（协议无关事件 + idle 判定标记）一致；usage 六字段与 cost 一致；错误分类（状态码表、anthropic 信封 `overloaded_error` / `rate_limit_error`、流中 `data: {"error"}`、`stop_reason` 映射）一致。
  2. mock 全模式：`--split`（分片跨行）/ `--ping`（心跳不续命）/ `--crlf` / `--no-stop`（截断）/ `--status 401|429|529`。
  3. 真网关：`http://gw:3425/v1`（magpie，明文）实跑 `-p`，`node scripts/reconcile-usage.mjs` 逐字段误差 0。
  4. P4 的 unattended note：OpenAI 线末条 system 消息、Anthropic 线 system 末块，head + 历史逐字节不变（T23 / T23b 移植）。
- **已知差异处理点**（附录 C）：`cacheReadTokens` 「存在 vs 非零」（接受 goai 口径）、工具结果 `name` 字段与空 `tools: []`（OpenAI 线舍弃这两项变通）、Anthropic 中途 system 折叠、`stream_options`——能用 ProviderOptions 注入或 Anthropic 线 `WithBodyTransformer`（goai 公开选项）解决的用之；OpenAI 线无法改写的请求体差异按 X12 舍弃。

#### 阶段 2 · 内核直译（L）

- **目标**：reducer / 接线 / 运行时在 Go 上语义等价；**并预留插件接缝**（r7，owner 要求）：循环需提供工具行为被插件覆盖的接缝（接口 / hook 形态，对标 oppi 替换 pi 内置工具的方式），供阶段 3 的 `oppi` 插件与阶段 6 的扩展注册覆盖。
- **设计要点（与调研 §3.1 一致，具体化）**：
  - **单 goroutine 驱动器**：环 goroutine 上 `select` 外部 action 队列与 deferred effect 队列；effect 在自己的 goroutine 跑，只通过 channel 回传 action，**不持有 `AgentState` 指针**（启动时快照 prompt / messages / tools / hooks）。
  - **同步归约**：`Dispatch.send(action)` = 发送 + 等待环 goroutine 归约完成的回合（rendezvous），精确对应 MoonBit「`dispatch.send()` 当场归约」——流式回调后立即读 state 的测试语料可以原样移植；若 profiling 显示开销（SSE 增量毫秒级）再去掉回合。
  - **取消**：`context.Context` 传到每个 effect；`AbortRequest` 归约后由驱动器把 `aborted` 镜像到原子标志，`ProviderHooks.should_abort` 轮询该标志（reducer 本身保持纯函数）。
  - Go 无 sum type：`AgentAction` / `Cmd` / `Content` 用 `interface` + 类型开关，载荷用结构体变体；`AgentState` 60 余字段直译。
  - 时间由调用方注入（`now` 参数），reducer 不读时钟、不读环境。
  - **插件接缝（r7）**：对标 oppi 的接入形态（pi 的 `registerTool` 同名覆盖 + `before_agent_start` 改写 system prompt）：① **分层工具注册表**（builtin → plugins，同名后者覆盖），`RunTools` 与声明面只认注册表，声明面 = 执行面；② **system prompt 组装钩子**（插件可替换工具相关段落）；③ **请求组装钩子**（尾部 system note 注入，P4 的 unattended 尾注）；④ **工具定义由注册项提供**（描述 / schema 随插件变，P1 把超时值写进描述）；⑤ **进度事件开关**（注册项声明是否产生 `ToolProgress`）；⑥ **插件配置**（启用清单与参数，如默认超时秒数）。接缝在阶段 2 定义接口并用假插件测试；核心路径不得依赖任何插件包（未启用时与默认行为逐字节一致）。
- **验收**：`loop_wbtest`（39 个测试块）/ `runtime_wbtest`（14）/ `async_safety_wbtest` / `model_check_wbtest`（21 action 深度 3 + 中断子集深度 5，**状态指纹集合导出为文件与 MoonBit 侧逐项比对**）/ `composition_wbtest` 全部移植并通过；`go test -race ./...` 绿；P1–P5 性质每条至少一个场景；**假插件覆盖 bash 后环行为不变**：P1–P5 性质、穷举器、composition 语料在「假插件开启」下同样全绿，且未启用插件时请求体与 action 序列与无接缝版逐字节一致。

#### 阶段 3 · tools + sys（L）

- **目标**：C3 的两态行为在 Windows 与 Linux 上成立：**默认态** = pi 上游形态，对照 pi `core/tools/*.ts` 与其测试；**插件开启态**（`--plugin oppi`）= MoonBit P1–P4 实现，对照 oppi `extension/oppi.ts` 与 `tests/scenarios.py` 的 oppi 列（W8，§2 X10）；W4–W6 并入插件一并覆盖（r8 确认）。
- **工作项**：**默认态**（`internal/tools` / `internal/sys`）：八个工具定义 / 执行 / `resolve_tool_selection`（默认表 `read / bash / edit / write`，powershell 内置可开）；`output-accumulator.ts` 的滚动缓冲 + 超限临时文件；`truncate.ts` 的头 / 尾截断（bash 尾部 2000 行 / 50KB）；`edit` 归一化匹配；`read` 大图缩放（Go 图片库）；`find` 尊重 `.gitignore`（`fd` 不可用回退自写遍历）；`execute_shell`：`os/exec` + Unix `Setpgid` 进程组 + 显式超时时杀进程树（`cmd.Cancel` + `WaitDelay`）、Windows Job Object（`JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE`，约 40 行自写）；`spawn_session` 常驻宿主（stdin 关闭即退）；终端三件事（`x/term.IsTerminal`、`SetConsoleMode` VT、`SetConsoleOutputCP(65001)` + 退出还原）；bun / pwsh 定位保留「找 `.cmd` 旁边真 exe」策略。**插件 `internal/plugins/oppi`**：按 MoonBit P1–P4 移植——bash 默认超时（配置、`0` 关闭、上限 24h、非法值回落并记诊断）+ `[took Ns]` + 超时文案按平台说实话；文件直写（`<OS 临时目录>/pi-moon-bash.<pid>.<rand>/output-<n>.log`）+ 只读退出前字节 + 100ms `ToolProgress` 尾读 + 8MB 上限 + 文件去留规则；`truncate_middle`（头 1/3 尾 2/3、2000 行 / 50KB、标记单一事实源）；prompt 瘦身 + unattended 尾注（经请求组装钩子）；W4 `\r` 折叠 / W5 别名与缺参全表 / W6 `edits[]` + diff 回显 + 图片带路径（r8 已采纳并入）。
- **验收**：两态分开跑，全部在 Windows 与 WSL 双平台留运行记录（照 P1–P4 notes 的格式）。**默认态**：① pi 的 `test/bash-executor-truncation.test.ts`、`bash-close-hang-windows.test.ts` 等用例；② oppi `tests/scenarios.py` 12 场景的 **pi 列**期望（Linux 侧 Docker + `mock_llm.py` 驱动 Go 二进制，`-p` 指向 `http://127.0.0.1:<port>/v1`，goai 明文直连；Windows 侧等价 Go 测试）；③ 默认表、无默认超时、尾部截断、归一化 edit 各一条契约测试。**插件开启态**：① `scenarios.py` 12 场景的 **oppi 列**期望（12 个全部必过：6 个依赖 P1–P4、5 个依赖 W4–W6（r8 并入）、`write` 两态同）；② MoonBit `tools_wbtest` 的 P1–P4 用例（T1–T5 / T11–T13 / T17 / T18 / T22）与 `sys_wbtest` 语料作为插件规范参照回放；③ 工具类 golden（MoonBit 录制 = 插件开启态）按 MoonBit P1–P4 断言，差异标 `deviation-from-baseline`；④ 从 `oppi.ts` 提炼的单元用例（`truncateMiddle`、`\r` 折叠）；⑤ 截断标记在 Web 卡片的补回（与阶段 5 联调）。两态都要：§0.4 负面 / 正面清单逐条有对应用例。
- **注意**：W1（超时对前台进程组发信号、放过后台）在 Go 侧按 `Setpgid` + 组信号实现，不等 MoonBit 侧（D7）。

#### 阶段 4 · session（L）

- **目标**：C4 的全部行为，**双向字节级兼容**。
- **设计要点**：`bufio` + `encoding/json`；`encoding/json/v2` 仅 Go 1.27 有，`go.mod` 钉 1.26 时用 `json.RawMessage` + 自写严格解码实现「严格解码 + 前向兼容」双口径（消息类型判别、content 块字段检查照 `decode_message_strict`）；UUIDv7 用 `google/uuid.NewV7`；JSON Pointer 三语义（replace / delete / insert_after）与 JSONPath 子集（附录 A 文法）直译，不引库；字段顺序、省略规则、数字格式以 golden 文件为准，必要时手写编码器。
- **验收**：MoonBit 写 → Go 续写 → MoonBit 读回，反向亦然，逐字节一致；`session_wbtest`（88）/ `transcript` / `pointer` / `jsonpath` 语料；`session get --jsonpath` 与 `session patch`（含 `ops[]`、字段级 `path`、校验失败文件不动、`written:true` 边界）；`web-bindings.jsonl` 墓碑语义。

#### 阶段 5 · Web 后端（M–L）

- **目标**：前端零改动。**Go 版功能面在本阶段齐全**；MoonBit 主线已完全冻结（D5），集成分支继续推进阶段 6–7。
- **工作项**：`http.ServeMux`（Go 1.22+ 方法 + 通配路由）；出站 SSE 用 `http.Flusher` + `http.NewResponseController` 手写帧（含 `pi_tool` 自定义块、15s keepalive）；注册表 `sync.Mutex` + map；janitor `time.Ticker`；`mime/multipart`；`go:embed`（`web/chat-demo/dist` 由构建步骤复制到 `go/internal/web/dist`，`embed` 不能引用包目录之外的文件；提交占位 `index.html` 保证干净克隆可编译）。
- **验收**：`PI_MOON_PATCHES.md`「未改动的部分（服务端约定）」每条一个契约测试；`webpage_wbtest` / `webpage_unattended_wbtest` / `webpage_card_wbtest` 帧序列；用 vendor 页面真开浏览器冒烟（同源路由、CSP、模型标注、工具卡片、unattended 标记）；长工具执行 ≥ 2 分钟不收流（#80 的心跳行为）。**删除预演**（终局 PR 的前置核对）：在临时分支按 §5.5 清单执行删除，把 `core/ext/host/ext_host.mjs`、`core/rtools/host/tool_host.mjs` 迁到 `go/internal/ext/host/`、`go/internal/rtools/host/`（阶段 6 的 `go:embed` 从这里取），然后 `go build ./... && go test -race ./...` 仍全绿、`git ls-files` 无 MoonBit 残留——证明 Go 树不依赖任何 MoonBit 目录；预演分支不入集成分支。

#### 阶段 6 · ext / rtools / packages（M，可降级）

- **目标**：C10。工作项：`core/rpc` 行协议（跨块攒行、跳 log 噪音、id 自检、fatal、一次一条在途）；bun 定位与宿主 spawn（PATHEXT 由 `exec.LookPath` 处理）；FNV-1a64 缓存键；`--ext` 选择；pi node_modules 解析（junction 回落 `mklink /J`）；rtools TCP 客户端与 `--managed` 拉起；宿主脚本 `ext_host.mjs` / `tool_host.mjs` 由 `go:embed` 嵌入。
- **验收**：`serve_wbtest` 假宿主协议组 + 真 bun 组；`rtools_wbtest` 故障剧本；70 个 pi 官方示例扩展装载率不低于现状（70/70）；`select_wbtest` 的偶发 flake（#74）在 Go 侧不复现。

#### 阶段 7 · CLI 与切换（M）

- **目标**：Go 二进制可替代 MoonBit 二进制成为发布物。
- **工作项**：旗标解析（直译现有解析器，`-t a,b`、`--flag=val` 混排，标准库 `flag` 不够用）；`--list-models`、横幅、`session get/patch` 子命令、`-p` headless、`-i` Web、`-s/-c/--session`、退出码；trace 渲染（X4）；README / docs 同步（含删除 TUI / `vendor/tui` 过期文字）；发布物：`GOOS=windows/linux/darwin` 交叉编译；`PI_MOON_BIN` 指向自身。
- **验收**：`main_wbtest` / `session_cli_wbtest` / `prompt_wbtest` 语料（含 prompt budget ≤ 2150 字符断言）；附录 A 旗标对照表逐项勾选；`pi-moon-go` 与 MoonBit `pi-moon` 对同一 golden 语料跑出相同的 stdout（模型回答）与等价的 stderr 末两行（usage）；阶段 7 验收通过后进入总验收（§5.4），终局 PR（加入 `go/` 全部代码 + 删除 MoonBit 代码，§5.5）随总验收通过后开启。

### 3.2 golden 语料设计（阶段 0 落地，各阶段消费）

| 目录 | 内容 | 消费阶段 |
| --- | --- | --- |
| `testdata/golden/provider/<case>/` | `request.json`（规范化请求体）、`request.headers.json`、`response.sse`（原始行，含分块边界）、`events.jsonl`（协议无关事件：Started / Delta / Thinking / ToolCall / Done / Failed + idle 判定标记）、`usage.json`（六字段 + cost）、`error.json`（kind + 文案） | 1 |
| `testdata/golden/tools/<case>/` | 命令、平台、期望结果文本（截断标记、超时文案、`[took Ns]`）、进度快照序列、输出文件去留断言 | 3 |
| `testdata/golden/session/` | 真实会话 JSONL 样本（含 compact / project / tools.changed / add-close）、`session get` 输出、`session patch` 的 ops 与结果文件 | 4 |
| `testdata/golden/kernel/` | 穷举器状态指纹集合（全量，文件）、composition 剧本 | 2 |
| `testdata/golden/web/` | 帧序列（`webpage_wbtest` 断言的序列）、路由表、请求头契约 | 5 |

provider 用例矩阵：两条协议 × `thinkingFormat`（openai / deepseek / zai / qwen / openrouter / together / string-thinking）× 档位（off / low / high，含 `thinkingLevelMap` 显式 null）；Anthropic 预算式 / 自适应 × 工具循环降级；分片工具调用；两拍 usage；mock 的 `--ping` / `--crlf` / `--split` / `--no-stop` / `--status`；流中 `data: {"error"}`；`--max-tokens` 的预算式调整；unattended note 注入。

回放器：Go 测试用 `httptest.Server` 重放 `response.sse`（可按录制的分块与间隔），断言请求体（规范化后）、事件序列、usage、错误分类。**定位（r5 / r6）**：golden 仍是 provider / loop / session / Web 各章节的行为规范；仅工具类 golden（`testdata/golden/tools/`）与「pi + oppi」工具基准冲突时以基准为准——该用例在 `manifest.json` 标注 `deviation-from-baseline`、按基准期望断言、在阶段验收报告列出，不重录（§0.4）。录制纪律：`manifest.json` 记二进制 commit；录制基线 = 冻结后的 master 最终提交（D5），终局 PR 前补录一轮「冻结基线」全量语料，使其与 `pre-go-migration` tag（§5.5）指向的树一致；MoonBit 冻结后不再因行为变更重录（除非录制器本身修正）。

### 3.3 每阶段的工作循环（GLM-5.4 规划 → pi 编码 → GLM-5.4 评审）

1. **规划**：GLM-5.4 基于本文出该阶段详规 `docs/plans/go-phase<n>-<slug>.md`：接口签名、文件清单、语料清单、验收命令、评审清单实例（§7 模板填好阶段专属项）。
2. **编码**：pi 在阶段分支 `zt8989/go-phase<n>`（需拆子分支时 `zt8989/go-phase<n>-<slug>`）上实现，**评审前先 commit**（本仓既有规则：不让评审跑在未提交的工作区上）。
3. **评审**：GLM-5.4 按 §7 清单评审，发现按 F1..Fn 编号（必修 / 建议 / nit，沿 P1–P4 评审的格式）。
4. **修复与复评**：pi 修复 → GLM 复评 → 清零后合入集成分支 `zt8989/go-migration`（D4）；**master 不动**，只在全部阶段完成并总验收后由一次 PR 更新（§5.4）。验收不过的阶段停在原地，不进入下一阶段。
5. 每阶段结束在 `go-behavior-baseline.md` 登记该阶段覆盖的行为规范条目与偏差（附录 C）；工具条目另记「pi + oppi」基准与裁定差异（§0.4）。

## 4. 双协议与网关约束的处理设计

### 4.1 三选一

| 方案 | 内容 | 优点 | 缺点 | 结论 |
| --- | --- | --- | --- | --- |
| **甲** | **goai 的 `provider/openai`（Chat Completions + Responses）与 `provider/anthropic` 作基座，直接依赖上游 tag**；pi-moon 的 compat 表通过 `ProviderOptions` 注入，Anthropic 线另有 `WithURLBuilder` / `WithBodyTransformer`；不自研传输、不改依赖 | goai 不依赖官方 SDK，`WithBaseURL("http://gw:3425/v1")` 明文直连，**无 HTTPS 强制问题**；两条线的请求体 / SSE 解码 / usage / 错误分类已在库内，usage 口径与 pi-moon 一致；`StreamResult` 是 channel，空闲语义可在薄层统一实现；Responses 顺带可用（关闭 #61）；依赖面小（传递依赖 8 个模块） | 单维护者库（255★），且不打补丁意味着 goai 与 pi-moon 口径不一致处只能绕过或舍弃（X11、X12） | **已拍板采用** |
| 乙 | openai-go v4 + anthropic-sdk-go v2 自组装 + 网关走自研轻量 HTTP+SSE（调研推荐） | 类型最全、新 API 第一时间可用；Anthropic thinking 三态一一对应 | openai-go v4 **强制 HTTPS**（远端 `http://` 在鉴权前即失败；`WithUnsafeAllowHTTP()` 仅 localhost / 环回 IP，且绕过代理与自定义 transport），magpie 这类局域网明文网关只能走自研 → 三套传输 + 两套类型体系，归一层工作量翻倍；要求 Go 1.26.9+ / 1.27.2+ 补丁 | **不采用**（2027-01-02 曾短暂考虑后作废，见附录 E）；仅在需要 openai-go 独有能力（Responses WebSocket、Conversations、服务端工具类型化）时另立评估，且那些能力已按 X11 舍弃 |
| 丙 | 全自研 HTTP+SSE（MoonBit 直译） | 最贴现状、零第三方风险 | Responses 要手写第五条线格式（调研估 2–3 人周），与 owner「基于 goai」指令冲突 | 不选 |

### 4.2 goai 封装设计（五接缝的落点）

pi-moon 的「一个 `Protocol` 枚举 + 五个接缝」保留，但接缝的实现只分两层：**goai 组装 → 薄层注入**（不改依赖，缺口按 X11 / X12 舍弃）。

| 接缝 | MoonBit 现状 | Go 版落点 |
| --- | --- | --- |
| ① URL | `Protocol::url`（baseUrl 归一尾斜杠、`/v1` 判定） | goai `WithBaseURL`；Anthropic 的 `/v1/messages` 判定用 `WithURLBuilder`；OpenAI 的 `/chat/completions` / `/responses` 由 goai 拼接 |
| ② 请求头 | `x-api-key` + `anthropic-version`；OpenAI `Authorization: Bearer`；模型级 `headers` 合并 | goai `WithHeaders` + `provider.StaticToken`；不发 `Authorization` 的 Anthropic 口径由 goai 内部处理，golden 校验 |
| ③ 请求体 | `request.mbt` / `anthropic_request.mbt` 直译 | goai `GenerateParams`（System / Messages / Tools / MaxOutputTokens / Temperature / ProviderOptions）；compat 表 → `ProviderOptions` 注入：`thinking: {type: enabled}`（deepseek / zai）、`enable_thinking`（qwen）、`reasoning: {effort}`（openrouter）、`reasoning: {enabled}`（together）、`reasoning_effort`、`thinkingLevelMap` 显式 null 时不注入；Anthropic：`thinking: {type: enabled, budgetTokens}` / `{type: adaptive}` + `effort`；`maxTokensField` → `WithUseMaxCompletionTokens`（goai 的 true/false 强制 `max_completion_tokens` / `max_tokens`，配置映射 1:1）；`requiresReasoningContent` → `PartReasoning` 回放；Anthropic 线的其余改写（预算式工具循环「本次不发 thinking」、`adjustMaxTokensForThinking`、中途 system 折叠）用 goai 公开的 `WithBodyTransformer`；**OpenAI 线没有 body transformer**，其无法用注入表达的改写（工具结果 `name` 字段、空 `tools: []`）按 X12 舍弃，P4 尾部 system note 以末条 system 消息进 `Messages`，由 golden 校验 |
| ④ 流解码 | `parse_sse_line` / `anthropic_sse.mbt` → `SseEvent` → `StreamAccumulator` | goai `DoStream` 返回 `StreamResult.Stream`（`<-chan StreamChunk`）→ 薄层把 chunk 归一为协议无关事件 → `StreamAccumulator`（tool_calls 按 id / index 拼片）；**空闲语义在薄层**：`select` 读 chunk 与 idle 计时器，只有「模型事件」（文本 / 思考非空增量、tool_call、usage、finish）重置计时，心跳 / 空包不续命；TTFT 与流上空闲共用一个预算（`DoStream` 在子 goroutine 等响应头，同一计时器覆盖） |
| ⑤ 错误信封 | `http_failure` 文案 + 分类表 | goai `APIError{Message, StatusCode, IsRetryable, ResponseBody}` 与 `ContextOverflowError`（9 条 overflow 正则）→ 薄层映射到 `LlmErrorKind`；文案保持 `http <code>: <type>: <message>`（从 `ResponseBody` 重解析以保留 `type`），`error.message` 原样进文案（overflow 触发压缩靠它） |

其它薄层职责：pi 形状配置与优先级解析；usage 六字段（goai `Usage` 一一对应）+ cost 公式；两拍 usage 非零替换；`ProviderHooks`（`should_abort`、`on_delta`、`unattended`）；`EffectTable` 的 `RunAgent`；`--max-call-time` 按每次尝试计时。**重试**：直接调用 `model.DoStream`，不经过 `goai.StreamText` 的 `withRetry`（重试只在 reducer）。

### 4.3 依赖策略与 goai 差异的处置（不 fork、不 vendor、不打补丁）

- **依赖形态**：`go.mod` 直接 `require github.com/zendev-sh/goai <tag>`，`go.sum` 入库；无 `replace`、无 `vendor/`。模块 zip 由 `proxy.golang.org` 不可变缓存，上游删库不影响已锁定版本的构建；传递依赖共 8 个模块（附录 B）。
- **锁定与升级策略**：阶段 0 锁定当时最新的上游 tag（查证日为 v0.11.0，2026-10-31；若已发新 tag 则取最新并回写本计划）；此后**每阶段开工前评估一次新 tag**，升级走独立 PR：只改 `go.mod` / `go.sum`，必须跑全量 golden 回归（§3.2）+ magpie 实跑对账（误差 0）+ `go test -race` 全绿后才合；安全修复不等待阶段边界，即时升级。升级后若出现新的口径差异，仍按本节「绕过或舍弃」处理，不引入补丁。
- **goai 与 pi-moon 口径不一致的 5 处处置**（原 r1 拟打补丁，现按 owner 决定改为应用层绕过 / 舍弃）：
  1. **库内 `os.Stderr` 写入**（`provider/openai` 等的 PromptCaching 警告、`generate.go` 空名工具提示）→ **应用层绕过**：pi-moon 的 OpenAI 线不传 `PromptCaching`（本就不用），触发点即不存在；`main` 启动时把 `os.Stderr` 替换为 pi-moon 自己的诊断 writer（库写的是进程级 `os.Stderr` 变量），保证 stderr 只有 pi-moon 的诊断。
  2. **`OPENAI_BASE_URL` / `OPENAI_API_KEY` 环境变量回落**（`provider/openai` 在未显式给 token、或 baseURL 恰等于默认值时读环境变量）→ **舍弃环境变量回落这条语义**：pi-moon 恒显式传 token 与 baseURL，凭证与地址只来自 `models.json` / `auth.json` / `--api-key` / `<ID>_API_KEY`；仅当配置的 baseUrl 恰为 `https://api.openai.com/v1` 且环境里设了 `OPENAI_BASE_URL` 时 goai 会改写地址——登记为已知边界（附录 C），README 说明。
  3. **OpenAI 线无 `WithBodyTransformer`** → **舍弃 OpenAI 线的请求体改写能力**：受影响的只有两项变通——工具结果 `name` 字段（`compat.requiresToolResultName`，配置项保留但不再生效并记诊断）与「历史含工具调用时发空 `tools: []`」（LiteLLM 代理 Anthropic 的变通）——降为已知边界；其余改写要么用 `ProviderOptions` 注入表达，要么在 Anthropic 线用 goai 公开的 `WithBodyTransformer`。
  4. **Responses 默认开启** → **按调用配置**：`ProviderOptions["useResponsesAPI"]` 是 goai 公开 API，薄层在 `openai-completions` 线恒设 `false`、`openai-responses` 线设 `true`；不设 `goaiAutoPreviousResponseID` / `previous_response_id`（保持无状态全量 input）。
  5. **`cacheReadTokens` 取「非零」而非「存在」** → **接受 goai 口径**：薄层只拿到 goai 已归一的 `CacheReadTokens`，在 usage 归一层照用（非零照用、0 按 0）；「`prompt_tokens_details.cached_tokens` 显式为 0 且回落键非零」这一边缘场景无法恢复，按舍弃登记（附录 C）。
  6. （核对项，非补丁）Anthropic `parseSSE` 对 `ping` / `redacted_thinking` / `server_tool_use` 的处理与 pi-moon 的「忽略」口径对照，差异用 golden 锁定。
- **上游风险事实**：255★ / 59 fork / 29 open issues；贡献者 `vietanh85` 195 次提交（约占前十贡献者提交的八成）、`DevLumuz` 24、`gihnius` 10——bus factor ≈ 1；最后推送 2026-11-28、最后发版 v0.11.0（2026-10-31），到查证日已静默 5 周；v0.x 无兼容承诺。

### 4.4 HTTPS 约束（不适用于方案甲，登记备查）

openai-go v4 拒绝向非 localhost / 环回地址的 `http://` 明文端点发送鉴权请求（其迁移指南「Authenticated HTTP」一节；`WithUnsafeAllowHTTP()` 仅放行 localhost / 环回 IP，并绕过代理与自定义 transport）。基座为 goai，该约束不存在：pi-moon 的 magpie 网关（`http://gw:3425/v1`）与 http 的 OpenAI 兼容长尾供应商都由 goai 明文直连。若将来另立评估引入 openai-go，逃逸口只有三种：网关上 TLS、本机 HTTPS 反向代理、钉 v3.74.0（无安全回移，不推荐）。

### 4.5 anthropic-sdk-go 的应用点

**不引入**（已拍板）。保留两个用途：(1) 类型对照参考——`ThinkingConfigParamOfEnabled(budget)` / `adaptive` / `disabled`、`OutputConfig.Effort`、`NewToolResultBlock`、`NewUserMessage` 等形状用来核对 goai 的线格式（golden 录制时对照 SDK 的请求体示例）；(2) 若日后方案甲被推翻，它是备选乙的 Anthropic 组件（Go 1.25+，`option` 包无 HTTPS 强制）。

## 5. 仓库与分支策略、CI、并存期

### 5.1 分支策略（D4：独立分支体系，最后一次 PR 进 master）

- `master`：迁移全程不动 Go 代码；**MoonBit 主线已完全冻结（连 bugfix 也不再，D5）**——在途的 oppi P1–P4 修复收尾后仍合入，其最终实现 = Go 移植的行为规范参照；之后不再有任何 MoonBit 改动。冻结后发现 MoonBit 实现的行为缺陷：不在 MoonBit 修，Go 版按正确行为实现并在 `go-behavior-baseline.md` 登记为「规范偏差」（含理由），golden 语料相应重录或标注。
- 集成分支 `zt8989/go-migration`（已建并推远端，自主分支切出）：Go 迁移的全部工作在这里汇聚；`go/` 树、`testdata/golden/`、`.github/workflows/go.yml`、行为规范索引都在这条线上。
- 阶段分支 `zt8989/go-phase<n>`（需拆子分支时 `zt8989/go-phase<n>-<slug>`）：一阶段一分支，阶段内按「可验收的切片」提交，评审前必须 commit（本仓规则）；评审清零后合入集成分支，**不进 master**。
- **集成分支跟进 master**：每个阶段分支合入集成分支之前，先把 master 最新合入阶段分支（或集成分支），使 go-migration 与 master 的差异始终只有 Go 迁移本身；这样终局 PR 可审、可合。
- master 在冻结后只可能有两类变化：P1–P4 收尾提交（合入即成冻结基线）与非 MoonBit 资产（docs / testdata / scripts）。两者都按「集成分支跟进 master」规则合入集成分支，使终局 PR 的差异只有 Go 迁移本身。
- 语料：`testdata/golden/` 的变更与产生它的代码在同一提交。

### 5.2 MoonBit 代码的去向

由终局 PR 一次性删除（不再有「归档到 `legacy/`」的中间态）：删除与保留清单、验证面、不可恢复点见 §5.5。

### 5.3 CI（GitHub Actions）

**现状**：仓库没有 `.github/` 目录，**没有任何 GitHub Actions 工作流**；现有门禁是本地 `scripts/moon.sh test`（`moon test` 跑 native + js 两个 target）与 `moon check --target js`。因此 Go 的 CI 是**新建**，不是改写；MoonBit 侧的本地门禁在并存期保持原样（不新增 MoonBit CI，除非 owner 要求）。

`.github/workflows/go.yml`：

| 项 | 设计 |
| --- | --- |
| 触发 | 集成分支上已有的 `go.yml` 目前是 `push: master` + `pull_request`；独立分支体系下需在阶段 0 补 `push` 到 `zt8989/go-migration` 与 `zt8989/go-phase**` 的触发（路径过滤 `go/**`、`testdata/golden/**`、`.github/workflows/go.yml`），终局 PR 由 `pull_request` 触发；终局 PR 合并后工作流改造为纯 Go（§5.5）：触发面收回 `push: master` + `pull_request` |
| 矩阵 | `os: [windows-latest, ubuntu-latest]`（macos-latest 可选，D6）× `go: ['1.26.x', '1.27.x']` |
| 步骤 | `cd go`；`go build ./...`；`go vet ./...`；`golangci-lint run`（含 staticcheck / errcheck；gofmt 由 `-l` 检查）；`go test -race -count=1 ./...`（windows / ubuntu runner 均有 gcc；若某 runner 无 gcc 则 `-race` 仅在 ubuntu 跑）；交叉编译检查 `GOOS=linux/windows/darwin`；`go mod verify`（校验模块缓存与 `go.sum` 一致，且 `go.mod` 无 `replace`） |
| 前置 | web 产物：`pnpm --dir web/chat-demo install --frozen-lockfile && pnpm --dir web/chat-demo build`，复制到 `go/internal/web/dist`（CI 用 `--prefer-offline`，与本机约定一致） |
| 与 MoonBit 门禁的对应 | 「js + native 两 target 都要过」→ Go 的「windows + linux 两平台都要过」+ `-race`；「`moon check --target js` 编译门禁」→ 交叉编译检查。MoonBit 门禁随终局 PR 的删除一并消失（`scripts/moon.sh` 不再存在） |

### 5.4 与 MoonBit 主线的并存期（D5：MoonBit 立即完全冻结，终局 PR 删除）

| 时点 | 定义 | MoonBit 树（master） | Go 树（go-migration） | 发布物 |
| --- | --- | --- | --- | --- |
| 并存期（阶段 0–7 全程） | go-migration 上按阶段推进，master 不含 Go 代码 | **已完全冻结：连 bugfix 也不再有**；仅 P1–P4 收尾提交可合入（合入即冻结基线）；已冻结实现 = 行为规范参照，可继续使用 | 按阶段建设、评审、合入集成分支 | MoonBit 二进制 |
| **总验收** | 全部阶段（0–7）完成 | 不变 | 在集成分支上跑总验收清单（下表）；通过后才开终局 PR | MoonBit 二进制 |
| **终局 PR**（D4 / D9） | go-migration → master 一次性 PR：加入 `go/` 全部代码 + 删除 MoonBit 代码 + 保留物 / 文档 / CI 改造（§5.5） | 删除（合并前打 `pre-go-migration` tag） | 成为 master 唯一实现 | **Go 二进制** |

**冻结的即时处置**：open PR #79（webui s3 轨迹标签页，MoonBit 侧功能）随冻结关闭，其需求若有必要改挂阶段 5（Web 后端）后续项；#82（W1–W9）已改挂 Go 版（D7）；#71 / #48（js 目标）随 X1 关闭。

**总验收清单**（在集成分支上、终局 PR 之前）：① 全量 golden 语料回放全绿；② magpie 实跑 `reconcile-usage.mjs` 逐字段误差 0；③ 穷举器状态指纹集合与 MoonBit 一致、`go test -race` 全绿；④ Windows + WSL 双平台 T11–T14 运行记录；⑤ 会话文件双向字节级兼容；⑥ vendor 页面浏览器冒烟（含 unattended 与工具卡片）；⑦ 三平台交叉编译与 CI 两档 Go 全绿；⑧ 附录 A 旗标对照表逐项勾选；⑨ 集成分支已合入 master 最新、冻结基线已回写 `go-behavior-baseline.md`；⑩ 附录 C 的有意差异全部在 README 落档；⑪ 删除预演已通过（阶段 5）且 §5.5 清单逐项核对完毕；⑫ `pre-go-migration` tag 已在合并前的 master 上打好。

规范偏差规则：MoonBit 冻结后若发现其实现的行为缺陷（truncate 边界、unattended 时序等与文档不符），不在 MoonBit 修；Go 版按正确行为实现，在 `go-behavior-baseline.md` 登记为「规范偏差」（写清原行为、新行为、理由），golden 语料相应重录或标注。

### 5.5 MoonBit 删除清单（终局 PR 的后半部分）

**终局 PR 定义**：`zt8989/go-migration` → `master` 的一次性 PR 由三部分组成，评审时按 diff 分开看：① 加入 `go/` 全部代码；② 删除 MoonBit 代码；③ 保留物与文档 / CI 的相应改造。

| 类别 | 路径 | 处置 | 说明 |
| --- | --- | --- | --- |
| **删除** | `moon.mod`、`moon.work` | 删除 | MoonBit 模块与工作区声明 |
| | 19 个 `moon.pkg`（`cmd/main`、`cmd/pi-moon`、`core/*` 17 个包） | 删除 | 随目录删除 |
| | 19 个 `pkg.generated.mbti` | 删除 | 生成物 |
| | `core/**/*.mbt`（17 个包，含 `*_wbtest.mbt`） | 删除 | 源码 28.8K + 测试 18.1K 行；最终态由 `pre-go-migration` tag 保存 |
| | `cmd/**/*.mbt`（`cmd/pi-moon`、`cmd/main`） | 删除 | 含 `webpage_data.mbt` 生成物与 `*_js.mbt` |
| | `core/sys/tty.c` | 删除 | Go 用 `golang.org/x/sys/windows` + `golang.org/x/term` |
| | `.gitmodules` 与 `vendor/tui` 子模块条目 | 删除 | 自 TUI 移除后未检出 |
| | `scripts/moon.sh`、`scripts/cc-glibc231/`（`cc`、`ar`） | 删除 | glibc 2.31 包装，Go 静态二进制不需要 |
| | `.gitignore` 中 `_build/`、`target`、`.mooncakes/`、`.moonagent/` 条目与 embed 相关注释 | 删条目 | 其余条目（`.pi/`、`nul`、chat-demo 产物等）保留 |
| | `MIGRATION-NOTE.md` | 删除（或归档到 `docs/history/`，owner 勾选） | MoonBit 期 JSONPath 交接笔记，对象已冻结 |
| **先迁移再删除** | `core/ext/host/ext_host.mjs` | 迁至 `go/internal/ext/host/ext_host.mjs` | bun 宿主脚本，不是 MoonBit 代码；随 `core/` 整目录删除会误删（阶段 6 `go:embed`） |
| | `core/rtools/host/tool_host.mjs` | 迁至 `go/internal/rtools/host/tool_host.mjs` | 同上 |
| **保留** | `web/chat-demo/`（`PI_MOON_PATCHES.md`、`package.json`、`pnpm-lock.yaml`、`src/`、`rspack.config.ts`；`dist/` 仍不入库） | 保留 | 前端继续伺服，Go `go:embed` 其 `dist` |
| | `testdata/golden/` | 保留 | 行为规范语料，Go 测试消费 |
| | `scripts/record-golden.mjs`、`scripts/mock-anthropic-messages.mjs`、`scripts/reconcile-usage.mjs` | 保留 | 录制 / mock 上游 / 对账工具（后两者的调用对象改为 Go 二进制） |
| | `scripts/embed-chatpage.mjs`、`scripts/embed-host.mjs` | 在 owner 的「.mjs 工具保留」清单内，但已无调用方（`go:embed` 取代）——**建议一并删除，owner 勾选** | 若保留需在文件头注明「已停用」 |
| | `AGENTS.md`、`docs/agents/` | 保留 | 与语言无关（issue / 标签 / 领域文档约定） |
| | `docs/research/go-migration.md`、`docs/plans/go-*.md` | 保留 | 调研、本计划、行为规范索引、各阶段详规 |
| **docs 更新** | `README.md` | 重写为 Go 版（安装、构建、配置、Web UI、`--plugin oppi`）；删除 TUI / `vendor/tui` / `moon run` 过期文字；提示默认工具面按 pi 四件套（read / bash / edit / write），Windows 可用 `defaultTools` 加 powershell | 阶段 7 起草，终局 PR 定稿 |
| | `docs/loop.md`、`provider.md`、`tools.md`、`session.md`、`compact.md`、`context.md`、`async-safety.md`、`extensions.md`、`remote-tools.md` | 保留为行为规范参照；每篇顶部加注「实现已冻结于 `pre-go-migration`，Go 实现见 `go/internal/<pkg>`」，文中 `.mbt` 文件名引用逐篇替换 | 可在终局 PR 前分多次 PR 完成 |
| | `docs/platform.md`（native ↔ js 双后端） | 删除或改写为 Go 平台层说明（`internal/sys`） | js 后端已舍弃（X1） |
| | `docs/plans/oppi-p1-p4-notes.md` | 保留（插件 `oppi` 的行为规范参照：MoonBit P1–P4 实现的运行记录） | 加注「插件规范参照」说明 |
| **CI 改造** | `.github/workflows/go.yml` | 改为纯 Go：触发面只留 `push: master` + `pull_request`；步骤不变（build / vet / lint / `-race` / 交叉编译 / `go mod verify`） | 仓库不再有 MoonBit 门禁 |
| | release 工作流（可选） | 三平台二进制构建 | 阶段 7 评估 |

**删除后的验证面**：
1. `cd go && go build ./... && go vet ./... && go test -race ./...` 全绿（CI windows + ubuntu 两档 Go）；
2. 干净克隆后无 MoonBit 残留：`git ls-files | grep -E '\.mbt$|\.mbti$|moon\.(mod|work|pkg)$'` 为空；`rg -n 'moon run|moon test|moon build|\.mbt' --glob '!docs/**' --glob '!testdata/**'` 为空；
3. `testdata/golden/` 全量回放仍全绿（删除不影响语料）；
4. **chat-demo 页面手动冒烟**（Windows 与 WSL 各一遍）：`go run ./cmd/pi-moon -i` → 浏览器打开 → 新建会话、发一句看流式回复与模型标注、触发一次 bash 工具看卡片与截断标记、页面「停止」、刷新后会话恢复、删除会话（忙时 409）；
5. 三平台交叉编译产物可运行（`pi-moon --help` 与附录 A 旗标对照表逐项一致）；
6. README 的命令逐条可跑。

**不可恢复点提示**：
- **终局 PR 合并前在 master 上打 tag `pre-go-migration`**（指向合并前的 master 提交）：它包含 MoonBit 树的最终态与 `moon.mod` 的依赖声明（`moonbitlang/async@0.22.11`），是唯一能重新构建 MoonBit 二进制、重录 golden 语料的锚点。tag 注释记录 `moon version` / MoonBit 编译器版本（调研查证日最新为 v1.0.0-rc3）与录制 golden 时的构建命令。
- 删除是普通提交，历史仍在 git 里；但 MoonBit 工具链（`moon`）与 mooncakes 依赖包会随时间不可得——任何需要「对照运行 MoonBit 版」的验收必须在终局 PR 前完成（总验收清单即为此设）。
- 回退路径：终局 PR 合并后若需紧急回退，`git revert -m 1 <merge>` 一步恢复全部 MoonBit 代码，Go 侧修复后再重新提交终局 PR。
- 语料一致性：阶段 0 的 `manifest.json` 已记录制二进制 commit；终局 PR 前补录一轮「冻结基线」全量语料，保证语料与 `pre-go-migration` 指向的树一致（§3.2）。

## 6. 风险登记

| # | 风险 | 影响 | 缓解 | 触发信号 |
| --- | --- | --- | --- | --- |
| R1 | **goai 上游风险**：255★、bus factor ≈ 1、v0.x 无兼容承诺、最后推送后已静默 5 周、Responses 默认开启等行为会随上游变；且不打补丁，口径差异只能绕过或舍弃 | 网关兼容性或线格式回归；部分变通降级为已知边界 | tag 锁定 + `go.sum` 入库；升级走独立 PR 并跑全量 golden 回归 + magpie 对账 + `-race`；差异按 §4.3「绕过或舍弃」处理；备选乙随时可切（归一层的接口不变） | 上游发版改了请求体 / SSE 口径；升级回归失败；issue 长期无响应 |
| R2 | **Windows 行为回归**：代码页 / VT 不切则中文乱码；进程树杀不干净；`.cmd` 垫片参数转义（Go issue #69939 仍开放）；路径盘符语义、CRLF、NTFS mtime 延迟、symlink 权限 | T11–T14 类用例在 Windows 失败；后台进程成孤儿 | 终端三件事保留；Job Object；「找真 exe」策略；把 win-ai-harness 那批 Windows 测试债的修法（路径同形换算、UTF-8 显式读、`SetLastModifiedTime`）搬进 Go 测试；CI windows runner | 阶段 3 Windows 运行记录出现「整树被杀」以外的差异 |
| R3 | **usage / 成本口径**：goai「非零」vs pi-moon「存在」（仅显式 0 的边缘场景）；`cache_write` 只认 `prompt_tokens_details`；两拍 usage 非零替换；个别网关两拍自相矛盾；`total_tokens` 缓存双算 | 对账误差非 0、成本展示失真 | golden 锁定；`reconcile-usage.mjs` 误差 0 验收；差异登记附录 C（按 X12 接受 goai 口径） | 阶段 1 对账失败 |
| R4 | **与 W1–W9 并行协调**（R11 双栈维护成本的实例） | 同一行为两处实现、口径分叉 | D7：并存期全程不在 MoonBit 侧实施 W 项，只挂 Go 版里程碑；#82 重标；W8 并入 golden | MoonBit 侧出现 W 项 PR |
| R5 | **单 goroutine 驱动器语义**（数据竞争、取消被吞） | 状态竞争、中断失效 | 同步归约 + state 快照 + `go test -race`；穷举器与 composition 语料原样移植 | `-race` 报告；穷举器指纹集合不一致 |
| R6 | **会话文件兼容**：字段顺序、省略规则、数字格式 | 旧二进制读不了新文件 | 阶段 4 字节级双向验收；必要时手写编码器 | 双向读回 diff 非空 |
| R7 | **Web 前端契约**：帧序列、`pi_tool` 块、`message_start` 真实模型、15s keepalive、`x-pi-moon-*` 头、CSP | 页面功能退化 | `PI_MOON_PATCHES.md` 服务端约定逐条契约测试；浏览器冒烟 | 契约测试失败 |
| R8 | **SSE 细节**：多行 data、CRLF、心跳、空包续命 | 回合无限挂起（#62 复发）或截断 | 薄层「模型事件」判定；mock 全模式；golden 录制保留分块边界 | `--ping` 用例失败 |
| R9 | **行为差异被误判为回归**（附录 C）：Go 默认读代理环境变量、rune 截断、Responses 默认、环境变量回落 | 评审争议 | 附录 C 逐条登记并在 `go-behavior-baseline.md` 标注「有意差异」 | 评审清单出现未登记差异 |
| R10 | **工期与返工**：pi 编码 + GLM 评审循环的返工率；估算 ±40% | 阶段拖期 | 每阶段详规先行；发现按 F1..Fn 编号闭环；阶段验收不过即停 | 单阶段评审轮次 > 3 |
| R11 | **MoonBit 冻结后的规范偏差**：冻结实现里的行为缺陷只能在 Go 版修，规范文档与 golden 语料可能滞后于「正确行为」 | Go 版与冻结实现不一致被误判为回归 | 规范偏差登记（§5.4）；golden 重录或标注；评审清单 B3 逐条核对 | 规范偏差条目开始积压 |
| R12 | **文档与心智**：README 的 TUI / `vendor/tui` 过期文字；「同一概念两种实现」期的术语漂移 | 新人困惑 | GLOSSARY 与 ADR 共用；阶段 7 文档同步 | — |
| R13 | **goai 能力边界**：Responses 新特性（WebSocket 模式、Conversations、服务端工具类型化、服务端 compaction）goai 未提供；OpenAI 线无 body transformer；需求出现时不能靠补丁 | 功能面落后于官方 SDK；部分变通永久降级 | 按 X11 / X12 舍弃并不进迁移范围；需求出现时另立评估，唯一途径是升级上游 tag | 出现 X11 / X12 范围内的需求 |
| R14 | **集成分支与 master 长期并行漂移**：终局一次性 PR 的 diff 巨大、冲突多、回归面集中 | 终局 PR 难审难合，切换日风险集中 | 每个阶段合入前先合入 master 最新，使差异只有 Go 迁移本身；CI 在集成分支与阶段分支上跑（§5.3）；总验收清单（§5.4）全绿后才开 PR；任一阶段验收不过则停在集成分支，master 不受影响 | go-migration 与 master 的非 Go 差异开始积压 |
| R15 | **删除误伤**：`core/` 下非 `.mbt` 的 bun 宿主脚本（`ext_host.mjs`、`tool_host.mjs`）随目录删除会丢失；`.gitignore` / 文档里的 MoonBit 残留 | 阶段 6 无宿主脚本可嵌；仓库残留过期内容 | §5.5 清单「先迁移再删除」；阶段 5 删除预演；删除后验证面第 2 条的残留检查；`pre-go-migration` tag 可恢复 | 预演分支 `go build` 失败 |
| R16 | **双态矩阵与接缝泄漏**：两态用例翻倍；插件接缝可能让核心路径依赖插件包，或插件未启用时行为偏离 pi 默认 | 回归面变大；默认态被插件污染 | 接缝接口在阶段 2 用假插件锁定；CI 两态都跑；「未启用 = pi 默认逐字节一致」作为硬断言；`scenarios.py` 两列各自对账 | 默认态出现 P1–P4 行为；两态用例数不对等 |

## 7. GLM-5.4 review 检查清单模板（阶段级）

> 每阶段评审前由规划方把「阶段专属项」填好；每项结论三选一：通过 / 不通过（附 F 编号）/ 不适用，并给出证据（文件:行、测试名、golden 用例名）。

| 组 | 检查项 | 结论 | 证据 |
| --- | --- | --- | --- |
| **A 范围与基线** | A1 变更只在本阶段范围内（不越阶段、不碰 MoonBit 树、不碰前端） | | |
| | A2 基于集成分支 `zt8989/go-migration` 最新提交（且已合入 master 最新），评审前已 commit；变更不进 master | | |
| | A3 行为规范索引 `go-behavior-baseline.md` 已更新本阶段条目 | | |
| **B 行为对照** | B1 本阶段消费的 golden 用例全部通过（列出用例数与通过数） | | |
| | B2 与 MoonBit 版的可观测输出（stdout / stderr 末两行 / 文件）逐项一致或差异已登记附录 C | | |
| | B3 有意差异逐条有理由与影响评估 | | |
| **C 并发与取消** | C1 reducer 纯函数（不读时钟 / 环境） | | |
| | C2 环 goroutine 外无 `AgentState` 共享；effect 用快照 | | |
| | C3 `go test -race` 绿；取消经 `context` 传到每个 effect，`should_abort` 轮询有效 | | |
| | C4 穷举器 / 性质语料通过，指纹集合与 MoonBit 一致（阶段 2） | | |
| **D Windows** | D1 Windows 运行记录已附（照 P1–P4 notes 格式） | | |
| | D2 路径 / CRLF / 编码断言按同形换算（不硬编码分隔符） | | |
| | D3 进程树杀、代码页 / VT、`.cmd` 垫片策略与规范一致（阶段 3 / 6） | | |
| **E 协议与网关** | E1 请求体 golden 逐字节一致；差异只走 ProviderOptions 注入或 goai 公开选项，未覆盖的按 X12 舍弃；`go.mod` 无 `replace`、未修改依赖 | | |
| | E2 空闲「无模型事件」语义成立（心跳 / 空包不续命），TTFT 与流上共用预算 | | |
| | E3 `openai-completions` 线显式关闭 Responses；无 `previous_response_id` / `store` | | |
| | E4 明文网关直连可用（无 HTTPS 强制） | | |
| **F 错误与重试** | F1 重试只在 reducer；薄层无内置重试（未经过 `goai.StreamText` 的 `withRetry`） | | |
| | F2 错误分类表逐行有测试；`error.message` 原样进文案 | | |
| | F3 `--max-call-time` 按每次尝试计时 | | |
| **G usage 与成本** | G1 六字段映射与两拍非零替换有测试 | | |
| | G2 `reconcile-usage.mjs` 对账误差 0（阶段 1） | | |
| | G3 成本公式与缺键回落（缺键 = input 全价，显式 0 = 免费）有测试 | | |
| **H 会话与落盘** | H1 字节级双向兼容用例通过（阶段 4） | | |
| | H2 坏行跳过、append-only、投影不改历史行有测试 | | |
| **I Web 契约** | I1 `PI_MOON_PATCHES.md` 服务端约定每条有契约测试（阶段 5） | | |
| | I2 SSE 帧序列、keepalive、`pi_tool` 块、`message_start` 真实模型有断言 | | |
| **J 代码标准** | J1 注释只解释意图 / 约束 / 原因，不复述代码、不记变更历史 | | |
| | J2 包布局与 §1.2 一致；`internal/` 外无导出 API | | |
| | J3 `go.mod` 无 `replace`、无 `vendor/`，goai 版本与锁定记录一致；升级记录（旧 tag → 新 tag、回归结果）写在 PR 描述 | | |
| | J4 `gofmt` / `go vet` / `golangci-lint` 零告警 | | |
| **K 测试** | K1 语料移植清单：MoonBit 测试块 → Go 测试的映射表（数量对得上，缺的有理由） | | |
| | K2 新增行为有测试；bug fix 先有红测试 | | |
| | K3 无 sleep 依赖的时序断言（用通道 / 注入时钟） | | |
| | K4（阶段 2 / 3）插件接缝与双态：假插件覆盖 bash 后不变量仍成立；默认态与插件开启态两套用例各自全绿，`scenarios.py` 的 pi 列与 oppi 列都对上；未启用插件时行为与 pi 默认逐字节一致 | | |
| **L 文档与收尾** | L1 README / docs 与实现同步 | | |
| | L2 发现（F1..Fn）全部闭环或登记为后续 issue | | |
| | L3 本阶段验收命令可一条条复跑，结果记录在 PR 描述 | | |
| | L4（阶段 5 / 终局 PR）删除预演或删除清单逐项核对：§5.5 表格无缺项，`git ls-files` 无 MoonBit 残留，chat-demo 手动冒烟记录已附，`pre-go-migration` tag 已打 | | |

## 附录 A · CLI 旗标对照（阶段 7 验收；按 `cmd/pi-moon/main.mbt` 字面量统计）

`--agent-dir` `--api-key` `--continue` `--exclude-tools` `--ext` `--help` `--idle-timeout` `--interactive` `--json` `--jsonpath` `--list-models` `--max-call-time` `--max-tokens` `--model` `--no-session` `--no-tools` `--no-trace` `--prompt` `--provider` `--remote-tools` `--session` `--show-thinking` `--show-tool-progress` `--skill` `--temperature` `--thinking` `--tools`（27 个）；短旗标 `-p` `-P` `-m` `-t` `-xt` `-s` `-c` `-i`；子命令 `session get` / `session patch`。以 MoonBit 二进制 `--help` 输出为对照源。

## 附录 B · goai 事实清单（2027-01-02，本地克隆 `7673054`）

| 项 | 事实 | 对计划的意义 |
| --- | --- | --- |
| 版本与规模 | v0.11.0（2026-10-31）；HEAD `7673054`（2026-11-28）；MIT；非测试 36,268 行、测试 97,417 行；`provider/` + `internal/` ≈ 24,781 行 | fork 体量可接受 |
| 依赖 | `go 1.25.0`；`coder/websocket`、`go.uber.org/goleak`、`golang.org/x/oauth2`（+ 间接 1 个）；`go.sum` 共 8 个模块 | vendor 代价小；我方钉 `go 1.26` 无冲突 |
| 接口 | `provider.LanguageModel{ModelID, DoGenerate, DoStream}`；`DoStream` 返回 `StreamResult{Stream <-chan StreamChunk}`；`GenerateParams{System, Messages, Tools, MaxOutputTokens, Temperature, ProviderOptions, …}` | channel 式流 → 空闲语义可在外层实现；重试不在 `DoStream` 路径上 |
| OpenAI 线 | Chat Completions 与 Responses 都有；**默认走 Responses**（`ProviderOptions["useResponsesAPI"]` 未设即 true）；Responses 有独立空闲超时选项（默认 5 分钟）；`goaiAutoPreviousResponseID` / `previous_response_id` 均 opt-in | 薄层显式设 `useResponsesAPI` |
| Anthropic 线 | `thinking`（enabled + budgetTokens / adaptive / disabled）与 `effort` → `output_config.effort`；thinking signature 回放；`WithURLBuilder`、`WithBodyTransformer`、`WithSkipEnvResolve`、`WithAutoStreaming` | 两套 thinking 与 pi-moon 一一对应；URL / 请求体有钩子 |
| ProviderOptions 透传 | Chat Completions 与 Anthropic 都把未知键原样写进请求体 | compat 表可按注入实现 |
| usage | `Usage{InputTokens, OutputTokens, TotalTokens, ReasoningTokens, CacheReadTokens, CacheWriteTokens}`；Chat Completions 的 `InputTokens` 已减去 cache_read + cache_write；`cached_tokens` → `prompt_cache_hit_tokens` → 顶层 `cached_tokens` 三级回落 | 与 pi-moon 六字段口径一致；差异仅在「非零 vs 存在」 |
| 错误 | `APIError{Message, StatusCode, IsRetryable, ResponseBody, ResponseHeaders}`；`ContextOverflowError` 带 9 条 overflow 正则 | overflow 判定可直接复用 |
| 需应用层绕过 / 舍弃的行为 | 多处 `fmt.Fprintf(os.Stderr, …)`（应用层替换 `os.Stderr`）；OpenAI 的 `OPENAI_BASE_URL` / `OPENAI_API_KEY` 环境变量回落（舍弃该语义，显式传配置）；OpenAI 无 `WithBodyTransformer`（舍弃 OpenAI 线请求体改写）；Responses 默认开启（按调用配置）；`cacheReadTokens` 取「非零」（接受） | §4.3 处置 1–5、X12 |
| 治理 | 255★ / 59 fork / 29 open issues；`vietanh85` 195 次提交、`DevLumuz` 24、`gihnius` 10 | R1 |

## 附录 C · 行为差异登记（Go 版 vs MoonBit 版，有意为之）

| # | 差异 | 方向 | 处理 |
| --- | --- | --- | --- |
| 1 | Go `net/http` 默认读 `HTTP_PROXY` / `HTTPS_PROXY`；MoonBit 侧不读 | 改善 | 保留；CI 与对账脚本运行时注意环境变量；README 标注 |
| 2 | 截断按 rune 而非 UTF-16 单元 | 改善（不劈代理对 / 星体字符） | 保留；`truncate_middle` 标记里的字节数口径不变（按字节计） |
| 3 | `cacheReadTokens` 取「非零」键（goai 口径）；pi-moon 取「存在」键（显式 0 也算存在） | 边缘差异 | 接受 goai 口径（不修改依赖）；只在「显式 0 且回落键非零」时数值不同，对账用例不含该场景时误差仍为 0 |
| 4 | Responses 默认开启（goai 行为） | 薄层按调用显式配置 | §4.3 处置 4 |
| 8 | OpenAI 线不再发工具结果 `name` 字段、不再发空 `tools: []` 变通（`compat.requiresToolResultName` 保留但失效） | 降级 | X12；README 已知边界 |
| 9 | 配置 baseUrl 恰为 `https://api.openai.com/v1` 且设置了 `OPENAI_BASE_URL` 时，goai 会用环境变量改写地址 | 已知边界 | X12；README 说明，建议不设该环境变量 |
| 10 | 库内 stderr 写入被应用层替换的 `os.Stderr` 接住 | 对齐 | §4.3 处置 1 |
| 5 | goai 的 SSE 解析支持多行 data 与 CRLF（MoonBit 只认单行 data） | 更宽容 | 保留；golden 用 `--crlf` / `--split` 验证 |
| 6 | 空闲判定由薄层实现，口径 = MoonBit「无模型事件」 | 对齐 | 阶段 1 验收 |
| 7 | `find` 的 glob 由 `doublestar` 实现 | 等价 | 阶段 3 用例覆盖 `*` `?` `**` `[...]` |

## 附录 D · 本计划引用的仓库事实

- 基线提交：`2963739`（P1–P4 评审修复 F1–F6）；P1–P4 提交：c3de1b4（P1）、7892229（P2）、23ad2c4（P3）、04f8285 / b42550a（P4）、8495a94（P3 Web 卡片）、143ac22（对账文档）。
- 代码量（调研 §1.1）：源码 28,832 行 / 测试 18,105 行；测试块统计（`^(async )?test` 粗计，以 `moon test` 实际用例数为准）：provider 83、loop 39、runtime 14、session 88、tools 36、ext 34、context 26、sys 16。
- 现有 CI：无（`.github/` 不存在；`gh api …/actions/workflows` 为空）；本地门禁 `scripts/moon.sh test`。
- 本机 Go：go1.25.7（scoop），需升级到 1.26+。
- 删除范围事实（2027-01-02 盘点）：根目录无 `.mbt`；`moon.pkg` 19 个、`pkg.generated.mbti` 19 个、`moon.mod` / `moon.work` 各 1；`core/` 与 `cmd/` 下的非 MoonBit 文件只有 `core/sys/tty.c` 与两个 bun 宿主脚本 `core/ext/host/ext_host.mjs`、`core/rtools/host/tool_host.mjs`（删除前须迁出）；`.gitmodules` 仍声明未检出的 `vendor/tui`；open PR #79 为 MoonBit 侧 Web UI 功能。
- pi 上游工具基准（2027-01-02 核实）：`github.com/earendil-works/pi` main @ `fb582c9`（2027-01-01，v1.12.0；本地 `C:/Users/zhouteng/orca/projects/pi`）；`core/tools/` 下 `bash.ts` 512 行、`powershell.ts` 92 行、`read.ts` 373 行、`write.ts` 96 行、`edit.ts` 232 行、`grep.ts` 375 行、`find.ts` 382 行、`ls.ts` 188 行、`truncate.ts` 311 行、`output-accumulator.ts` 265 行，`core/bash-executor.ts` 160 行、`core/exec.ts` 162 行；`DEFAULT_TOOL_NAMES = ["read", "bash", "edit", "write"]`；bash `timeout` 可选、无默认超时、输出尾部截断（2000 行 / 50KB）+ 临时文件；`edit` 走 `normalizeToLF` 归一化匹配；`read` 经 `utils/image-process.ts` 缩放；`find` 走 `fd` 且尊重 `.gitignore`；测试 `packages/coding-agent/test` 272 个。
- oppi 插件基准（2027-01-02 核实）：`github.com/huggingface/oppi` main @ `7524422`（2026-12-28，Apache-2.0，528★）；`extension/oppi.ts` 464 行，替换 pi 的四个默认工具（bash / read / edit / write）与 system prompt；`DEFAULT_TIMEOUT_S` 300、`MAX_OUTPUT_CHARS` 12000、输出文件 `OPPI_OUTPUT_DIR`/`run-<pid>-<n>.log`、截断时另存 `.full.log` 并删原文件、未超时且 ≥ 30s 附 `[took Ns]`；`tests/scenarios.py` 165 行 12 场景、`tests/mock_llm.py` 72 行、`tests/session_env.test.mjs` 97 行；调研文档 `docs/research/oppi-optimization.md`（406 行）在 `zt8989/research-oppi` @ `3ac25b6`。
- W1–W9：issue #82（open，无评论）；#61（OpenAI Responses，open，P2）；#71（js 目标 Web UI，open）；#48（js ToolCallDraft panic）。

## 附录 E · 修订记录

| 日期 | 版本 | 变更 |
| --- | --- | --- |
| 2027-01-02 | r1（9df3bf4） | 初版提案：目标形态、舍弃候选 X1–X10、阶段 0–7、goai 方案甲与备选乙、fork / vendoring 与 5 处补丁、CI、并存期、风险 R1–R12、评审清单模板 |
| 2027-01-02 | r2（009a21a） | owner 拍板 D1–D8：仓内 `go/` 目录；基座 goai **直接依赖上游 tag、不 fork / 不 vendor / 不打补丁**，不覆盖的特性舍弃（新增 X11 Responses 新特性、X12 五处口径差异的处置，R13 goai 能力边界；§4.3 由 fork / vendoring / 补丁清单改写为依赖锁定与升级策略，五处补丁逐条改为应用层绕过或舍弃；附录 C 补入 8–10）；决策过程中曾两次改向（先官方 SDK 自组装、后 fork+vendor），均经 owner 澄清作废，§4.4 保留 HTTPS 约束备查；其余拍板：js 后端舍弃（确认无用户）、ext / rtools 降级阶段 6、compact 语义全部保留、CI windows + ubuntu 两档 Go、W1–W9 改挂 Go 版、Go 1.26+ 为阶段 0 前置；§0.3 由决策请求改为拍板结果 |
| 2027-01-02 | r3（d75d8f6） | owner 指示落地策略：**废除「Go 版随阶段进 master」**（D4），改为独立分支体系——阶段分支 `zt8989/go-phase<n>` 评审后合入集成分支 `zt8989/go-migration`（已建并推远端），全部阶段完成并总验收后一次性 PR 进 master；**冻结点（D5）相应改为 go-migration 并入 master 时**，此前主线继续可用但新功能尽量放缓、以 bugfix 为主（写进 §5.4 并存期策略）；阶段 5 不再是冻结点；§1.1 / §3.0 / §3.1 阶段 5 与 7 / §3.3 / §5.1 / §5.3（补集成分支与阶段分支的 CI 触发）/ §5.4（新增总验收清单）/ §6（R11 改写，新增 R14 集成分支漂移）/ §7 A2 同步；goai 基座形态（直接依赖上游、不打补丁、缺口舍弃）维持 r2 不变 |
| 2027-01-02 | r4（72ccceb） | owner 最终策略：**MoonBit 主线立即完全冻结**（D5，连 bugfix 也不再有；在途 oppi P1–P4 修复收尾后仍合入，定位为 Go 移植的行为规范参照），「以 bugfix 为主」作废；**终局 PR 重定义**（D4 / D9）= 加入 `go/` 全部代码 + 删除 MoonBit 代码（`moon.mod` / `moon.work` / 各 `moon.pkg` / `core/` / `cmd/`）+ 保留 `web/chat-demo`、`testdata/golden`、`scripts` 的 `.mjs` 工具、`docs` 更新、`.github/workflows` 改造为纯 Go；**新增 §5.5「MoonBit 删除清单」**（逐项删除 / 先迁移再删除 / 保留 / docs 更新 / CI 改造，删除后验证面含 Go 全量测试与 chat-demo 手动冒烟，不可恢复点 = 合并前的 `pre-go-migration` tag）；§5.4 改写为「立即冻结 + 终局 PR 删除」并补冻结的即时处置（PR #79 关闭、规范偏差规则），总验收清单增⑪⑫；阶段 5 验收并入「删除预演」；§0.1 / §0.2 ③ / §1.1 / §1.4 / X8 / 阶段 0 项 5 / 阶段 7 / §3.2 录制纪律 / §5.1 / §5.2 / §5.3 同步；§6 R11 改写、新增 R15 删除误伤、R14 理顺到 R13 之后；§7 增 L4；附录 D 补删除范围盘点 |
| 2027-01-02 | r5（9eaf2f1） | owner 指示基准切换（经一次范围收窄）：**仅工具实现改以上游 pi 的 tools 源码为基准**（D10，`earendil-works/pi` @ `fb582c9`，v1.12.0；超时 / 输出处理 / 截断 / 错误语义以 pi 为准）；provider / loop / session / Web / compact / context 维持 pi-moon 冻结实现 + golden 语料为规范。新增 §0.4「工具行为基准」（映射表、翻转项 T1–T6：P1 默认超时、P2 输出文件直写、P3 头尾截断、仅 shell 暴露面、`edit` 严格匹配、`read` / `find` 差异，及不在范围的非工具项清单；工具类 golden 冲突以 pi 为准并标注 `deviation-from-pi`）；X13（工具增强默认按 pi、owner 勾选保留）；C3 改为 pi 基准并把 P4 移到 C6（规范仍是 MoonBit）；§3.0 工具行、阶段 0 项 5、阶段 3（目标 / 工作项 / 验收）、§3.2 录制纪律、§3.3 项 5 同步；附录 D 补 pi 工具事实。曾一度把基准切换到全部章节（provider / loop / usage / 重试等），经 owner 澄清收窄，未提交 |
| 2027-01-02 | r6（31ec631） | owner 补充：工具行为的参照源**从「仅 pi 上游」扩展为「pi 上游 + oppi 插件更新」**（D10；`huggingface/oppi` @ `7524422`，`extension/oppi.ts` 替换四个默认工具与 system prompt；冲突以 oppi 为准）。§0.4 重写：基准两件套、裁定规则（P1–P4 正是来自 oppi，r5 的 T1–T3 翻转作废）、三方对照表（默认超时、超时停谁、输出处理、截断、进度条、工具集、参数校验、edit、read、失败语义、流式更新、工具相关 prompt）、引用 `oppi-optimization.md` §1.4 七条不要 / 七条高分共性作为负面 / 正面清单（逐条对应实现点与场景用例）、X13 重定位（只剩无来源扩展与 owner 决策项）、golden 规则改标 `deviation-from-baseline`；阶段 3 验收增加 oppi 源码与 `tests/scenarios.py` 12 场景（W8，与 §2 X10 互引）、`mock_llm.py` 驱动 Go 二进制的对照方式；C3 / C6（工具相关 prompt 段落基准 = oppi `systemPrompt`）/ X10 / §3.0 工具行 / 附录 D 同步 |
| 2027-01-02 | r7（93bb6f5） | owner 定案（X13 关闭）：**核心工具默认行为 = pi 上游形态**（无默认超时、滚动缓冲 + 超限临时文件、尾部截断 2000 行 / 50KB、默认暴露面 read / bash / edit / write；T1–T6 全部按 pi 侧，P1–P4 不带入默认）；**oppi 派生行为（P1–P4）做成插件**（D11：内置插件包 `go/internal/plugins/oppi`，对标 oppi 的 `registerTool` + `before_agent_start` 形态，启用后覆盖默认；规范参照 = MoonBit P1–P4 实现，oppi.ts 为来源与对照）。§0.4 重写为双态对照表（默认 = pi / 插件 = oppi）+ 负面 / 正面清单逐条标归属 + 12 场景到两态的映射 + 插件形态；阶段 3 验收拆为默认态（pi 用例 + `scenarios.py` pi 列）与插件开启态（`scenarios.py` oppi 列 + MoonBit P1–P4 用例 + 工具类 golden）；阶段 2 补「插件接缝」设计要求（分层注册表、prompt / 请求组装钩子、定义由注册项提供、进度开关、插件配置）与假插件验收；§1.2 增 `plugins/oppi`；C3 / C6 / X10 / X13（定案）/ §3.0 / §5.5 / §7 K4 / §6 R16 同步 |
| 2027-01-02 | r8（8677bc3） | owner 三点确认落实：① 默认暴露面按 pi 四件套执行，powershell 保持内置、经 `defaultTools` 可开启，README 提示（D10 / D11、§0.4、§5.5 README 行）；② W4（`\r` 折叠）/ W5（别名与缺参全表）/ W6（`edits[]` + diff 回显 + 图片带路径）并入 `oppi` 插件，插件开启态可过 `scenarios.py` 全部 12 场景，issue #82 的 W4 / W5 / W6 标注「随 oppi 插件落地」（§0.4 双态对照表与清单的归属列由「插件候选」改「插件」、12 场景映射、X10 / X13 / C3 / 阶段 3 验收同步）；③ 确认 `oppi.ts` 不直接复用、插件逻辑按 MoonBit P1–P4（含 W4–W6）移植进 `go/internal/plugins/oppi`，与阶段 6 bun 宿主扩展为同一接缝两条通道（§0.4 插件形态、D11） |
| 2027-01-02 | r9（27f7a3d） | owner 指示「被关闭的 issue 也要加入」：新增**附录 F「issue 覆盖对照」**——A 功能已实现类（#8、#13、#49、#37、#38、#77、#80、PR #79）逐条映射到阶段与验收面（#49 的校验落点修正为 `webpage_bridge.mbt`，属阶段 5，依赖阶段 1 模型目录）；B 产品方向类 #22–#35（14 项）标注「永久关闭，除非 owner 复活 rabbita 方向」并单行说明去留现状；C 缺陷类 #48（随 js 后端舍弃）、#46（后端阶段 5，前端按钮接线推迟到迁移后）；另补 D「其余已关闭 issue」逐条归组（#1–#7、#9–#12、#14–#20、#36、#41、#45、#51、#59、#60、#62、#68、#70）与 E「仍 open 的 issue 登记」（含 X1 / X10 / 阶段 1 已覆盖项），确保无范围静默消失；§0.1 加指引句 |
| 2027-01-02 | r10（3a32088） | owner 指示把已关闭 PR 纳入覆盖对照，并简化为**以时间线为界**：新增**附录 G「PR 覆盖对照」**——边界 = Go 迁移计划启动时刻（2027-01-02 上午，调研报告提交 b3ad875 前后）；边界前关闭的 18 个 PR（#47 / #50 / #52 / #54 / #56 / #57 / #58 / #63 / #65 / #66 / #67 / #73 / #75 / #78 / #81 / #83 / #84 已合并，#79 未合并关闭）定性为「MoonBit 时代历史」一句话概括，不逐个做 Go 处置；#79 单独一句（冻结时关闭，迁移完成后基于 Go 版重评估）；边界后关闭的 PR 逐条处置（当前为空，终局 PR 按其自身定义）。曾按前一指示用 compare API 与 REST `merged` 标志逐 PR 核实（17 个已合并、仅 #79 未合并），该逐 PR 判定未写入文件，按 owner 指示作废；§0.1 指引句同步 |
| 2027-01-02 | r11（本次） | owner 指示恢复 #22–#35（Web 端 rabbita 平台系列，14 个）：已在 GitHub 重开并移除 wontfix（核实为 OPEN、ready-for-agent）；附录 F.B 的处置由「永久关闭，除非 owner 复活 rabbita 方向」改为「已恢复开启：Go 时代重新评估的产品方向候选，不在当前迁移范围（阶段 0–7），迁移完成后可作为独立方向评估」，去留现状句同步；其余章节不变 |

## 附录 F · issue 覆盖对照（含已关闭；状态与关闭落点于 2027-01-02 用 `gh` 核实）

### F.A 功能已实现类（Go 版对齐行为，标注阶段与验收面）

| issue | Go 版处置 | 一句话理由（含 MoonBit 落点） | 验收面 |
| --- | --- | --- | --- |
| #8 settings.json 包消费 + 横幅全名册 | **阶段 0**（config：`packages` 解析与诊断）+ **阶段 6**（包声明进扩展 / 技能 / prompt 模板注册表）+ **阶段 7**（横幅名册） | 已在 master 实现：`core/packages/packages.mbt`（`npm:` 条目解析、诊断）、`cmd/pi-moon/main.mbt`（一次解析三处消费、横幅列模型与工具全名册）；Go 版同口径 | settings.json 含 `packages` 时横幅列全名册；三项消费各一条用例 |
| #13 包扩展进发现与装载 | **阶段 6**（ext 为降级项 X2）：对齐口径 = 发现顺序 explicit → user → project → package、本地赢重名、包扩展标签用包名前缀（`包名` / `包名:目录` / `包名:全路径`）、与本地扩展同一条装载管线；不追求 pi 官方示例之外的边角 | 已在 master 实现：`core/ext/discover.mbt`、`prepare.mbt`（`ExtOrigin::Package`）；Go 版按 X2 降到阶段 6，先把发现 + 装载 + 标签做齐 | `prepare_wbtest` / `serve_wbtest` 假宿主用例；真 bun 组与 70/70 装载率 |
| #49 模型头校验（占位模型名经 `x-pi-moon-model` 污染内核 → 404） | **阶段 5**（桥的 `x-pi-moon-model` 头按内核模型清单校验，不在清单即忽略当前模型并打诊断），依赖 **阶段 1** 的模型目录 | 修正在 `cmd/pi-moon/webpage_bridge.mbt`（头 → `ModelSpec` 解析、「忽略 x-pi-moon-model=…」日志；提交 4364ceb），不在 `core/provider`；Go 版同口径 | `webpage_wbtest` 的模型头用例（未选模型 / 非法 id / 同 id 多 provider） |
| #37 页面「新会话」重置内核会话 | **阶段 5**（新会话 = 新文件 + 新 Agent，不借 ConversationReset；删会话只解绑，文件保留） | 已在 master 实现：`cmd/pi-moon/webpage_session.mbt`（`web-bindings.jsonl` 索引与墓碑） | `webpage_wbtest` / `r6m2_web_wbtest` 的新会话与解绑用例 |
| #38 页面多会话 ↔ 内核会话绑定 | **阶段 5**（`x-pi-moon-session` → 内核会话；注册表、服务重启按索引懒加载） | 已在 master 实现：`webpage_session.mbt`、`webpage_server.mbt`（`web_bindings_load`） | 同上 + 重启懒加载用例 |
| #77 usage 记账与网关台账对齐 | **阶段 1**（已覆盖 C1）：usage 六字段归一（input 减缓存、三级回落、两拍非零替换）、成本公式、末两行展示、`reconcile-usage.mjs` 对账 | 已在 master 实现：`core/provider/endpoint.mbt`（`TokenUsage`）、`anthropic_sse.mbt`（`anthropic_usage`）、`scripts/reconcile-usage.mjs` | magpie 实跑对账逐字段误差 0 |
| #80 SSE 心跳与删静默看门狗 | **阶段 5**（已覆盖 C5）：出站 SSE 静默期每 15s 一条 `: keepalive`，删 2 分钟静默看门狗，连接层写失败才摘读者 | 已在 master 实现：`cmd/pi-moon/webpage_stream.mbt`（`WEB_KEEPALIVE_MS = 15000`；提交 e2f194f） | 长工具执行 ≥ 2 分钟不收流 |
| #79（PR，已关闭未合并）webui s3 轨迹标签页 | **重评估，排在迁移之后**：阶段 5 保留 `GET /api/sessions/{id}/trace` 契约并登记其未合并后端需求（`webpage_trace.mbt` 的记录表 / 时间轴数据）；前端标签页（`web/chat-demo` 的 SessionTabs 等补丁）在终局 PR 后另立 issue | 已按冻结处置关闭（§5.4）；迁移期「前端零改动」，不在迁移内做 | 阶段 5 契约测试覆盖 trace 路由；重评估 issue 在阶段 7 总验收后开 |

### F.B 产品方向类

| issue | Go 版处置 | 一句话理由 | 验收面 |
| --- | --- | --- | --- |
| #22–#35「Web 端 rabbita 平台」系列（14 项：bot 形态、服务骨架、prefactor、工作台、群聊、chief 名册、脑手分离、异步车道、通知、交互组件、轨迹抽屉、会话运转、附件、文档） | **已恢复开启（2027-01-02，owner 指示）：Go 时代重新评估的产品方向候选；不在当前迁移范围（阶段 0–7），迁移完成后可作为独立方向评估** | MoonBit 时代的关闭理由（被 chat-demo 路线取代、从未实施）不再适用；已在 GitHub 重开并移除 wontfix，当前为 OPEN、标签 ready-for-agent；迁移期沿用 chat-demo 路线（C5），不展开 rabbita 设计 | —（迁移后评估时再定） |

**rabbita 方向去留现状（单行说明，不展开设计）**：2026-11 确定后曾因 chat-demo 路线被归档、从未实施；2027-01-02 按 owner 指示恢复开启，作为 Go 时代重新评估的产品方向候选——不在当前迁移范围（阶段 0–7），迁移完成后作为独立方向评估；在此之前 Go 版沿用 chat-demo 路线（C5）。

### F.C 缺陷类

| issue | Go 版处置 | 一句话理由 | 验收面 |
| --- | --- | --- | --- |
| #48（open）js 目标 ToolCallDraft 启动即 panic | **舍弃**（随 js 后端按 X1 舍弃而关闭，建议标 wontfix） | Go 后端无此问题；`*_js.mbt` 不迁 | — |
| #46（open）页面「停止生成」按钮应中断内核回合 | **阶段 5**（后端：`POST /api/abort` 定向中断 → 内核 `AbortRequest`，LLM 流与运行中的工具都停；中断接缝在阶段 2 预留）+ **前端按钮接线推迟到迁移后**的前端迭代 | 后端契约已在 C5；页面按钮接 `/api/abort` 是 chat-demo 补丁，受「前端零改动」约束 | 阶段 5：中断运行中回合（含工具执行中）的契约测试；前端 issue 在阶段 7 总验收后开 |

### F.D 其余已关闭 issue（归组登记，防丢失）

| issue | Go 版处置 | 一句话理由 |
| --- | --- | --- |
| #1–#7 RemoteReActAgent 系列（loop 与 execute 分离、行协议 RPC 解耦、远程工具客户端、失败与生命周期、真工具宿主、开关与横幅、文档与验收） | **阶段 6**（rtools 为降级项 X3，与 ext 共用 `internal/rpc`） | 已在 master 实现（`core/rtools`、`core/rpc`、`tool_host.mjs`），Go 版按 X3 降到阶段 6 |
| #9 包清单解析（settings.json packages） | **阶段 0**（config） | 与 #8 同批（`core/packages/packages.mbt`） |
| #10 横幅 [Skills] 全名册 | **阶段 7**（横幅），数据来自 **阶段 2**（`internal/context` 技能注册表） | 已在 `main.mbt` |
| #11 扩展装载结果与运行期名册分离 | **阶段 6**（ext 装载结果 vs 运行期名册） | 已在 `core/ext` |
| #12 包技能与包 prompt 模板进注册表 | **阶段 6**（packages → skills / prompt 模板） | 已在 `core/packages` + `core/context` |
| #14–#20 扩展宿主系列（重包扩展装载、移除 JS 层路径沙盒、直接装载源码、删打包与产物、缓存键 / 计划分叉退役、文档口径、真机名册验收） | **阶段 6**（ext 降级口径：无沙盒、直接装载源码、缓存键、真 bun 组） | 已在 master 实现；Go 版按 X2 降到阶段 6，验收面 70/70 装载率 |
| #36 Web UI 改为嵌入 DeepSeek chat-demo | **阶段 5**（伺服 vendor 页面，已覆盖 C5） | 前端补丁在 `web/chat-demo`，Go 版 `go:embed` 其 `dist` |
| #41 工具卡片（chat-demo 通用工具块渲染） | **阶段 5**（`pi_tool` / `pi_tool_delta` 自定义块契约） | 已覆盖 C5 / R7 |
| #45 退役旧手写单文件页面 + 代码卫生 | **保持**（不复活旧页面） | 已退役，无 Go 对应物 |
| #51 页面模型选择器（`/models`、`x-pi-moon-model`、选择持久化） | **阶段 5**（`GET /models` 形状与请求头契约） | 已覆盖 C5 |
| #59 LLM 调用重试可视化与报错展示增强 | **阶段 5**（error 帧、重试展示）+ **阶段 7**（stderr 轨迹与文案） | 已覆盖 C5 / C8 |
| #60 上游协议支持 Anthropic Messages API | **阶段 1**（已覆盖 C1） | goai `provider/anthropic` |
| #62 传输层早期取消后回合循环无限挂起（abort 未传导） | **阶段 2**（取消语义 P2 / P5）+ **阶段 1**（`should_abort` 轮询） | 已覆盖 C9 / C1 |
| #68 大响应下 SSE 行被 TCP / 分块边界撕裂导致解析 abort | **阶段 1**（goai 的 SSE 解析处理分块 / 多行 / CRLF，附录 C 第 5 条） | 已覆盖 C1 / R8 |
| #70 默认 agent 目录改为 `~/.pi-moon/agent` | **阶段 0**（config：`--agent-dir` / `PI_MOON_AGENT_DIR` / `PI_CODING_AGENT_DIR` 回落） | 已覆盖 C1 |

### F.E 仍 open 的 issue（登记，防丢失）

| issue | Go 版处置 | 一句话理由 |
| --- | --- | --- |
| #21 扩展渲染：宿主把扩展的渲染器折成文本行 | **阶段 6 之后**（ext 降级项的后续） | 依赖 ext 宿主先落地 |
| #39 会话历史里的二进制 / 超大 toolResult 污染多模态请求 | **阶段 2 / 4**（消息模型与会话回放的 toolResult 上限） | 与 W3（输入模态）同批 |
| #40 Anthropic 桥协议保真补齐（usage / title / search / stop_reason / thinking 映射） | **阶段 5**（桥契约，与 `PI_MOON_PATCHES.md` 服务端约定同批） | 已覆盖 C5 |
| #42 PDF / 文档附件正文进入对话 | **推迟**（迁移后前端 / 内核迭代） | 不在迁移范围 |
| #43 chat 页 Playwright 端到端测试 | **推迟**（迁移后；阶段 5 以契约测试 + 手动冒烟代替） | 前端零改动约束 |
| #44 语音 asr / tts 接入 | **推迟**（保持 501） | 不在迁移范围 |
| #53 多会话绑定评审备注 N1–N5 | **阶段 5**（随多会话注册表一并处理） | 与 #37 / #38 同批 |
| #55 session-store 弧线遗留 R10 / R11 | **阶段 4**（随会话存储移植复核） | 与 C4 同批 |
| #61 OpenAI Responses API（客户端） | **阶段 1**（`openai-responses` opt-in，关闭 #61） | 已覆盖 C1 |
| #64 沙盒执行模式 | **推迟**（迁移后另立） | 不在迁移范围 |
| #69 `--list-models` 对凭证缺失静默 | **阶段 7**（CLI 文案） | 小项，随旗标对齐 |
| #71 js 目标支持 Web UI | **舍弃**（随 js 后端 X1 关闭） | Go 后端无 js 目标 |
| #72 旧 `~/.pi-moon/sessions` 的兼容 / 迁移 | **阶段 4**（会话目录解析按 id 只找新目录；旧文件仅显式路径可达，已在 C4） | 已覆盖 C4 |
| #74 `core/ext` select_wbtest 偶发 flake | **阶段 6**（Go 侧测试串行化，不复现） | 已在 §3.1 阶段 6 验收 |
| #76 README 与 docs 全面更新 | **阶段 7**（文档同步） | 已在 C11 / §5.5 |
| #82 oppi 调研 W1–W9 | **X10**（W1 / W4–W6 随 `oppi` 插件，W2 / W3 阶段 1 / 3，W7 / W9 另立） | 见 X10 / §0.4 |

## 附录 G · PR 覆盖对照（以时间线为界）

- **边界定义**：Go 迁移计划启动时刻 = 2027-01-02 上午（调研报告提交 `b3ad875` 前后）。
- **边界之前关闭的 PR（MoonBit 时代历史，不逐个做 Go 处置）**：#47、#50、#52、#54、#56、#57、#58、#63、#65、#66、#67、#73、#75、#78、#81、#83、#84 共 17 个已合并，内容自然存在于 `origin/master` 的历史（其中 #56–#75、#54 为合并提交，#47 / #50 / #52 / #78 / #81 / #83 / #84 为 squash / rebase 合并，合并提交均在 master 内）；#79 为唯一未合并关闭的 PR——冻结时关闭，迁移完成后基于 Go 版重评估（与附录 E / F 一致）。它们承载的功能与缺陷修复已由 §1.3 的能力清单（C1–C11）与附录 F 的 issue 对照覆盖，Go 版以 master 冻结基线为准移植，不按 PR 重做。
- **边界之后关闭的 PR（逐条做 Go 处置）**：当前为空。终局 PR（go-migration → master）按其自身定义处理（§5.5），不在此表。

