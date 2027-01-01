# Provider：读 pi 的配置，走多协议上游（OpenAI 兼容 / Anthropic Messages）

v0.2 把 `RunAgent` 接到了真实模型上。形状仍然是「effect 表注入」：

```
reducer ──► Cmd::RunAgent ──► Agent 的 deferred 队列
                                      │ await
                                      ▼
                         core/provider 的 effect 表
                          ├─ 读 pi 配置（models/auth/settings）
                          ├─ 组请求体（按协议：/chat/completions 或 /v1/messages）
                          └─ 读 SSE（按协议解码）→ dispatch LlmStarted/Delta/Done/Failed
```

## 协议分派：一个枚举 + 五个接缝

上游协议由模型级 `api` 判别键决定（provider 级是缺省，与 pi 同口径）：

| `api` | 协议 | 线格式 |
| --- | --- | --- |
| `openai-completions`（缺省） | `Protocol::OpenaiCompletions` | `/chat/completions` + choices/delta |
| `anthropic-messages` | `Protocol::AnthropicMessages` | `/v1/messages` + message/content_block 事件 |

抽象层很小：`core/provider/protocol.mbt` 里一个 `enum Protocol` 加五个纯函数接缝
—— ① URL（`Protocol::url`）、② 请求头（`request_headers`）、③ 请求体
（`build_request_body` 顶层分派）、④ 流事件解码（`decode_*_line` 产出协议无关的
`SseEvent`，`apply_event` 累积）、⑤ HTTP 错误信封（`http_failure`）。传输环、
空闲超时、中断轮询、累积器、usage→cost、错误分类→kind、hooks **全部共用**；
再加一个协议 = 加一个 variant 与五处 match 臂（#61 的 OpenAI Responses 就这么加）。

模型级 `headers` 对象会原样合并进每次请求的 HTTP 头（同名覆盖协议默认头）；
网关要 `anthropic-beta` 之类时用得上。

## 端点设置与 SSE 解析（本地的一份）

`core/provider/endpoint.mbt` 里是 `Settings` / `TokenUsage` / `SseEvent` /
`parse_sse_line` 的本地实现 —— 逻辑照 [conglinyizhi/moonbit-llm-faceoff](https://github.com/conglinyizhi/moonbit-llm-faceoff)
@0.2.0（MIT）那一小块搬过来的。不再直接依赖它，因为它 `moon.pkg` 里写的是
`supported_targets = "+native"`，只要出现在 import 表里，js 目标连构建计划都排不出来。

分工仍和以前一样：**连接与协议在本项目内，消息体与工具调用也在本项目内**。
搬过来的只有三样纯逻辑：`Settings`（baseUrl → URL）、`TokenUsage`、
`parse_sse_line`（content / reasoning / usage / finish / done）；`request_body` /
`ask` / `stream_parts` / 自带 CLI 都不用（agent 的请求天然是「一整段 messages +
工具定义」，而库的公开 API 是「一句话进、一段话出」）。

传输仍然走 `moonbitlang/async` 的 `@http.post_stream`，读取受两道上限约束：
「无模型事件的空闲」超时与可选的总时长硬顶（`--max-call-time`，默认关）。
native 走 socket + TLS，js 走 `fetch`（`@http` 自己按目标选了实现）。

## 配置：与 pi 同形状、异址

形状与 pi 一致，层级也对齐 pi：位置是 pi-moon 自己的 `~/.pi-moon/agent`（与 pi 的 `~/.pi/agent` 分开）。
优先级从高到低：

```
--agent-dir <path>    （命令行给了就用它，压过下面所有环境变量）
PI_MOON_AGENT_DIR     （有就用）
PI_CODING_AGENT_DIR   （pi 兼容回落：有就用 —— 注意此时 agent_dir 与 pi 同一个，
                       skills 兼容层不会把 ~/.pi/agent/skills 扫两遍）
USERPROFILE | HOME    →  /.pi-moon/agent
```

目录不存在时按需创建（首启自建，`mkdir -p` 语义；对齐 pi）。

三份文件，缺一份不是错误（读不动 / JSON 坏掉会进 `PiConfig.diagnostics`，
CLI 打到 stderr）：

### `models.json`

```json
{
  "providers": {
    "demo": {
      "baseUrl": "http://gw:7863/v1",
      "api": "openai-completions",
      "apiKey": "可选（优先级最高的一档）",
      "models": [
        {
          "id": "cn:some-model",
          "name": "Some Model",
          "reasoning": true,
          "contextWindow": 1000000,
          "maxTokens": 128000,
          "thinkingLevelMap": { "off": null, "low": "low", "high": "high" },
          "cost": { "input": 0.3, "output": 1.2 },
          "compat": {
            "thinkingFormat": "deepseek",
            "maxTokensField": "max_tokens",
            "supportsReasoningEffort": true,
            "requiresReasoningContentOnAssistantMessages": true
          }
        }
      ]
    }
  }
}
```

两种旧形状也读：

- 根对象直接是 provider 表（没有 `providers` 这一层）；
- `models` 是 `{ "<id>": { ... } }` 对象 map（key 当 id）。

`baseUrl` 可以写在 provider 上，也可以写在单个模型上（后者优先）。

### `auth.json`

```json
{ "demo": { "type": "api_key", "key": "sk-..." } }
```

也接受旧形状的裸字符串 `{ "demo": "sk-..." }`。OAuth 条目（没有 `key`）目前不认。

### `settings.json`

```json
{ "defaultProvider": "demo", "defaultModel": "cn:some-model", "defaultThinkingLevel": "high" }
```

## 解析优先级

| 东西 | 顺序 |
| --- | --- |
| provider | `--provider` > `settings.defaultProvider` > 唯一一个 provider > 内置 |
| model | `--model` > `settings.defaultModel` > provider 的第一个模型 |
| api key | `--api-key` > `models.json` 的 `apiKey` > `auth.json` > `<ID>_API_KEY` 环境变量 |
| thinking | `--thinking` > `settings.defaultThinkingLevel` > `off` |

`<ID>_API_KEY` 的 id 会大写、非字母数字换成 `_`：`my-gateway` → `MY_GATEWAY_API_KEY`。

**内置 provider**（没有 `models.json` 也能用）：`openai` / `anthropic` /
`deepseek` / `openrouter` / `groq` / `mistral` / `xai` / `together` / `moonshot` /
`zhipu` / `dashscope`（别名 `qwen`）/ `ollama`。`anthropic` 指向
`https://api.anthropic.com`、走 `anthropic-messages` 协议、凭证环境变量是
`ANTHROPIC_API_KEY`；其余都是 OpenAI 兼容线格式。

显式给了 `--model` 但模型不在目录里：不报错，按 provider 的协议以默认参数发
（不知道窗口与价格就不假装知道）。`api` 不是已支持前缀的（如
`openai-responses` / `google-gemini`）会明确报错，文案列出已支持的两个协议。

## 请求体

`request.mbt` 把 state 翻译成：

```
system prompt（state.prompt.system_prompt，放在最前）
+ state.messages（user / assistant / toolResult / system）
+ tools（state.prompt.tools，parameters 从 JSON 文本解析回对象）
+ 思考参数（按 compat.thinkingFormat）
+ stream: true + stream_options.include_usage
```

几个容易踩的点：

- **工具参数是字符串**：OpenAI 线格式里 `function.arguments` 是 JSON **字符串**，
  不是对象。这里原样传我们存的 `arguments` 文本（空则 `"{}"`）。
- **reasoning_content**：`compat.requiresReasoningContentOnAssistantMessages` 为真
  （DeepSeek 一类）时，assistant 历史要把 Thinking 块拼进 `reasoning_content`，
  否则下一轮会被拒。
- **tool 消息的 `name`**：`compat.requiresToolResultName` 为真时补上。
- **空 tools**：历史里有 tool_calls / toolResult 时，即使当前没有工具，也发
  `"tools": []` —— 有些经 LiteLLM 代理的 Anthropic 要求这个字段存在。
- **max_tokens**：`--max-tokens` > 模型目录里的 `maxTokens` > 不发。字段名按
  `compat.maxTokensField`（`max_tokens` / `max_completion_tokens`）。

### 思考参数

| `compat.thinkingFormat` | 开启 | 关闭 |
| --- | --- | --- |
| `deepseek` / `zai` | `thinking: {type:"enabled"}` + 可选 `reasoning_effort` | `thinking: {type:"disabled"}` |
| `qwen` | `enable_thinking: true` + 可选 `reasoning_effort` | `enable_thinking: false` |
| `openrouter` | `reasoning: {effort: <mapped>}` | `reasoning: {effort: "none"}` |
| `together` | `reasoning: {enabled:true}` + 可选 effort | `reasoning: {enabled:false}` |
| `string-thinking` | `thinking: <mapped string>` | 不发 |
| 其它（`openai`） | `reasoning_effort: <mapped>` | `off` 有映射时才发 |

`thinkingLevelMap[level]` 显式为 `null` 表示「这一档不支持」，此时什么都不发
—— 不把「不支持」伪装成「关掉」。映射缺失时按原级别字符串发。

## anthropic-messages 协议

`core/provider/anthropic_request.mbt` / `anthropic_sse.mbt` 是 `api:
"anthropic-messages"` 的线格式实现。配置示例（多协议网关的常见形状：provider 级
OpenAI 兼容，个别模型走 anthropic）：

```json
{
  "providers": {
    "magpie": {
      "baseUrl": "http://gw:3425/v1",
      "api": "openai-completions",
      "models": [
        {
          "id": "kongming/deepseek-flash-official",
          "api": "anthropic-messages",
          "baseUrl": "http://gw:3425",
          "reasoning": true,
          "maxTokens": 128000,
          "headers": { "anthropic-beta": "…" }
        },
        {
          "id": "kongming/glm-5.3-flash",
          "api": "anthropic-messages",
          "compat": { "forceAdaptiveThinking": true }
        }
      ]
    }
  }
}
```

- **URL**：baseUrl 归一尾斜杠后，以 `/v1` 结尾 → +`/messages`，否则 →
  +`/v1/messages`（模型级 baseUrl 通常不带 `/v1`，与 pi 的 SDK 同口径）。
- **请求头**：`x-api-key` + 钉死的 `anthropic-version: 2023-06-01`（pi / SDK
  现行口径）；key 空不发认证头；**不发** `Authorization`。
- **请求体**：`{model, max_tokens, messages, system?, stream, tools?,
  thinking?, output_config?, temperature?}`。不发 `stream_options` /
  `metadata` / `tool_choice`；tools 空省略字段（openai 路径发 `[]` 是 LiteLLM
  chat/completions 的变通，这里不需要）；`max_tokens` 必填，缺省 8192。
- **消息映射**：system 独立字段（单块字符串；中途 system 消息折进 text 块数组，
  Anthropic 无中途 system 角色）；纯文本 user 用字符串 content；**并行工具结果
  合并进同一条 user 消息**（Anthropic 要求 tool_result 紧跟其 tool_use），紧随
  其后的 user 消息并入尾部 text 块；assistant 空 text 块省略、空消息整条跳过、
  连续同角色合并；`tool_use.input` / `input_schema` 是对象（参数文本解析失败
  给 `{}`）。
- **thinking 块不回传（P1）**：内核 `Content::Thinking` 不带服务端签名，而伪造
  签名恒 400。回传点收敛在 `thinking_blocks(part)` 一个函数里，signature 入内核
  后只改那一处（另立 issue）。

### thinking：自适应与预算式两套

按 `compat.forceAdaptiveThinking` 分流（模型目录没标 → 预算式）：

| 条件 | 发什么 |
| --- | --- |
| level == `off` | 不发 `thinking`（`disabled` 在 Fable / Mythos / Opus 5.5 / Sonnet 5.5 上是 400，省略即官方建议） |
| `forceAdaptiveThinking: true` | `thinking: {type:"adaptive"}` + `output_config.effort`（`thinkingLevelMap` 字符串且 ∈ low/medium/high/xhigh/max → 用之；显式 null → 不发；无映射 → 兜底表 minimal·low→low、medium→medium、其余→high） |
| 预算式（缺省） | `thinking: {type:"enabled", budget_tokens}`；预算表 minimal 1024 / low 2048 / medium 8192 / high·xhigh·max 16384（pi 同口径，`thinkingLevelMap` 不参与） |
| 预算式 + 工具循环 | 末条 assistant 带 tool_use 且无 thinking 块 → **本次不发 thinking**，并向 stderr 打一条一次性提示（LiteLLM 同款降级，官方端点不再 400） |

预算式还会动 `max_tokens`（pi 的 `adjustMaxTokensForThinking`）：`--max-tokens`
是答案预算，总帽 = 答案 + 预算再按模型帽夹紧；夹到不够时先砍预算（至少留 1024
答案），还不够就把总帽抬到 2048 —— 保住官方 `budget_tokens ≥ 1024` 且
`< max_tokens` 的硬约束。`temperature` 与 thinking 互斥，只在本次不发 thinking
时才带上。

### 流事件

`message_start` / `content_block_start` / `content_block_delta`（text_delta /
input_json_delta / thinking_delta）/ `content_block_stop` / `message_delta` /
`message_stop` / `ping` / `error`。解码只看 data JSON 的 `type`（不依赖
`event:` 行，兼容省略 event 行的网关）；`redacted_thinking` / `server_tool_use` /
`signature_delta` 忽略（signature 无处放）。`stop_reason` 映射：`end_turn` /
`stop_sequence` / `pause_turn` → `stop`；`max_tokens` → `length`；`tool_use` →
`toolUse`；`refusal` / `model_context_window_exceeded` → 不可重试的 Model 错误
（后者的文案带 "prompt is too long"，会触发压缩）。

### usage

两种协议形态统一解析到同一套分口径字段，与网关台账（magpie
`usage.jsonl`）一一对应：

| pi-moon 字段 | openai-completions 上游字段 | anthropic-messages 上游字段 | 台账字段 | 计价 |
| --- | --- | --- | --- | --- |
| `input_tokens` | `max(0, prompt_tokens − cached − cache_write)`（`prompt_tokens` **含**缓存，要减） | `input_tokens`（**不含**缓存，直接取） | `in` | `cost.input` |
| `cache_read_tokens` | `prompt_tokens_details.cached_tokens` → `prompt_cache_hit_tokens`（DeepSeek）→ 顶层 `cached_tokens`（Kimi），按优先级取第一个**存在**的键（显式 0 也算存在） | `cache_read_input_tokens` | `cache_read` | `cost.cacheRead`（缺键 = input 全价） |
| `cache_creation_tokens` | `prompt_tokens_details.cache_write_tokens` | `cache_creation_input_tokens` | `cache_write` | `cost.cacheWrite`（缺键 = input 全价；显式 0 = 免费） |
| `output_tokens` | `completion_tokens`（**含** reasoning） | `output_tokens`（**含** thinking） | `out` | `cost.output` |
| `reasoning_tokens` | `completion_tokens_details.reasoning_tokens` → 顶层 `reasoning_tokens` | `output_tokens_details.thinking_tokens` | `reasoning` | ⊂ output，不单独计价 |
| `total_tokens` | input + cache_read + cache_creation + output | 同左 | — | 上下文占用（压缩阈值用），不展示 |

openai 侧唯一解析实现在 `parse_usage`（独立 `choices:[]` usage 帧与搭在收尾
chunk 上的 usage 同一份代码）；anthropic 侧 `message_start` / `message_delta`
共用 `anthropic_usage`。usage 分两拍时按字段**非零替换**（两拍是快照不是两次
调用）；跨调用相加发生在会话累计（`session_usage`），不在流内。

成本公式（与 pi 的 `calculateCost` 同形）：
`(input×cost.input + cacheRead×cost.cacheRead + cacheWrite×cost.cacheWrite +
output×cost.output) / 1e6`。`models.json` 的 `cost.cacheRead` /
`cost.cacheWrite` 键缺失时按 `cost.input` 全价计（宁可多报不少报；显式 0 =
免费）。

#### 末行展示与对账

`-p` 跑完后 stderr 末行是两行：行 1 = 会话累计（前缀
`[provider/model] <stop>  步=N  tokens:` 与修前逐字节一致；`in` 不含缓存；
`(+N cache)` 仅缓存命中非零时出现），行 2 缩进，是「本次 / 末步」明细：

```text
[p/m] 模型说完了  步=2  tokens: 7451 in (+7296 cache) / 156 out  cost: 0.0014145
  本次 7451 in (+7296 cache) / 156 out（思考 132） · 末步 104 in (+7296 cache) / 23 out
```

与台账对账（`node scripts/reconcile-usage.mjs --model <provider/model> --
<pi-moon 参数…>`）：任一窗口内 `Σ 台账.in == 行1 in`、`Σ cache_read ==
(+N cache)`、`Σ out == 行1 out`、`Σ reasoning == 思考`、`Σ cache_write ==
cache写`、台账行数 == 本进程 LLM 调用次数，逐字段误差为 0。台账没有 cost
字段，成本只能按价目表验算。

口径注意：台账的 `in` 不含缓存；修前版本的会话文件里 `input_tokens` 含缓存
且无缓存分栏 —— 恢复旧文件后累计的 `in` 仍是旧口径，与台账不可比（新文件
才是分口径）。

### 错误信封

非 2xx 文案 `"http <code>: <error.type>: <error.message>"`（截 400 字）；magpie
一类信封没有 `type` 就只带 message；非 JSON 体原文截断（与 openai 同）。
**`error.message` 必须原样进文案**：上下文超长靠 "prompt is too long" 触发压缩。
`error.type` 细化可重试口径：`overloaded_error` / `rate_limit_error` 无论码都按
Network 重试。

本地起一个假上游做冒烟：`node scripts/mock-anthropic-messages.mjs --port 18471`
（支持 `--split` 分片 / `--ping` / `--crlf` / `--no-stop` / `--status 529`，
请求体记录到 `--log` 文件）。

## 流

```
@http.post_stream
  → write(body) + end_request_guarded()：等响应头（TTFT）与中断轮询并跑，
    且受空闲上限约束 —— 网关收下请求不回头（上游排队/挂起）不再无限等（#62）
  → 非 2xx：读 body → LlmFailed(kind 由状态码分类)
  → 逐行 read_line_guarded：读行（受无进度空闲上限约束）与
    中断轮询（每 100ms 查 should_abort）并跑，谁先完成谁赢
      → parse_sse_line：content / reasoning / usage / finish / done
      → 额外解析 delta.tool_calls（本地解析把它归进 Ignore）
      → 额外解析搭在 finish chunk 上的 usage（本地实现只认空 choices 的 usage）
      → DeltaContent / DeltaReasoning：先交给 ProviderHooks（写终端），
        再 dispatch LlmDelta / LlmThinking（当场归约）
  → 流没有任何 content / 工具 / finish 就结束：按截断处理，LlmFailed(Network)
  → 正常结束：LlmDone(assistant part)
```

工具调用分片按 `index` 拼：第一片带 `id` + `name`，后面的片只带 `arguments`
增量；拼完的 `arguments` 是 JSON 文本，直接进 `ToolCall`。

**空闲是「无模型事件」语义**（#62）：`idle_timeout_ms` 卡的不是「多久没收到
一行」，而是「多久没有模型事件」。SSE 注释（`: ping` 这类 keepalive）、空行、
非 data 行、空载荷与无 choices 载荷也无非零 usage 的空包 chunk 都**不算**事件，
不会续命 —— 网关在上游死后靠这类字节保活时，idle 照常到点（修前「每读到
一行就重置 idle」，回合循环无限挂起）。真实增量（文本 / 思考增量 —— 含
`reasoning` / `reasoning_text` 这类字段，进度判定 fail-open、未知新字段也算 /
usage / finish / tool_calls / role 片）照常续命，长生成跑多久都不受限；真被
持续增量拖长又想要硬顶时，用 `--max-call-time <秒>（可小数）`（0 = 不限，
默认；**按每次尝试计**，重试后重新起算，受 `max_llm_attempts` 约束不会死
循环，但硬顶过低时每次尝试都会被同样的方式挥掉）。流中
`data: {"error":{…}}` 立即转失败，不等 idle 到点。中断不走这些闸，见
`read_line_guarded` 的并行轮询（`core/provider/effect.mbt`）。

进度判定与工具分片 / usage 记账共用一次载荷解析（`ApplyOutcome`，
`core/provider/sse.mbt`）。

## 错误分类

| 来源 | kind | 可重试 |
| --- | --- | --- |
| 守卫到点（TTFT / 流上空闲 / 总时长） | `Timeout` | ✓ |
| 连接 / TLS / 流中断 | `Network` | ✓ |
| HTTP 429 / 5xx（含 anthropic 529） | `Network` | ✓ |
| HTTP 408 | `Timeout` | ✓ |
| HTTP 401 / 403 / 402 | `Auth` | ✗ |
| HTTP 404 / 400 / 413 / 422 | `Model` | ✗ |
| anthropic 信封 `overloaded_error` / `rate_limit_error` | `Network`（无论码） | ✓ |
| 流中 `data: {"error":{…}}`（openai 形态） | `classify_upstream_error`：Timeout 或 Network | ✓（立即收工，不等 idle） |
| 流中 `error` 事件（anthropic） | 按类型映射，见 anthropic 错误信封节 | 同左 |
| 其它 | `Unknown` | ✗ |

重试由 reducer 决定（`llm_attempts < max_llm_attempts`，默认失败后重试一次），
且重试在**同一个 step 容器**里进行。

## 命令行

```bash
pi-moon -p "用一句话说明什么是 Elm 架构"
pi-moon --list-models
pi-moon -P deepseek -m deepseek-chat --thinking low -p "..."
echo "总结这段日志" | pi-moon --no-trace
```

- **stdout 只有模型回答**（流式逐字），诊断（banner / 轨迹 / tokens）全在 stderr；
  所以 `pi-moon -p ... > answer.txt` 拿到的是干净的回答。
- `--thinking` 的级别会进请求（见上面的思考参数表）。
- `--idle-timeout <秒>`：流上多久没有任何模型事件算超时（可小数，默认 120；
  心跳 / 空包不续命）。TTFT（等响应头）与流上空闲**共用这一预算**；连接
  存活但没有模型事件的阶段超过它就判超时。
- `--max-call-time <秒>`：单次 LLM 调用总时长硬顶（可小数，0 = 不限，默认；
  **按每次尝试计**）。
- `--show-thinking` 把思考增量打到 stderr（默认不显示）。
- `--show-tool-progress` 把 shell 工具的中间输出（只取最后一行）原地刷到 stderr；
  `ToolProgress` action 本身无论开不开都会回环（见 [tools](tools.md)）。
- `-s/--session <file>` / `-c/--continue` / `-i/--interactive` / `--no-session`：
  JSONL 会话（恢复 / 最新 / 多轮 / 不落盘），见 [session](session.md)。
- `--agent-dir` 指向另一份配置（默认 `~/.pi-moon/agent`）。
- 退出码：参数 / 配置 / 网络错误为 1。

## 已验证

对着 `models.json` 里的自定义网关（`openai-completions`）实跑：

```text
$ pi-moon -p "用一句话解释什么是 Elm 架构" --thinking off --no-trace
Elm 架构是一种把界面程序拆成 Model、View、Update 三部分、以单向数据流运转的 UI 组织模式。
[workbuddy/cn:deepseek-v4.1-flash] 模型说完了  步=1  tokens: 90 in / 67 out
  本次 90 in / 67 out · 末步 90 in / 67 out
```

轨迹（stderr）：

```text
○  n6 step.start: 第 1 步 1.5s (provider=workbuddy, model=cn:deepseek-v4.1-flash)
│  │  ○  n7 llm.result: 你好 0ms
│  └─ n8 step.end: 第 1 步结束（0 个工具调用）
└─ n9 turn.end: 回合 1 结束：模型说完了 (reason=completed, steps=1)
```

## 已知边界

- **支持 `openai-completions` 与 `anthropic-messages` 两条线格式。** 其余 `api`
  （如 `openai-responses` / `google-gemini`）会明确报错而不是发一个必然失败的
  请求；#61 再加 Responses。
- **anthropic 的 thinking 块不回传（P1）。** 官方端点上预算式模型在工具循环里
  靠降级规则（不发 thinking）绕过 "must start with a thinking block" 的 400，
  该轮等于没思考；自适应模型不受影响。signature 入内核是后续 issue。
- **SSE 多行 data 不支持**（按行读的帧框架）。Anthropic 官方与常见网关都是
  单行 data；遇到拆行网关要改帧框架（openai 路径同限）。
- **工具执行已接。** 请求里带 `state.prompt.tools` 的声明；`run_tools`、工具实现
  与开关语义见 [tools](tools.md)。工具失败是**错误结果**（消息序列仍然合法），
  不掐回合。
- **OAuth 凭证不认。** `auth.json` 里只有 `key`（api_key）会被使用。
- **价格**：`models.json` 的模型没写 `cost` 时，`tokens` 照常显示，`cost` 不显示。
  缓存单价缺键按 input 全价计；显式 0 免费。不实现 `cacheWrite1h`（1 小时写入
  2× input）与阶梯价（`tiers`）。
- **不读系统代理环境变量**：`@http` 客户端不会自动用 `HTTPS_PROXY`。需要走代理时
  目前只能直连；加 `--proxy` 是后续的事。
- **网关 anthropic 路径的两拍口径可能不一致**：个别兼容网关（实测
  kongming/glm-5.3-flash，host model-info.forwe.store）的 `message_delta` 的
  `input_tokens` 是含缓存的全量 prompt，而 `message_start` 的 `input_tokens`
  是另一套计数（无缓存时也对不上）。非零替换（pi 同口径）后这类调用的
  `行1 in − Σ台账.in == Σcache_read`（台账取 delta 拍
  `billing_usage.openai_usage`，按 openai 口径 `in = prompt_tokens −
  cached_tokens`）。这是上游两拍自相矛盾，不是记账错误。另两点已知：该网关
  不下发 `thinking_tokens`（「思考」与台账 reasoning 均为 0）；命中缓存时
  `total_tokens` 会把 cache_read 算两份，压缩阈值因此偏早（修前亦然）。
- **静默但存活的阶段会被 idle 掐（设计取舍，不是 bug）**：连接活着但
  **没有模型事件**的阶段 —— 上游排队只发 `: ping` / 空包（#59 的 12 分钟
  排队正是此类）、服务端工具执行（OpenRouter web-search 的
  `: OPENROUTER PROCESSING`）、隐藏推理的模型（无思考增量、只有空 delta
  保活）—— 超过 `--idle-timeout` 即判超时走重试。这是 #62 的修法本身：
  心跳/空包不续命。重 prompt / 慢模型请调大（如 `--idle-timeout 300`）。
- **TTFT 与首个事件共用一个空闲窗口**：响应头在 100s 到、首事件在 125s 到时，
  会在 120s 处判「空闲超时」（`--idle-timeout` 默认 120）。另外空闲预算从
  **连接建立之前**起算：连接 / TLS / 写请求体的耗时也计入（守卫从请求发出
  时刻起跑）。
- **请求体写入与连接建立无上限**：守卫包的是「等响应头」与「读行」；
  `client.write(body)`（大 body + 对端不读）与 `post_stream` 的连接 / TLS
  目前没有独立上限，出错或挂起时靠上面的空闲预算兜底（错误体读取已套
  idle 上限）。
- **守卫的回归测试仅 native 后端**：mock server 用例（wbtest）只在 native
  跑；js 后端同一份守卫代码，但只有 `moon check --target js` 的编译门禁，
  没有 mock 测试入口。
- **`moon` 的一条依赖警告**：`rabbita → hackwaly/moonback@0.8.1` 已弃用。这是
  上游依赖链，来自 vendored tui 的传递依赖，不影响构建。
