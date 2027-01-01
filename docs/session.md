# 会话：JSONL 落盘与恢复

`core/session` 把一次会话写成 **JSONL**（一行一个记录），并能在下次启动时把
**messages / 轨迹树 / prompt / model** 原样装回去。没有它，`pi-moon` 每次
`-p` 都是一次性的；有了它，才有了「上次聊到哪了」。

## 盘上布局：只有一份文件，session 即事实来源

pi 的会话兼容布局（sessions/ + traces/ 两份同构文件）已删：同一个会话
**只有一份文件**，在 sessions/ 目录下，它是唯一的事实来源 ——
trace JSONL 的格式直接作为 session 文件格式，独立的 trace 层级已消失

```text
<agent dir>/                                    （默认 ~/.pi-moon/agent，pi-moon 自己的配置根）
  sessions/
    --<cwd 编码>--/                             C:\Users\me\proj → --C--Users-me-proj--
      2026-10-25T05-42-16-901Z_<UUIDv7>.jsonl   header + 装载段 + 轨迹 + 消息 + 压缩 + 投影
```

- **cwd 编码**：`/`、`\`、`:` 换成 `-`（开头 `/` 去掉、两头包 `--`），与 pi 的 `encodeCwd` 逐字符同一规则；
- **文件名**：`<ISO 时间戳（`:`→`-`）>_<id>.jsonl`；id 是 UUIDv7（时间有序）；
- **append-only**：历史行永不重写。会话内容的覆盖靠投影（见下文
  `session get` / `session patch`）；
- **旧 traces/ 不迁移（owner 决定）**：`sessions/` 全新开始；旧的
  `~/.pi-moon/traces/`（及更早的 `~/.pi/agent/traces/`）原地不动、默认不读。
  按 id 解析只找 `sessions/`，旧文件唯一可达方式是显式路径
  `--session ~/.pi-moon/traces/<cwd 编码>/<文件>.jsonl`（恢复后继续在原文件
  追加）；
- **`PI_CODING_AGENT_DIR` 指向 pi 目录的提醒**：兼容保留的回落会把 pi-moon
  的会话文件写进 pi 的 `sessions/`，pi 的 `/resume` 会列出它们 —— 不想污染
  就别设它，或设 `PI_MOON_AGENT_DIR`。

### 文件里有什么

| op / type | 内容 | 什么时候写 |
| --- | --- | --- |
| `type: session`（header） | version / id / timestamp / cwd | 文件第一次落盘时（恢复旧文件不重写） |
| `model.init` | provider / model / thinking / 能力 / context window | 首次，以及模型或档位变化时 |
| `message` | 一条对话消息（user / assistant / toolResult / system） | 消息第一次出现时 |
| `compact` | 压缩后的**整份** messages（重置历史）；可选 `usage`：摘要那一次调用的用量（修前文件没有） | `state.compaction_epoch` 变化时 |
| `prompt.init` | system prompt + **装载时**那批工具（head） | 会话第一次落盘时 |
| `tools.changed` | **当前**工具集（中途换过才有） | 工具集第一次落盘时，以及此后每次变化时 |
| `add` | 轨迹节点的**完整**字段（带 `seq`） | 节点第一次出现时 |
| `close` | 节点的闭合补丁（id / status / ended_at） | 之前 add 过、后来闭合时 |
| `project` | 投影：覆盖 / 删除 / 插入某条消息 | 仅 `session patch` 追加 |

轨迹用 `add` + `close` 而不是每次写整棵树：长会话里只有新节点和「刚闭合」的
节点会产生新行。回放时先逐条 `add`，再应用 `close`，最后重算 tip
（`@trace.recompute_tip`：按插入顺序最后一个闭合且会推进 tip 的节点）。

### 用量累计怎么回放

恢复会话时 `session_usage`（CLI 末行的「会话累计」）从文件全量重算：

- 每条 `message` 记录里 assistant 消息的 `usage` 逐条相加（含已落盘、后来被
  compact 吞掉的历史 —— 它们作为 `message` 记录计过费，compact 重置历史不会
  重置账。已知边界：headless 一轮只在 maybe_auto_compact 之后 flush 一次，
  压缩发生的那轮里压缩前的调用不会成为 `message` 记录，恢复累计会少这一截）；
- 每条 `compact` 记录的顶层 `usage`（摘要那一次调用的用量）相加；
- `compact.messages` 里的 usage **不**重复计（kept 尾巴此前已作为 `message`
  记录计过）；`project` 记录不计（投影不是计费调用）；
- 修前文件没有缓存分栏与 `compact.usage`：缺键按 0，摘要调用用量缺失不可
  补；且旧文件 `input_tokens` 含缓存，恢复后的 `in` 与台账不可比。

压缩完成时 `last_compaction.usage` 记下摘要调用的用量，落盘器写 `compact`
记录时带上，下次恢复才能把这次摘要计回累计。

坏行直接跳过——崩溃时最后一行可能是截断的 JSON，不影响前面的记录。

## session get / session patch：模型改自己的会话

pi-moon 的工具面只有 shell（默认 bash，Windows 下再加 powershell），并在 bash 环境里注入本会话事实来源文件的路径
（`PI_MOON_SESSION` / `PI_MOON_SESSION_ID`）。模型在 bash 里用两条子命令
对自己做查看与修改：

```bash
pi-moon session get                                        # JSONL → transcript（中间态）
pi-moon session patch --json '<patch>'
```

省略 `--session` 时两条子命令读环境变量 `PI_MOON_SESSION`；显式
`--session <file|id>` 优先于环境变量 —— 要看别的会话才传。目标可以是文件
路径或会话 id（id 走 sessions/ 目录解析，`--agent-dir` 语义不变）；都没给
就报用法错误，不猜。

### get：带 ref 的中间态

`get` 的输出**不是**最终交给 LLM 的请求体，而是中间态 transcript：每条消息
带 `ref`（`{line, op, index}`）指回事实来源文件的具体一行，另有
`projected_by`（哪些投影行覆盖过它）与 `deleted`（被投影删掉）。ref 是投影
操作的定位手段 —— 没有它，覆盖就无从谈起。

`--jsonpath '<expr>'`：表达式的根是**整份 transcript**（`transcript_json`
输出的 `{session, file, model, entries}` 对象），输出**匹配节点**的 JSON
数组（0 个 → `[]`）—— 可作 `--tail`（`entries[-2:]`）与 `--live`
（`entries[?(@.deleted==false)]`）的替身。JSONPath 子集：`$` 可省、
`.name`、`[n]`/负下标/切片、`[*]`、并集、`[?(@.k==v)]` 过滤器（含 `!`
非，过滤器右值可字面量 / `@` 相对路径 / `$` 根路径）；不支持 `..`、函数、
正则。查询串不合法报错退出（stderr 带位置与原因）；没有命中是空数组，
不是错误。

```bash
pi-moon session get --jsonpath 'entries[-2:]'                                 # 最近两条
pi-moon session get --jsonpath 'entries[?(@.deleted==false)].ref.line'        # 未删条目的行号
pi-moon session get --jsonpath 'entries[?(@.message.role=="assistant")].ref.line'
pi-moon session get --jsonpath 'entries[?(@.ref.line==5)].message.content[0].text'
```

### patch：append-only 投影 + 先验证后落盘

patch 形状（单条，或用 `ops` 数组一次做多条 —— 组合操作如成对删掉
tool call / toolResult 必须用数组，否则删谁都报悬空）：

```json
{"target":{"line":12, "op":"message", "index":0},
 "action":"replace|delete|insert_after",
 "message":{…}, "by":"agent", "reason":"…"}
{"ops":[{…}, {…}], "by":"agent", "reason":"…"}
```

target 按 `{line, op, index}` 三元组定位：line 必填；op / index 可选但给了
就必须匹配。compact 记录的一行携整份历史，多条目共享同一行 —— 此时
`index` 是唯一消歧手段，不给会明确报错而不是猜第一条。

流程：回放 → 逐条按 ref 定位 → **内存里模拟追加**（与真实落盘用同一套
补换行归一化，两边字节一致）→ 完整性校验**做差**（只对 patch 引入的增量
负责，文件里本就有的悬空 call 不拦新 patch）→ 全过才真正追加投影行 →
落盘后重读再验。校验规则：

1. 投影之后至少剩一条消息；
2. 每条消息能「编码 → 解码」无损往返；
3. `toolResult` 的 `tool_call_id` 必须能在它之前的 assistant 消息里找到；
4. assistant 的每个 tool call 必须在之后有同 id 的 `toolResult` 接住。

校验不过：文件一个字节都不动，错误清单走 stderr、退出码非零。落盘后重读
校验万一失败（磁盘 / 并发），返回 `ok:false` 且 **`written:true`** —— 此时
不要盲目重试，先 `session get` 看现状。历史行永不改写 —— 覆盖在回放时由
投影生效，原始记录始终保留在文件里。

### 字段级寻址：path / value 打消息内部字段

op 带 `path`（JSON Pointer，RFC 6901）时是**字段级**操作：`replace` /
`delete` / `insert_after` 打到消息内部，不再动整条：

```json
{"target":{"line":12}, "action":"replace",
 "path":"/content/0/text", "value":"改后的文本", "by":"agent"}
```

- `replace` / `insert_after` 必带 `value`（JSON 值），`delete` 禁带；
  `path` 与 `message` 互斥 —— 不带 `path` 就是前文的整条消息操作；
- 指针三语义：replace 覆盖既有键/元素（目标必须存在）、delete 删除
  （数组右则左移）、insert_after 插到目标之后（`/content/-` 追加末尾、
  对象新键落盘、已存在键拒 —— 覆盖请用 replace）；
- 类型检查：replace 的旧值为 null（可选字段缺省）时任意类型放行，否则
  新旧 JSON 类型必须一致；
- `/role` 拒 —— role 是消息判别字段，换消息种类是整条 replace 的事；
- 改写后的**整条消息**必须能严格解码（未知 content type / 空 content /
  块必需字段缺失都拒），否则文件不动；
- 落盘动作恒为整条 `replace`（规划 §4.3 关键决策），另带
  `field:{action, path, value?}` 审计字段：回放忽略它，旧二进制读新文件
  只见 replace + message，前向兼容；同一 ops[] 里多条 field op 按
  overlay 逐条叠加，每条记录的 message 都是当时的累计结果。

### patch 的生效时机与压缩边界

- patch 落盘即持久，但**运行中的本回合内存消息不变**：本回合的 LLM 仍看
  旧序列，投影在下次 resume / 重放后生效；
- 真实压缩（`[summary] + kept`）不会静默抹掉投影：CLI / Web UI 的自动压缩
  可能发生在落盘器 flush 之前，kept 几乎必然含本回合尚未 flush 的消息（文件
  是压缩前内存的**前缀**、kept 是它的**后缀**），所以对齐做的是「kept 前缀
  ↔ 文件后缀」的最大重叠 —— 重叠区间内的投影（replace / delete /
  insert_after）烘进 compact 记录，未 flush 的尾巴原样保留；resume 后再压缩
  时改与投影后视图
  对齐，内存序列本身已含投影，直接沿用不重复处理、不误告警；
- 边界：作用在**被摘要吞掉的历史**上的投影会随摘要失效（stderr 会提醒）；
  摘要文本在压缩时已算好，改被吞掉的旧消息应在压缩后重做；
- 无法安全合并时（投影与内存不同源且对齐失败）flush 会在 stderr 告警；
  compact 之后被吞掉的 project 行在回放中被跳过，`session get` 不再显示。

## 什么时候写

CLI 在**一个回合跑完**后 flush 一次（以及启动装载后、退出前）。这是刻意的粒度：

- 写盘不是环上的 action，不参与 reducer，也不打断流式输出；
- 同一个 `flush` 既给一次性模式用，也给 Web UI 用：Web UI 不在回合边界 flush，
  而是每 400ms 轮询一次「脏」标记（回合开工 / 工具结果 / 压缩完成 / 回合结束置脏），
  醒来就把还没落盘的部分追加进去（页面上不会出现「聊了半天文件里只有第一句」）。
- 一回合内崩溃会丢这一回合（包括它的工具调用），但不会丢掉更早的历史；
- `SessionWriter` 是**值类型**：`flush` 返回新的 writer + 游标，调用方把
  `SessionPersisted(cursor)` 送回环上。写失败保留旧游标，下一次再重试。

```text
一个回合结束
   │
   ▼
SessionWriter::flush(state)
   └─ 唯一文件：header → model.init → compact → message
              → prompt.init / tools.changed → model.init → add / close
   │
   ▼
(新 writer, 游标) → dispatch SessionPersisted(游标)
```

## 恢复

启动时如果会话文件存在：

1. `@session.load_session` 逐行回放 → `messages` / `trace` / `prompt` / `model` /
   `persisted_seq`；
2. CLI 构造 Agent 后 dispatch **一条** `session.restored` action；
3. 迁移把 prompt / model / messages / trace / 游标一次性写进 state
   （不是逐条重放 `user.message` —— 那会在轨迹树上重复节点、tip 也会错位）；
4. `SessionWriter::restored` 把游标接上，之后的 flush 只写新增部分。

恢复出来的状态是「静止的会话」：相位 idle、流式缓冲清空、没有打开中的容器、
队列为空。下一句用户输入照常从 `trace.tip_id` 往下接。

压缩过的会话恢复回来仍然是压缩过的状态：回放遇到 `compact` 记录就把 messages
整份重置成那条摘要 + 尾巴，之后的 `message` 记录再从它后面长。模型不会「想起」
被丢掉的那部分 —— 那才是对的：摘要就是全部上下文了。

## 用法

```bash
# 新建会话（默认就会落盘）
moon run cmd/pi-moon -- -p "读 README.md 的前 3 行"

# 指定文件；存在则恢复，不存在则新建
moon run cmd/pi-moon -- -s logs/today.jsonl -p "继续"

# 按 id 恢复（退出提示给的那条命令；先在 cwd 目录扫，找不到再扫其它目录）
pi-moon --session 01a17290-d39e-7e4f-a66a-1f3668ba612c

# 模型自改会话（bash 里省略 --session 即读 PI_MOON_SESSION）
pi-moon session get
pi-moon session patch --json '{...}'

# 恢复 sessions 目录里最新的那份
moon run cmd/pi-moon -- -c -p "刚才说到哪了？"

# 多轮 Web UI（浏览器打开提示的地址；页面里 /new 新会话、/tools 换工具、/compact 压缩）
moon run cmd/pi-moon -- -i

# 不读不写
moon run cmd/pi-moon -- --no-session -p "..."
```

Web UI 的侧栏列 cwd 对应目录下的会话（`/api/sessions`，修改时间倒序，条目显示
文件名里的 id 与时间）。`-i` 启动时按 `-c` / `--session` 装载，装载走
`SessionRestored` 把 messages / 轨迹 / 装载段 / 模型整体装回，落盘器换成
`SessionWriter::restored` 的游标 —— 接着同一份文件写，不往旧文件追加当前会话的
历史。页面里点「＋ 新会话」走 `/api/new`：旧会话先落盘，再开一个新文件
（文件名 id = header id = 响应 id），新 writer 在 `ConversationReset` 归约之后换上。

stderr 会打出这一次用的是哪个文件、恢复了多少：

```text
[session] 恢复 ~/.pi-moon/agent/sessions/--C--...--/2026-10-25T...jsonl（4 条消息 / 15 个节点）
[workbuddy/cn:deepseek-v4.1-flash (thinking=high)]  tools=read,bash,...  session=...  按 Ctrl-C 中断
```

## 验证过的行为

- 一次会话（`-p "记住 42"`）→ 文件里有 prompt.init / model.init / 节点 / 消息；
- 第二次用同一个 `-s` 启动 → `session.restored` 装回 2 条消息 / 9 个节点，
  模型能基于历史回答 `42`；
- REPL 里继续问「42 + 1」→ 回答 `43`，文件继续追加；
- 重复 flush 不产生重复行；恢复后继续写不会重写历史；
- 退出时打 `To resume this session: pi-moon --session <id>`（真落过盘、说过话才打 —— 那条命令要能真的跑起来）；
- 坏行（截断的半行）被跳过；
- pending 节点先写 `add`、闭合后写 `close`，回放出来是闭合的。

测试在 `core/session/session_wbtest.mbt`（含路径 / `--continue` 选最新）。

## 已知边界

- **一次回合内不落盘**：flush 发生在 `agent.send` 返回之后；回合中途崩溃会丢
  这一回合。要更细的粒度，需要把 flush 挂到 effect 边界（`RunAgent` /
  `RunTools` 之后），而不是每次 token 都写。
- **`conversation.reset` 不落盘**：messages 只增不减（压缩是例外：它写一条
  `compact` 记录把历史整段换掉）；CLI 目前没有 `/clear`。
- **prompt / model 记录只保留最后一次**：回放取最后一条；没有「会话中途换过
  哪些模型」的完整时间线（轨迹节点里有 event，但 message 级历史不追）。
- **工具集以恢复出来的记录为准**：有 `tools.changed` 就用它，否则用
  `prompt.init` 里那批；即使当前 `settings.json` 改了 `defaultTools` 也不会
  覆盖会话里的选择（否则历史里的 toolCall 会对不上）。
- **普通流式回合的首字前中断要等 TTFT**（与 R8-m2 同形的既有缺口）：
  压缩路径的中断检查点已外扩到「连接 / 写请求体 / 等响应头」段
  （`end_request_or_abort`，压缩中点新会话不再干等完整 TTFT）；普通回合
  （`stream_chat`）的 `end_request()` 仍不感知中断 —— 网关在首个 token
  就绪时才回响应头，历史越大 TTFT 越长，这段时间内按中断 / 换会话要等
  到首字节之后的分片边界才生效（最终状态始终正确）。修它要改普通回合的
  中断语义（首字前掐断走 llm.failed 还是 aborted 标记），与 R6-M1 接受
  的「首字前中止」口径相关，暂不动。
- **Web 桥的会话**（issue #38，集成时按新布局改写）：每个页面会话一份会话
  文件（`x-pi-moon-session` → 内核会话），绑定关系记在
  `<agent dir>/web-bindings.jsonl`（解绑写墓碑行）。服务重启后按索引懒加载：
  首次被请求时 `resolve_session_paths` + `load_session` 一把读回消息与轨迹
  （会话文件本身就是原 trace JSONL，不需要也不能再单独指轨迹路径），经
  `SessionRestored` 装进新 Agent。页面删会话只解绑（移出注册表 + 墓碑），
  文件保留，`--session <id>` 仍可恢复。