# async safety：内核的中断与取消性质

对标 vHarness（arXiv 2612.20556）的口径，把 pi-moon 内核（reducer + 接线 +
轨迹）的异步安全性质显式写下来。vHarness 用 Verus 做形式化证明；pi-moon 用
**纯 reducer 架构 + 显式性质回归测试**（`core/loop/async_safety_wbtest.mbt`）
逼近同一组保证。

## 内核执行模型

- **run-to-completion dispatch**：action 是内核唯一的输入。归约一条 action
  的过程中没有任何 `await`——中断只能发生在两条 action 的边界上。
  这是架构白拿的红利，等价于 vHarness 的 "interrupt-safe kernel call"。
- **状态只能由 action 改**：每个字段都能从「action 序列 + 初始状态」重算，
  不读时钟、不读环境（时间由调用方注入）。
- **effect 是数据**：接线表返回 `Cmd`（`RunAgent` / `RunTools` / `RunCompact`），
  运行时解释执行。effect 通过 `dispatch.send(action)` 把结果送回环上。

## 机器验证（性质的可执行形态）

性质不是注释，是代码。单一事实来源：`core/loop/safety.mbt` 的
`async_safety_violations(state)`（空数组 = 全部成立）。三类消费者共用这一份：

1. **场景回归**（`core/loop/async_safety_wbtest.mbt`）：手工挑的竞态路径，
   每步断言不变量；
2. **有限深度穷举**（`core/loop/model_check_wbtest.mbt`）：从初始状态出发，
   按 21 条 action 的字母表枚举全部序列（深度 3，带状态指纹去重），另外对
   中断相关子集做深度 5 定向深挖。每个可达状态都断言无违规 —— 场景层靠人
   想到竞态，穷举层覆盖「深度以内所有可达的竞态」。**它已经抓到过四个真
   bug**（见下节"穷举器的战果"）；
3. **组合检验**（`core/runtime/composition_wbtest.mbt`）：注入真实宿主
   effect 表跑整环，宿主各种不自觉（漏交结果、发错 id、中断送达时序错乱）
   时断言内核保证依然成立，且每条 action 之后都不变量不被破坏 ——
   vHarness「内核 × 异步宿主模型组合证明」的测试替身。

架构约定：`idle` 先落、回合容器由下一跳 `TurnEnd` 关闭（followUp / steer 的
投递决策住在 TurnEnd 里），所以组合观测器看到「idle + 回合容器开着」的瞬态
不算违规；step / 工具节点 / 两份账目与 idle 是原子关闭的。

## 性质

每条性质都有对应的回归测试（括号内是场景编号）：

- **P1 结果配对**：每个 toolCall 恰好对应一条同 id 的 toolResult；重复结果
  被忽略（`ToolResult` 迁移判重）。丢了结果，下一轮请求就是非法消息序列。
- **P2 取消完整性**：`abort.request` 之后——
  - 不再起新的 LLM 调用（`ToolBatchDone` 在 `aborted` 时直接收回合）；
  - 队列里的 followUp / steer **不被自动投递**（`TurnEnd` 在 aborted 时
    跳过投递）——取消不仅要停当前动作，也不能放出排在后面的动作；
  - 回合以 `TurnAborted` 收尾，树上留停止节点，「为什么停了」可查。
- **P3 中断安全**：任何 action 在任何边界注入，P4 仍然成立（场景 1–7 全部
  断言 `assert_protocol_legal`）。
- **P4 协议合法性**：`messages` 里每条 toolCall 块都有匹配且在前面的
  toolResult。这是发给模型的历史，坏了就是非法请求。
- **P5 运行中撤销**：运行中的 shell 进程响应中断——`should_abort` 由
  并行 watcher 每 50ms 轮询，查到即杀进程；结果带「用户中断」且 `is_error`。
  起跑之前也查一次：用户在上一条工具结束的瞬间按了 Esc，下一条就不该再跑。

## 取消的两条通路

| 通路 | 机制 | 覆盖 |
|---|---|---|
| effect 侧（掐断） | `ProviderHooks.should_abort` 闭包：LLM 流在分片边界轮询（provider），工具批次在条与条之间轮询（effect），shell 进程由 watcher 杀（tools） | 真正停止 I/O 与进程 |
| 内核侧（知晓） | `AbortRequest` action：TUI 的 Esc / Ctrl+C 在立起 `tui.abort` 的同时把它推进 `pending_actions`，reducer 设 `state.aborted` | 批次收尾、队列保持、轨迹节点、回收合 |

两条通路感知的是同一个事实，谁先到都不破坏对方：
effect 侧先掐断 → `LlmFailed(Aborted)` 收回合（原有路径）；
内核侧先知晓（effect 表没有钩子，如 demo / 远程表）→ `ToolBatchDone` 收回合
（新增路径）。**中断不再依赖「effect 侧必须有钩子」这一隐式假设。**

## 中断后的队列语义

生成中插的话（steer / followUp）在中断后**留在队列里**，不自动开新回合。
出口有二：闲时 Esc 把话取回输入框；`/continue` 重新开跑。这是刻意的：
用户按停的意思是「到此为止」，把队列自动放出来等于替用户撤销他自己的取消。

## 穷举器的战果

模型检查上线当天抓到的四个真 bug（全部是内核侧守卫缺失，宿主自觉掩盖了它们）：

1. **孤儿调用穿透失败路径**：`CallingTools` 中收到 `llm.failed` / `llm.giveup`
   时，pending 调用不回收就转 idle —— 消息序列非法。修复：迁移内为孤儿合成
   失败结果（`resolve_orphan_tool_calls`），内核自己保证配对，不依赖宿主补。
2. **无主结果被收进历史**：id 不在批次里的 `tool.result` 照样追加进 messages
   —— 下一轮请求「有结果无调用」。修复：拒收。
3. **无主工具调用入账**：`tool.start` 同样照单全收，idle 留下执行中的工具。
   修复：拒收。
4. **过期 `llm.done` 接手批次**：`CallingTools` 期间迟到的模型响应会重置相位、
   丢弃批次账目。修复：`llm.done` 只在 thinking 相位接受。

另有 `agent.run` 相位守卫（calling-tools 期间穿入会重置批次账目）与
`step.start` / `turn.start` 空闲守卫（孤儿容器）—— 穷举前它们全靠
「接线只会在正确时机发」这一约定维持，现在由内核强制。

## 边界与已知限制

- effect 侧「正在跑的那一条不打断」的旧规则只对 shell 成立——bash /
  powershell 的进程会被杀（P5）；read / write / edit / grep / find 是纯
  本地快速操作，不等它们中断（杀掉的 shell 可能留下半截文件，pi 同样如此）。
- 远程工具宿主（rtools）的取消目前只到「下一条之前不跑」，宿主进程内的
  取消是宿主自己的事。
- 这些性质由场景语料逼近，不是全量形式化验证：语料覆盖当前已知的竞态形状；
  新的竞态修好后应同时在这里加一条场景。
