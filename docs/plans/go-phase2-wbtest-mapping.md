# 阶段 2 K1：MoonBit 内核测试块 → Go 测试映射表

> 评审清单 K1（go-full-migration.md §7）：MoonBit 测试块 → Go 测试的映射表，
> 数量对得上，缺的有理由。行为规范 = 冻结基线的 MoonBit 测试文件。
> 状态口径与阶段 1 相同：**已移植** / **部分** / **延后** / **舍弃**。
> 评审轮（F1–F11 处置后）更新：新增 F1 启用检查修正、F2 重解析、F3 串行、
> F4 五条补测、F6 假插件 composition、指纹语料对照。

## core/loop/loop_wbtest.mbt（30 块 → 30）

| MoonBit 块 | Go 对应（`loop_test.go` / `loop_more_test.go`） | 状态 |
| --- | --- | --- |
| user.message 只发 turn.start | `TestUserMessageFiresOnlyTurnStart` | 已移植 |
| turn.start 发 step.start + agent.run | `TestTurnStartFiresStepStartAndAgentRun` | 已移植 |
| 有工具 llm.done 发 runTools | `TestLlmDoneWithToolsRunsTools` | 已移植 |
| 无工具 llm.done 关 step | `TestLlmDoneWithoutToolsClosesStep` | 已移植 |
| 超时可重试同容器 | `TestTimeoutRetryKeepsSameContainer` | 已移植 |
| session.restored 一次性装回 | `TestSessionRestoredLoadsAtomically` | 已移植 |
| tools.changed 只改当前集 | `TestToolsChangedDeclaresOnce` | 已移植 |
| tools.changed updated + head 不动 | `TestToolsChangedUpdatedKeepsHead` | 已移植 |
| compact.request 开 pending 发 run-compact | `TestCompactRequestPlansAndFiresRunCompact` | 已移植 |
| compact.request 环在跑不压 | `TestCompactRequestRejectedWhileRunning` | 已移植 |
| compact.request 压缩中挡住 | `TestCompactRequestRejectedWhileCompacting` | 已移植 |
| compact.done 整份换历史 | `TestCompactDoneSwapsHistoryAndClosesNode` | 已移植 |
| session_usage T-L1 全分量相加 | `TestSessionUsageAddsAllComponents` | 已移植 |
| session_usage T-L3 恢复带回 | `TestSessionUsageRestoresAndAccumulates` | 已移植 |
| session_usage T-L4 reset 归零 | `TestSessionUsageResetsOnConversationReset` | 已移植 |
| session_usage T-L5 aborted 带账 | `TestSessionUsageAbortedAccumulatesButSkipsContext` | 已移植 |
| session_usage T-L6 迟到 done 不入账 | `TestSessionUsageLateLlmDoneRejected` | 已移植 |
| compact.failed 对话不动 | `TestCompactFailedKeepsConversation` | 已移植 |
| compact.request 没什么可压回 done | `TestCompactRequestNothingToCompact` | 已移植 |
| decide_compaction 三路径 | `TestDecideCompaction` | 已移植 |
| steer 回合结束投递 | `TestSteerDeliversAtTurnEnd` | 已移植 |
| obs-1 llm.done(aborted) 不投队列 | `TestLlmDoneAbortedSetsFlagAndWithholdsQueue` | 已移植 |
| UI 只改 state.ui | `TestUiEventsOnlyTouchUiState` | 已移植 |
| UI 滚动语义 | `TestUiScrollSemantics` | 已移植 |
| UI 面板夹回 | `TestUiPickerSemantics` | 已移植 |
| SessionRestored 保留页清滚动 | `TestSessionRestoredKeepsPageZeroesViewport` | 已移植 |
| queue.clear 留痕 | `TestQueueClearLeavesTraceMarks` | 已移植 |
| W3 双发第二条排队 | `TestW3UserMessageQueuesAsSteer` | 已移植 |
| W3 compacting 拒收不变 | `TestW3CompactingStillRejects` | 已移植 |
| W3 僵尸收口补尾 | `TestW3ZombieCloseRepairsTail` | 已移植 |

## core/loop/async_safety_wbtest.mbt（7 块 → 7）

| MoonBit 块 | Go 对应（`safety_test.go`） | 状态 |
| --- | --- | --- |
| abort 贯穿工具批次 | `TestAbortThroughToolBatch` | 已移植 |
| 中断后队列不投递 | `TestInterruptWithholdsQueues` | 已移植 |
| steer 批后先投 | `TestSteerDeliversBeforeNextStep` | 已移植 |
| 重复 toolResult 忽略 | `TestDuplicateToolResultIgnored` | 已移植 |
| abort 落批次末尾 | `TestAbortAtBatchTail` | 已移植 |
| 闲时 abort 无害 | `TestIdleAbortIsHarmless` | 已移植 |
| 中断 + followUp 不投递 | `TestInterruptWithholdsFollowUp` | 已移植 |

## core/loop/model_check_wbtest.mbt（2 块 → 2）

| MoonBit 块 | Go 对应（`modelcheck_test.go`） | 状态 |
| --- | --- | --- |
| 全字母表深度 3 | `TestModelCheckFullAlphabetDepth3` | 已移植 + golden 指纹对照（15 态，与 MoonBit 逐项一致） |
| 中断子集深度 5 | `TestModelCheckAbortSubsetDepth5` | 已移植 + golden 指纹对照（48 态，与 MoonBit 逐项一致） |

指纹语料：`testdata/golden/kernel/modelcheck-{depth3-full,depth5-abort}.txt`
（排序去重集合 + 头部注释记 alphabet/depth/visited 数）。跨侧对照方法：
临时 wbtest（复用同包 mc_loaded/mc_alphabet/mc_pump，收集点与 mc_dfs 同构）
打印两侧集合逐项比对后**删除该文件**，MoonBit 冻结树零改动；对照曾抓出
Go 侧 dropFirst 整队列清空的真回归（已修，见
`TestDropFirstKeepsTail`）。`go test ./internal/loop/ -update-fingerprints`
再生语料；日常运行逐字节比对。

## core/runtime/runtime_wbtest.mbt（10 块 → 10）

| MoonBit 块 | Go 对应（`runtime_test.go`） | 状态 |
| --- | --- | --- |
| 全环闭合（工具 + 最终回答） | `TestFullLoopCloses` | 已移植 |
| 超时重试同容器 | `TestTimeoutRetryStaysInOneStep` | 已移植 |
| steer 工具后插入 | `TestSteerInsertsBeforeNextLlmCall` | 已移植 |
| followUp 开新回合 | `TestFollowUpOpensNewTurn` | 已移植 |
| 轮数上限 stop 节点 | `TestMaxTurnsStopsWithStopNode` | 已移植 |
| RunCompact 真被 await | `TestCompactEffectAwaited` | 已移植 |
| dispatch_ui 同步归约 | `TestDispatchUiSynchronous` | 已移植 |
| 事件汇顺序 | `TestEventSinkOrdering` | 已移植 |
| 事件汇钩子炸不伤环 | `TestEventSinkFailureDoesNotHurtLoop` | 已移植 |
| 预算耗尽（obs-4） | `TestBudgetExhaustionKillsLoop` | 已移植 |

## core/runtime/composition_wbtest.mbt（4 块 → 4）

| MoonBit 块 | Go 对应（`composition_test.go`） | 状态 |
| --- | --- | --- |
| 中断贯穿批次（无钩子宿主） | `TestAbortThroughBatchHostWithoutHooks` | 已移植 |
| 宿主漏交结果内核合成 | `TestHostMissesResultsKernelSynthesizes` | 已移植 |
| 宿主发错 id 拒收 | `TestHostWrongIdRejected` | 已移植 |
| 中断后队列不自动投递（整环） | `TestCompositionInterruptWithholdsQueuedFollowUp` | 已移植 |

## core/compact/compact_wbtest.mbt（8 块 → 8）

| MoonBit 块 | Go 对应（`compact_test.go`） | 状态 |
| --- | --- | --- |
| estimate_tokens chars/4 | `TestEstimateTokens` | 已移植 |
| effective_settings 夹紧 | `TestEffectiveSettingsClamps` | 已移植 |
| plan_cut 不切 toolResult | `TestPlanCutSkipsToolResult` | 已移植 |
| plan_cut 切在轮中给 turn_prefix | `TestPlanCutSplitTurn` | 已移植 |
| plan_cut 无可摘返回 None | `TestPlanCutNothingToCompact` | 已移植 |
| 摘要消息结构标记 | `TestSummaryMessageMarkers` | 已移植 |
| last_summary_text | `TestLastSummaryText` | 已移植 |
| file_lists 抽路径 | `TestFileLists` | 已移植 |

## core/trace/trace_wbtest.mbt（4 块 → 9 函数）

Go 侧按模型面拆细（tip 规则 / patch / recompute / seq / children+path /
stats×2 / 渲染 / meta）：`trace_test.go` 的 `TestTipRules`、
`TestPatchRules`、`TestRecomputeTip`、`TestNodeSeq`、`TestChildrenAndPath`、
`TestStats`、`TestRenderTreeContainsRows`、`TestFormatDuration`、
`TestMetaGet`。MoonBit 块覆盖面全部落入；拆细不缺面（评审复核 pass）。

## core/common、core/message（无独立 wbtest 面的策略函数）

`common_test.go`（5）/ `message_test.go`（3）：分类顺序敏感
（ECONNABORTED=network）、可重试面、cause 推导、文案、usage 七分量加减、
配对访问器。MoonBit 侧由消费方测试覆盖，Go 侧直接断言。

## MoonBit 无测、Go 侧按 K2 补齐（评审 F4 + 本轮修复）

| 路径 | Go 对应 | 来源 |
| --- | --- | --- |
| dedupe_tool_call_ids（同轮重复 id、历史占用顺延 #3） | `TestDedupeToolCallIDsRenamesDuplicates` | F4 |
| QueueDelivered 防重入（状态原样、wiring 照发 start_step） | `TestQueueDeliveredReentryGuard` | F4 |
| session.persisted 游标只进不退 | `TestSessionPersistedOnlyMovesForward` | F4 |
| step.end turn_steps 回退 quirk | `TestStepEndQuirkPreserved` | F4 |
| 事件汇 sink 内回灌 Enqueue 不死锁 | `TestEventSinkCanEnqueueDuringDelivery` | F4 |
| dropFirst 整队列清空回归（指纹对照抓出） | `TestDropFirstKeepsTail` | 跨侧对照 |
| 未声明名字→未知工具、路由不执行（F1） | `TestToolRouteChainOverridesFallback` 修正 + 用例 | F1 |
| 并发 Run 串行（runMu） | `TestConcurrentRunsAreSerialized` | F3 |
| Config 按 state 重解析（/model 即刻生效；解析错 = model 失败且不开流） | `TestKernelConfigReResolvesPerCall` / `TestKernelConfigResolveErrorIsModelFailure` | F2 |
| 假插件整环 composition ×2（路由覆盖 / 中断贯穿） | `TestKernelPluginRouteComposition` / `TestKernelPluginInterruptThroughBatch` | F6/K4 |
