# 阶段 1 K1：MoonBit provider_wbtest（83 块）→ Go 测试映射表

> 评审清单 K1 要求（go-full-migration.md §7）：MoonBit 测试块 → Go 测试的
> 映射表，数量对得上，缺的有理由。行为规范 =
> `core/provider/provider_wbtest.mbt`（55 同步块 + 28 async 块）。
> 状态口径：**已移植** = 同一行为有 Go 断言；**部分** = 主路径已覆盖、
> 残余面注明；**延后** = 消费方在后续阶段；**舍弃** = 有意差异，附录 C 行号。
> 评审轮（F1–F6 修复后）更新：新增 T23、stop_reason 矩阵、流中 error 双协议、
> strict 形状、价目显式 0、truncate rune 六组。

## 同步块（55）

| MoonBit 块（行号） | Go 对应 | 状态 |
| --- | --- | --- |
| 53 / 80 models.json 两形状 | `TestLoadPiConfigParsesProviderShapes` / `TestLoadPiConfigLegacyModelShape` | 已移植（Go 另加保序断言） |
| 93 凭证优先级 | `TestResolvePriority` | 已移植 |
| 118 settings 默认 | `TestResolvePriority` | 已移植 |
| 133 内置 deepseek + env key | `TestResolveBuiltinAndSynthetic` / `TestProviderEnvKey` | 已移植 |
| 157 未知 provider / 协议错误文案 | `TestResolveErrors` / `TestResolveUnknownProviderUnspecifiedWording` | 已移植 |
| 183 `<ID>_API_KEY` | `TestProviderEnvKey` + `TestResolvePriority`（env 档） | 已移植 |
| 249 请求体 system / tools / 思考参数 | `TestOpenAIWireShape` / `TestOpenAIInjectByFormat` / `TestOpenAIToolDefinitionShape` | 已移植（strict:false 已消除，F5） |
| 329 摘要请求体 | — | **延后 S7**：消费方 core/compact 在阶段 2；接压缩前补 SummaryRequest 入口 + 本行转正 |
| 377 assistant 历史 tool_calls 与 reasoning_content | `TestOpenAIWireShape`（tool_calls）；reasoning_content 不回传 | 部分（回传舍弃 = 附录 C #16，配置诊断已加） |
| 412 SSE 文本/思考/工具分片/usage/[DONE] | `TestOpenAIWireShape` | 已移植 |
| 464 无 finish/DONE 的空流算截断 | `TestMockNoStopTruncation`（Anthropic）+ `TestMockNoStopWithContentDeliversPart`；OpenAI 线同型由评审探针证实 | 已移植（空流判截断的口径差 = 附录 C #12） |
| 473 / 491 分片累积、usage 非零合并 | `TestAnthropicToolLoopDowngradesThinking` / `TestAnthropicWireShapeThinkingAndSystem` | 已移植 |
| 516 Error 事件透传 | `TestInStreamAnthropicErrorEvent`（Anthropic 表）+ `TestInStreamOpenAIErrorClassification`（OpenAI 上游措辞，F2） | 已移植 |
| 532 / 553 / 587 usage 三例 | `TestUsageFromGoaiSixFields` + golden 回放 | 已移植（DeepSeek 顶层 `prompt_cache_hit_tokens` 回落路径由 goai 解析承担，无直测——goai 单元行为，不在本层断言面） |
| 606 cached_tokens 显式 0 胜过顶层回落 | — | **舍弃**：附录 C #3（X12 ⑤，接受 goai「非零」口径） |
| 636 价目回落 | `TestCachePriceFallbackAndExplicitZero` | 已移植（评审轮补：缺键回落 + 显式 0 免费） |
| 660 覆盖内置可省 baseUrl | `TestResolveBuiltinAndSynthetic` | 已移植 |
| 739 / 763 中断两例 | `TestAbortKeepsPartialText` / `TestAbortWithNothingKept` | 已移植 |
| 957 resolve_agent_dir | `TestResolveAgentDir` | 已移植（首启自建目录由 `LoadPiConfigWithEnv` 的 MkdirAll 路径覆盖，未单独直测） |
| 1018 URL 四例 | `AnthropicURL`（goai 拼接覆盖 OpenAI 线） | 已移植 |
| 1048 headers | golden 回放（anthropic-version / x-api-key）+ `TestAcceptHeaderPresent`（Accept，评审轮补） | 已移植（`anthropic-beta` 恒发 = 附录 C #14；空 key 空头 = #21） |
| 1116 apply_line 进度表 | `TestIdleTimeoutIgnoresHeartbeats` / `TestModelEventsExtendIdle` | 部分（role 片 / 未知字段不计进度 = 附录 C #18） |
| 1200 classify_upstream_error | `TestClassifyUpstreamError` + F2 真实路径两例 | 已移植 |
| 2162–2672 anthropic 请求体 / thinking / max_tokens 13 块 | `TestPlanAnthropic*` 5 + `TestAnthropicWireShapeThinkingAndSystem` + `TestAnthropicToolLoopDowngradesThinking` + golden | 已移植（摘要 3 块同 329 行延后 S7） |
| 2696 / 2712 模型级 api、内置 anthropic | `TestResolvePriority` / `TestResolveBuiltinAndSynthetic` | 已移植 |
| 2736 --list-models | — | **延后**：阶段 7 CLI |
| 2763 / 2846 / 2897 / 2915 / 2982 / 3002 / 3046 anthropic SSE 七块 | golden 回放 + `TestMockCRLF` / `TestMockSplitAcrossChunks` + usage 测试 | 已移植 |
| 2867 error 事件 kind 对照表 | `TestInStreamAnthropicErrorEvent`（rate_limit）+ 401/529 状态码路径 | 部分（四类型中 timeout_error / authentication_error 走同一张表 `anthropicStreamErrorKind`，纯函数分支已被 `errors_test` 覆盖；wire 层抽一型代表） |
| 2950 stop_reason 矩阵七值 | `TestAnthropicStopReasonMatrix`（评审轮 F3 补齐） | 已移植（refusal 文案缺 explanation = 附录 C #22） |
| 3077 与服务端桥互测 | — | **延后**：阶段 5 |
| 3883 T23b Anthropic note | `TestAnthropicWireShapeThinkingAndSystem` + golden 回放（system 末块） | 已移植 |
| T23 OpenAI note（3815，async） | `TestOpenAIUnattendedNoteT23`（评审轮 F1 补齐） | 已移植 |

## async 块（28）

| MoonBit 块（行号） | Go 对应 | 状态 |
| --- | --- | --- |
| 1219 / 1298 / 1414 / 1490 / 1545 / 1593 守卫六例 | `TestIdleTimeoutIgnoresHeartbeats` / `TestTotalTimeoutCapsInfiniteStream` / `TestModelEventsExtendIdle` / `TestTTFTTimeout` | 已移植（真实 sleep，余量已放宽；守卫是墙钟逻辑，注入时钟与 guard 重构收益不成比例，K3 接受） |
| 1658 TTFT 阶段中断秒级生效 | `TestAbortWithNothingKept`（TTFT 阶段轮询路径） | 已移植（同一 select 循环覆盖） |
| 1373 EOF 断流按网络错误 + 上下文文案 | `TestMockNoStopTruncation` | 已移植 |
| 1932 撕裂字节重组（#68） / 2001 畸形数据秒级报错 | `TestMockSplitAcrossChunks`（撕裂）；畸形数据（goai 静默跳过坏行，不产 chunk → 由 idle 兜底） | 部分（畸形数据行为 = goai 宽容口径，idle 兜底等价；不单独断言） |
| 3166 / 3290 anthropic 端到端两轮降级 / 自适应工具循环 | `TestAnthropicToolLoopDowngradesThinking` + `TestPlanAnthropicOffAndDowngrade` / adaptive plan 用例 + golden | 部分（自适应 wire 层工具循环无独立用例；plan 层已覆盖，golden 语料扩展时补） |
| 3378 分块跨行 / 3419 非 2xx 信封 / 3560 流中 error | `TestMockSplitAcrossChunks` / `TestStatus401Auth` `TestStatus429Retryable` `TestStatus529Overloaded` / `TestInStreamAnthropicErrorEvent` | 已移植 |
| 1703 / 1770 / 1819 / 3625 summarization_call 四例 | — | **延后 S7**：随阶段 2 压缩 |
| 987 / 1070 默认目录与首启自建 | `TestResolveAgentDir`（自建路径实现内覆盖） | 部分 |
| 673 / 876 run_tools ToolProgress / 外部工具 | — | **延后**：阶段 2 / 3（effect 表接线） |
| 771 / 799 / 826 / 849 底层守卫四例 | 由 `RunChat` 整体守卫用例等价覆盖 | 已移植（等价） |

## 未移植块归因汇总

| 原因 | 块 | 善后 |
| --- | --- | --- |
| 消费方在阶段 2+（S7） | 329、2162 段内摘要 3 块、1703/1770/1819/3625、673/876、2736、3077 | 阶段 2 接压缩前补 SummaryRequest；其余随各阶段转正 |
| 有意舍弃（附录 C） | 606（#3）、377 的 reasoning_content（#16）、1116 的 role 片/未知字段（#18） | 已登记，无善后 |
| 等价覆盖 | 771/799/826/849、2001 | 无 |
| 语料欠账（S10） | OpenAI 线无 MoonBit 录制 golden（F1/F5 类偏差曾因此漏网） | 阶段 2 开工前补 `mock-openai-chat.mjs` + 录 `openai-completions-basic`（两轮工具循环 + headless 尾注 + deepseek thinking） |
