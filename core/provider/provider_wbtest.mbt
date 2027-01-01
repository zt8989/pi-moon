// 配置解析、请求体、SSE 累积 —— 全部离线。
//
// 真实网关的手工验证在整环之外单独跑；测试只钉协议与优先级，
// 不碰网络、不读真实 key。

///|
fn test_config(
  models_text : String,
  auth_text : String,
  settings_text : String,
) -> PiConfig {
  let models = @json.parse(models_text) catch { _ => Json::null() }
  let auth = @json.parse(auth_text) catch { _ => Json::null() }
  let settings = @json.parse(settings_text) catch { _ => Json::null() }
  let settings_obj = match settings {
    Object(obj) => obj
    _ => Map([])
  }
  {
    providers: parse_providers(models),
    default_provider: field_string(settings_obj, "defaultProvider"),
    default_model: field_string(settings_obj, "defaultModel"),
    default_thinking_level: match
      field_string(settings_obj, "defaultThinkingLevel") {
      Some(level) => level
      None => "off"
    },
    default_tools: field_string_array(settings_obj, "defaultTools"),
    compaction: @compact.default_settings(),
    shell: { default_timeout_seconds: 300 },
    auth: parse_auth(Some(auth)),
    env: Map([]),
    agent_dir: "/tmp/pi",
    diagnostics: [],
  }
}

///|
fn expect_error(
  config : PiConfig,
  provider : String,
  model : String,
) -> ProviderError {
  try {
    let _ = config.resolve(provider~, model~)
    abort("expected resolve to fail")
  } catch {
    err => err
  }
}

///|
test "现行 models.json 形状：providers 对象 + models 数组" {
  let config = test_config(
    "{\"providers\":{\"demo\":{\"baseUrl\":\"http://gw/v1\",\"api\":\"openai-completions\",\"apiKey\":\"file-key\",\"models\":[{\"id\":\"m1\",\"name\":\"Model One\",\"reasoning\":true,\"contextWindow\":128000,\"maxTokens\":4096,\"thinkingLevelMap\":{\"off\":null,\"low\":\"low\",\"high\":\"high\"},\"cost\":{\"input\":0.3,\"output\":1.2},\"compat\":{\"thinkingFormat\":\"deepseek\",\"supportsReasoningEffort\":true}}]}}}",
    "{}", "{}",
  )
  assert_eq(config.providers.length(), 1)
  let provider = config.providers[0]
  assert_eq(provider.name, "demo")
  assert_eq(provider.base_url, "http://gw/v1")
  assert_eq(provider.api_key, Some("file-key"))
  assert_eq(provider.models.length(), 1)
  let model = provider.models[0]
  assert_eq(model.id, "m1")
  assert_eq(model.name, "Model One")
  assert_true(model.reasoning)
  assert_eq(model.context_window, 128000)
  assert_eq(model.max_tokens, Some(4096))
  assert_eq(model.cost_input, 0.3)
  assert_eq(model.cost_output, 1.2)
  assert_eq(model.compat.thinking_format, "deepseek")
  assert_eq(model.compat.max_tokens_field, "max_tokens")
  // off 显式 null：这一档不支持。
  assert_eq(model.thinking_level_map.get("off"), Some(None))
  assert_eq(model.thinking_level_map.get("low"), Some(Some("low")))
}

///|
test "旧形状：根对象是 provider 表，models 是对象 map" {
  let config = test_config(
    "{\"legacy\":{\"baseUrl\":\"http://old/v1\",\"models\":{\"m-old\":{\"reasoning\":false}}}}",
    "{}", "{}",
  )
  assert_eq(config.providers.length(), 1)
  assert_eq(config.providers[0].name, "legacy")
  assert_eq(config.providers[0].models.length(), 1)
  // 对象 map 的 key 就是 id。
  assert_eq(config.providers[0].models[0].id, "m-old")
}

///|
test "凭证优先级：显式 > models.json > auth.json > 环境变量" {
  let config = test_config(
    "{\"providers\":{\"demo\":{\"baseUrl\":\"http://gw/v1\",\"apiKey\":\"file-key\",\"models\":[{\"id\":\"m1\"}]}}}",
    "{\"demo\":{\"type\":\"api_key\",\"key\":\"auth-key\"}}", "{\"defaultProvider\":\"demo\",\"defaultModel\":\"m1\"}",
  )
  // env 里也放一份：优先级最低。
  config.env["DEMO_API_KEY"] = "env-key"
  assert_eq(config.resolve(api_key="explicit-key").api_key, "explicit-key")
  assert_eq(config.resolve().api_key, "file-key")
  // 去掉 models.json 的 key 之后落 auth.json。
  let config2 = test_config(
    "{\"providers\":{\"demo\":{\"baseUrl\":\"http://gw/v1\",\"models\":[{\"id\":\"m1\"}]}}}",
    "{\"demo\":{\"type\":\"api_key\",\"key\":\"auth-key\"}}", "{\"defaultProvider\":\"demo\",\"defaultModel\":\"m1\"}",
  )
  assert_eq(config2.resolve().api_key, "auth-key")
  // 再去掉 auth.json 之后落环境变量。
  let config3 = test_config(
    "{\"providers\":{\"demo\":{\"baseUrl\":\"http://gw/v1\",\"models\":[{\"id\":\"m1\"}]}}}",
    "{}", "{\"defaultProvider\":\"demo\",\"defaultModel\":\"m1\"}",
  )
  config3.env["DEMO_API_KEY"] = "env-key"
  assert_eq(config3.resolve().api_key, "env-key")
}

///|
test "默认值来自 settings.json；显式参数覆盖它" {
  let config = test_config(
    "{\"providers\":{\"demo\":{\"baseUrl\":\"http://gw/v1\",\"models\":[{\"id\":\"m1\"},{\"id\":\"m2\"}]}}}",
    "{}", "{\"defaultProvider\":\"demo\",\"defaultModel\":\"m2\",\"defaultThinkingLevel\":\"high\"}",
  )
  let resolved = config.resolve()
  assert_eq(resolved.provider_name, "demo")
  assert_eq(resolved.model.id, "m2")
  assert_eq(resolved.thinking_level, "high")
  let overridden = config.resolve(model="m1", thinking="low")
  assert_eq(overridden.model.id, "m1")
  assert_eq(overridden.thinking_level, "low")
}

///|
test "内置 provider：deepseek + 环境变量 key，不需要 models.json" {
  let env : Map[String, String] = Map([])
  env["DEEPSEEK_API_KEY"] = "env-key"
  let config : PiConfig = {
    providers: [],
    default_provider: None,
    default_model: None,
    default_thinking_level: "off",
    default_tools: None,
    compaction: @compact.default_settings(),
    shell: { default_timeout_seconds: 300 },
    auth: Map([]),
    env,
    agent_dir: "/tmp/pi",
    diagnostics: [],
  }
  let resolved = config.resolve(provider="deepseek", model="deepseek-chat")
  assert_eq(resolved.base_url, "https://api.deepseek.com/v1")
  assert_eq(resolved.api_key, "env-key")
  // 不在目录里的模型按 OpenAI 兼容的默认参数处理，而不是报错。
  assert_eq(resolved.model.id, "deepseek-chat")
}

///|
test "未知 provider / 非 OpenAI 线格式都给出明确错误（文案列出两个已支持协议）" {
  let config = test_config(
    "{\"providers\":{\"demo\":{\"baseUrl\":\"http://gw/v1\",\"models\":[{\"id\":\"m1\"}," +
    "{\"id\":\"m2\",\"api\":\"openai-responses\"},{\"id\":\"m3\",\"api\":\"google-gemini\"}]}}}",
    "{}", "{}",
  )
  match expect_error(config, "nope", "m1") {
    UnknownProvider(_) => ()
    other => abort("expected UnknownProvider, got " + other.to_string())
  }
  match expect_error(config, "demo", "m2") {
    UnsupportedApi(api~, ..) => assert_eq(api, "openai-responses")
    other => abort("expected UnsupportedApi, got " + other.to_string())
  }
  // 文案列出两个已支持协议。
  match expect_error(config, "demo", "m3") {
    UnsupportedApi(..) => {
      let text = expect_error(config, "demo", "m3").to_string()
      assert_true(text.contains("openai-completions"))
      assert_true(text.contains("anthropic-messages"))
    }
    other => abort("expected UnsupportedApi, got " + other.to_string())
  }
}

///|
test "环境变量名：provider id → <ID>_API_KEY" {
  assert_eq(provider_env_key("workbuddy"), "WORKBUDDY_API_KEY")
  assert_eq(provider_env_key("my-gateway"), "MY_GATEWAY_API_KEY")
}

// ─── 请求体 ───

///|
fn test_resolved(thinking_level : String) -> ResolvedProvider {
  let levels : Map[String, String?] = Map([])
  levels["off"] = None
  levels["low"] = Some("low")
  levels["high"] = Some("high")
  {
    provider_name: "demo",
    base_url: "http://gw/v1",
    api: "openai-completions",
    protocol: OpenaiCompletions,
    model: {
      id: "m1",
      name: "M1",
      api: "openai-completions",
      base_url: None,
      reasoning: true,
      context_window: 1000,
      max_tokens: Some(4096),
      thinking_level_map: levels,
      cost_input: 1.0,
      cost_output: 2.0,
      cost_cache_read: 1.0,
      cost_cache_write: 1.0,
      compat: {
        thinking_format: "deepseek",
        max_tokens_field: "max_tokens",
        supports_reasoning_effort: true,
        supports_usage_in_streaming: true,
        requires_reasoning_content: true,
        supports_developer_role: false,
        requires_tool_result_name: false,
        force_adaptive_thinking: false,
      },
      headers: Map([]),
    },
    api_key: "k",
    thinking_level,
    agent_dir: "/tmp/pi",
  }
}

///|
fn body_object(body : Json) -> Map[String, Json] {
  match body {
    Object(obj) => obj
    _ => abort("body is not an object")
  }
}

///|
fn jfield(json : Json, key : String) -> Json? {
  match json {
    Object(obj) => obj.get(key)
    _ => None
  }
}

///|
test "请求体：system 在前、工具与思考参数按 compat 发" {
  let state = @state.create_initial_state({
    system_prompt: "SYS",
    provider_name: "demo",
    model_id: "m1",
    thinking_level: "high",
    tool_names: ["read"],
    max_turns: None,
    max_llm_attempts: 2,
    llm_timeout_ms: 120000L,
    session_id: "s1",
    cwd: "/tmp",
    session_path: "",
    trace: None,
  })
  let (state, _) = @loop.reduce(
    state,
    @action.PromptInit({
      system_prompt: "SYS",
      tools: [
        {
          name: "read",
          description: "read a file",
          parameters: "{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\"}}}",
        },
      ],
    }),
    1L,
  )
  let (state, _) = @loop.reduce(
    state,
    @action.ModelInit({
      provider: "demo",
      model_id: "m1",
      thinking_level: "high",
      reasoning: true,
      capabilities: @action.no_capabilities,
      context_window: 1000,
    }),
    2L,
  )
  let (state, _) = @loop.reduce(
    state,
    @action.UserMessage({ text: "你好", content: [], }),
    3L,
  )
  let options : ChatOptions = {
    ..ChatOptions::defaults(),
    max_tokens: Some(512),
  }
  let body = body_object(
    build_request_body(test_resolved("high"), state, options, true),
  )
  assert_eq(body.get("model"), Some(Json::string("m1")))
  assert_eq(body.get("stream"), Some(Json::boolean(true)))
  // 思考：deepseek 格式 → thinking.type + reasoning_effort。
  let thinking = body_object(body.get("thinking").unwrap())
  assert_eq(thinking.get("type"), Some(Json::string("enabled")))
  assert_eq(body.get("reasoning_effort"), Some(Json::string("high")))
  assert_eq(body.get("max_tokens"), Some(Json::number(512.0)))
  let messages = match body.get("messages") {
    Some(Array(items)) => items
    _ => abort("messages missing")
  }
  // system prompt 在最前，user 在最后。
  assert_eq(jfield(messages[0], "role"), Some(Json::string("system")))
  assert_eq(jfield(messages[0], "content"), Some(Json::string("SYS")))
  assert_eq(jfield(messages[1], "role"), Some(Json::string("user")))
  let tools = match body.get("tools") {
    Some(Array(items)) => items
    _ => abort("tools missing")
  }
  assert_eq(tools.length(), 1)
  let function = jfield(tools[0], "function").unwrap()
  assert_eq(jfield(function, "name"), Some(Json::string("read")))
  // 参数被解析成对象（不是字符串）。
  assert_true(jfield(function, "parameters") is Some(Object(_)))
}

///|
test "摘要请求体：system 是摘要助手、不带工具、不发思考参数" {
  let prompt : @message.Message = @message.user_message(
    "<conversation>…</conversation>", 0L,
  )
  let body = body_object(
    build_summary_request_body(test_resolved("high"), "SUM-SYS", [prompt], 640),
  )
  assert_eq(body.get("model"), Some(Json::string("m1")))
  assert_eq(body.get("stream"), Some(Json::boolean(true)))
  assert_eq(body.get("max_tokens"), Some(Json::number(640.0)))
  // 摘要不再思考：思考参数会让摘要又贵又容易跑偏。
  assert_eq(body.get("thinking"), None)
  assert_eq(body.get("reasoning_effort"), None)
  // 没有工具历史时不发 tools 字段。
  assert_eq(body.get("tools"), None)
  let messages = match body.get("messages") {
    Some(Array(items)) => items
    _ => abort("messages missing")
  }
  assert_eq(messages.length(), 2)
  assert_eq(jfield(messages[0], "role"), Some(Json::string("system")))
  assert_eq(jfield(messages[0], "content"), Some(Json::string("SUM-SYS")))
  assert_eq(jfield(messages[1], "role"), Some(Json::string("user")))
  // 有 toolResult 的历史：网关要求 tools 字段存在（哪怕是空数组）。
  let with_tool = build_summary_request_body(
    test_resolved("off"),
    "SUM-SYS",
    [
      @message.tool_result_message(
        { id: "c1", name: "read", arguments: "{}", },
        "内容",
        false,
        0L,
      ),
    ],
    100,
  )
  match with_tool {
    Object(obj) =>
      match obj.get("tools") {
        Some(Array(items)) => assert_eq(items.length(), 0)
        _ => abort("tools missing")
      }
    _ => abort("body is not an object")
  }
}

///|
test "assistant 历史：tool_calls 与 reasoning_content" {
  let call : @message.ToolCall = {
    id: "c1",
    name: "read",
    arguments: "{\"path\":\"a\"}",
  }
  let part : @message.AssistantPart = {
    content: [
      @message.Thinking("想一想"),
      @message.Text("我读一下"),
      @message.ToolCallBlock(call),
    ],
    stop_reason: "toolUse",
    error_message: None,
    usage: None,
    timestamp: 0L,
  }
  let compat = test_resolved("high").model.compat
  let json = body_object(assistant_json(part, compat))
  assert_eq(json.get("reasoning_content"), Some(Json::string("想一想")))
  let calls = match json.get("tool_calls") {
    Some(Array(items)) => items
    _ => abort("tool_calls missing")
  }
  assert_eq(calls.length(), 1)
  assert_eq(jfield(calls[0], "id"), Some(Json::string("c1")))
  assert_eq(
    jfield(jfield(calls[0], "function").unwrap(), "arguments"),
    Some(Json::string("{\"path\":\"a\"}")),
  )
}

// ─── SSE ───

///|
test "SSE：文本 + 思考 + 工具分片 + usage + [DONE]" {
  let lines : Array[String] = [
    "data: {\"choices\":[{\"delta\":{\"reasoning_content\":\"想\"}}]}", "data: {\"choices\":[{\"delta\":{\"content\":\"你\"}}]}",
    "data: {\"choices\":[{\"delta\":{\"content\":\"好\"}}]}", "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"c1\",\"function\":{\"name\":\"read\",\"arguments\":\"{\\\"pa\"}}]}}]}",
    "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"arguments\":\"th\\\":\\\"a\\\"}\"}}]}}]}",
    "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"tool_calls\"}],\"usage\":{\"prompt_tokens\":10,\"completion_tokens\":5,\"prompt_tokens_details\":{\"cached_tokens\":4},\"completion_tokens_details\":{\"reasoning_tokens\":2}}}",
    "data: [DONE]",
  ]
  let accumulator = StreamAccumulator::new()
  let deltas : Array[StreamDelta] = []
  for line in lines {
    deltas.push(accumulator.apply_line(line).delta)
  }
  assert_eq(accumulator.text(), "你好")
  assert_eq(accumulator.thinking(), "想")
  assert_true(accumulator.done)
  assert_true(!accumulator.is_truncated())
  let part = accumulator.to_assistant_part(test_resolved("high").model)
  assert_eq(part.stop_reason, "toolUse")
  assert_eq(part.content.length(), 3)
  match part.content[2] {
    @message.ToolCallBlock(call) => {
      assert_eq(call.id, "c1")
      assert_eq(call.name, "read")
      assert_eq(call.arguments, "{\"path\":\"a\"}")
    }
    _ => abort("expected a tool call block")
  }
  match part.usage {
    Some(usage) => {
      // input = max(0, prompt 10 − cached 4) = 6；缓存单独一栏。
      assert_eq(usage.input_tokens, 6)
      assert_eq(usage.cache_read_tokens, 4)
      assert_eq(usage.cache_creation_tokens, 0)
      assert_eq(usage.output_tokens, 5)
      assert_eq(usage.total_tokens, 15)
    }
    None => abort("usage missing")
  }
  // DeepSeek 形状：reasoning_tokens 搭在 completion_tokens_details 里。
  match accumulator.usage {
    Some(usage) => assert_eq(usage.reasoning_tokens, 2)
    None => abort("usage missing")
  }
  // 增量是按出现顺序返回的（思考、你、好）。
  assert_eq(deltas.length(), 7)
  assert_eq(deltas[0], DeltaReasoning("想"))
  assert_eq(deltas[1], DeltaContent("你"))
  assert_eq(deltas[2], DeltaContent("好"))
}

///|
test "SSE：没有 finish / DONE 的空流算截断" {
  let accumulator = StreamAccumulator::new()
  let _ = accumulator.apply_line("data: {\"choices\":[{\"delta\":{}}]}")
  assert_true(accumulator.is_truncated())
}

// ─── 协议无关事件 ───

///|
test "事件：ToolStart / ToolDelta 分片累积成完整工具调用" {
  let accumulator = StreamAccumulator::new()
  // 首片：index + id + 名字（anthropic 的 content_block_start 形状）。
  let _ = accumulator.apply_event(ToolStart(2, "call_00", "bash", ""))
  // 后片：参数增量按序追加；中间来一片非空 id 只替换不追加。
  let _ = accumulator.apply_event(ToolDelta(2, None, None, "{\"comm"))
  let _ = accumulator.apply_event(ToolDelta(2, Some("call_00"), None, "and\":\"echo hello\"}"))
  let calls = accumulator.tool_calls()
  assert_true(calls.length() == 1)
  assert_eq(calls[0].id, "call_00")
  assert_eq(calls[0].name, "bash")
  assert_eq(calls[0].arguments, "{\"command\":\"echo hello\"}")
  // 稀疏 index：中间空出的槽位补空 draft，无名字的不进结果。
  let _ = accumulator.apply_event(ToolStart(4, "late", "read", ""))
  assert_true(accumulator.tool_calls().length() == 2)
}

///|
test "事件：usage 非零合并（start 记初值、delta 记终值）" {
  let accumulator = StreamAccumulator::new()
  // message_start：input / cache 有值、output 还是 0。
  let _ = accumulator.apply_event(
    Usage(TokenUsage::new(274, 0, 0, 0, 0)),
  )
  // message_delta：终值覆盖；缺失维度（这里 input 0）保留初值。
  let _ = accumulator.apply_event(Usage(TokenUsage::new(0, 0, 0, 37, 9)))
  match accumulator.usage {
    Some(usage) => {
      assert_eq(usage.input_tokens, 274)
      assert_eq(usage.output_tokens, 37)
      assert_eq(usage.reasoning_tokens, 9)
    }
    None => abort("usage missing")
  }
  // 全零的 usage 不覆盖已有值。
  let _ = accumulator.apply_event(Usage(TokenUsage::new(0, 0, 0, 0, 0)))
  match accumulator.usage {
    Some(usage) => assert_eq(usage.output_tokens, 37)
    None => abort("usage missing")
  }
}

///|
test "事件：Error 事件透传成 DeltaError" {
  let accumulator = StreamAccumulator::new()
  let delta = accumulator.apply_event(Error("stream error: overloaded_error: Overloaded", @common.Network))
  assert_eq(delta, DeltaError("stream error: overloaded_error: Overloaded", @common.Network))
  // 文本累积不受影响；openai 解码路径不产 Error。
  let _ = accumulator.apply_line("data: {\"choices\":[{\"delta\":{\"content\":\"hi\"}}]}")
  assert_eq(accumulator.text(), "hi")
}

// ─── usage 解析与计价（#77） ───

///|
/// T-P1（R4 红测试）：OpenAI 官方形态 —— usage 在独立 choices:[] 帧上、
/// finish chunk 不带 usage。修前 `apply_usage` 自己解析不含 details，独立
/// 帧经 `parse_sse_line` 走 `parse_usage`，两份实现漂移会把 reasoning 冲掉；
/// 修后两处共用同一份 `parse_usage`。
test "usage：独立 choices:[] 帧带 reasoning_tokens（R4 回归）" {
  let accumulator = StreamAccumulator::new()
  let _ = accumulator.apply_line(
    "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}]}",
  )
  let _ = accumulator.apply_line(
    "data: {\"choices\":[],\"usage\":{\"prompt_tokens\":10,\"completion_tokens\":5,\"completion_tokens_details\":{\"reasoning_tokens\":2}}}",
  )
  match accumulator.usage {
    Some(usage) => {
      assert_eq(usage.input_tokens, 10)
      assert_eq(usage.output_tokens, 5)
      // 修前为 0：两份解析漂移的产物。
      assert_eq(usage.reasoning_tokens, 2)
    }
    None => abort("usage missing")
  }
}

///|
/// T-P2：缓存分口径 + cost 四项公式（价 0.15 / 0.5 / cacheRead 0.03）。
test "usage：openai 缓存从 prompt 里减出来，cost 按 cacheRead 单价" {
  let accumulator = StreamAccumulator::new()
  let _ = accumulator.apply_line(
    "data: {\"choices\":[],\"usage\":{\"prompt_tokens\":7400,\"completion_tokens\":23,\"prompt_tokens_details\":{\"cached_tokens\":7296}}}",
  )
  let resolved = test_resolved("off")
  let model : PiModelInfo = {
    ..resolved.model,
    cost_input: 0.15,
    cost_output: 0.5,
    cost_cache_read: 0.03,
  }
  let part = accumulator.to_assistant_part(model)
  match part.usage {
    Some(usage) => {
      // input = 7400 − 7296 = 104；total = 104 + 7296 + 0 + 23 = 7423。
      assert_eq(usage.input_tokens, 104)
      assert_eq(usage.cache_read_tokens, 7296)
      assert_eq(usage.cache_creation_tokens, 0)
      assert_eq(usage.output_tokens, 23)
      assert_eq(usage.total_tokens, 7423)
      // cost = (104×0.15 + 7296×0.03 + 23×0.5) / 1e6。
      assert_eq(
        usage.cost_total,
        (104.0 * 0.15 + 7296.0 * 0.03 + 23.0 * 0.5) / 1000000.0,
      )
    }
    None => abort("usage missing")
  }
}

///|
/// T-P3：DeepSeek 形态 —— `prompt_cache_hit_tokens` 顶层键、
/// `prompt_tokens_details.cache_write_tokens` 写入栏。
test "usage：DeepSeek prompt_cache_hit_tokens + cache_write_tokens" {
  let accumulator = StreamAccumulator::new()
  let _ = accumulator.apply_line(
    "data: {\"choices\":[],\"usage\":{\"prompt_tokens\":100,\"prompt_cache_hit_tokens\":60,\"prompt_tokens_details\":{\"cache_write_tokens\":50},\"completion_tokens\":7}}",
  )
  match accumulator.usage {
    Some(usage) => {
      // input = max(0, 100 − 60 − 50) = 0（被减穿了夹到 0）。
      assert_eq(usage.input_tokens, 0)
      assert_eq(usage.cache_read_tokens, 60)
      assert_eq(usage.cache_creation_tokens, 50)
      assert_eq(usage.output_tokens, 7)
    }
    None => abort("usage missing")
  }
}

///|
/// T-P3b：优先级 —— details 里显式 0 也算「存在」，胜过顶层非零键（pi 同语义）。
test "usage：cached_tokens 显式 0 胜过顶层 prompt_cache_hit_tokens" {
  let accumulator = StreamAccumulator::new()
  let _ = accumulator.apply_line(
    "data: {\"choices\":[],\"usage\":{\"prompt_tokens\":100,\"prompt_cache_hit_tokens\":7,\"prompt_tokens_details\":{\"cached_tokens\":0},\"completion_tokens\":7}}",
  )
  match accumulator.usage {
    Some(usage) => {
      assert_eq(usage.cache_read_tokens, 0)
      // input 不减（cache_read 0）。
      assert_eq(usage.input_tokens, 100)
    }
    None => abort("usage missing")
  }
  // 无 details 时顶层键按优先级兜底。
  let fallback = StreamAccumulator::new()
  let _ = fallback.apply_line(
    "data: {\"choices\":[],\"usage\":{\"prompt_tokens\":100,\"prompt_cache_hit_tokens\":7,\"completion_tokens\":7}}",
  )
  match fallback.usage {
    Some(usage) => {
      assert_eq(usage.cache_read_tokens, 7)
      assert_eq(usage.input_tokens, 93)
    }
    None => abort("usage missing")
  }
}

///|
/// T-P7：价目缺省 —— cacheRead / cacheWrite 键缺失 = input 全价；显式 0 =
/// 免费；synthetic_model 四个价全 0。
test "价目：cacheRead/cacheWrite 缺键按全价，显式 0 免费，synthetic 全 0" {
  let config = test_config(
    "{\"providers\":{\"demo\":{\"baseUrl\":\"http://gw/v1\",\"models\":[\n      {\"id\":\"a\",\"cost\":{\"input\":0.3,\"output\":1.2}},\n      {\"id\":\"b\",\"cost\":{\"input\":0.3,\"output\":1.2,\"cacheRead\":0.03,\"cacheWrite\":0}},\n      {\"id\":\"c\",\"cost\":{\"input\":0.3,\"output\":1.2,\"cacheWrite\":0.5}}\n    ]}}}",
    "{}", "{}",
  )
  let models = config.providers[0].models
  // 缺两键：都回落 input 全价。
  assert_eq(models[0].cost_cache_read, 0.3)
  assert_eq(models[0].cost_cache_write, 0.3)
  // 显式 0 = 免费（键存在按值）。
  assert_eq(models[1].cost_cache_read, 0.03)
  assert_eq(models[1].cost_cache_write, 0.0)
  // 只写 cacheWrite：cacheRead 仍回落全价，cacheWrite 按值。
  assert_eq(models[2].cost_cache_read, 0.3)
  assert_eq(models[2].cost_cache_write, 0.5)
  // synthetic_model（目录里没有的模型）：四个价全 0 —— 不假装知道价格。
  let resolved = config.resolve(provider="demo", model="not-in-catalog")
  assert_eq(resolved.model.cost_input, 0.0)
  assert_eq(resolved.model.cost_output, 0.0)
  assert_eq(resolved.model.cost_cache_read, 0.0)
  assert_eq(resolved.model.cost_cache_write, 0.0)
}

///|
test "models.json 覆盖内置 provider 时可以省略 baseUrl" {
  let config = test_config(
    "{\"providers\":{\"deepseek\":{\"models\":[{\"id\":\"deepseek-chat\"}]}}}", "{\"deepseek\":{\"type\":\"api_key\",\"key\":\"auth-key\"}}",
    "{}",
  )
  let resolved = config.resolve()
  assert_eq(resolved.base_url, "https://api.deepseek.com/v1")
  assert_eq(resolved.api_key, "auth-key")
}

///|
/// `run_tools` 的流式接线：命令还在跑的时候就要有 `ToolProgress`，
/// 而不是等结束才一次性给结果。
async test "run_tools 把 bash 的中间输出变成 ToolProgress" {
  let base = @state.create_initial_state({
    system_prompt: "",
    provider_name: "fake",
    model_id: "fake-1",
    thinking_level: "off",
    tool_names: ["bash"],
    max_turns: None,
    max_llm_attempts: 2,
    llm_timeout_ms: 120000L,
    session_id: "s-tools",
    cwd: ".",
    session_path: "",
    trace: None,
  })
  let (state, _) = @loop.reduce(
    base,
    @action.PromptInit({
      system_prompt: "",
      tools: @tools.definitions_for(["bash"]),
    }),
    0L,
  )
  let actions : Array[@action.AgentAction] = []
  let dispatch : @runtime.Dispatch = { emit: action => actions.push(action), }
  run_tools_default(
    state,
    [
      {
        id: "call-1",
        name: "bash",
        arguments: "{\"command\":\"printf first; sleep 0.3; printf second\"}",
      },
    ],
    dispatch,
  )
  let mut started = 0
  let mut progress = 0
  let mut result_text = ""
  let mut is_error = true
  for action in actions {
    match action {
      @action.ToolStart(call) => {
        assert_eq(call.name, "bash")
        started = started + 1
      }
      @action.ToolProgress(data) => {
        assert_eq(data.tool_call_id, "call-1")
        if @message.contents_text(data.content).contains("first") {
          progress = progress + 1
        }
      }
      @action.ToolResult(result) => {
        result_text = @message.contents_text(result.content)
        is_error = result.is_error
      }
      _ => ()
    }
  }
  assert_eq(started, 1)
  assert_true(progress >= 1)
  assert_eq(is_error, false)
  assert_eq(result_text, "firstsecond")
}

///|
test "中断：半截正文保留成 aborted 消息，未完成的 toolCall 被剥掉" {
  let accumulator = StreamAccumulator::new()
  let _ = accumulator.apply_line(
    "data: {\"choices\":[{\"delta\":{\"reasoning_content\":\"想\"}}]}",
  )
  let _ = accumulator.apply_line(
    "data: {\"choices\":[{\"delta\":{\"content\":\"半句\"}}]}",
  )
  let _ = accumulator.apply_line(
    "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"c1\",\"function\":{\"name\":\"read\",\"arguments\":\"{\\\"pa\"}}]}}]}",
  )
  let part = aborted_part(accumulator, test_resolved("high").model).unwrap()
  assert_eq(part.stop_reason, "aborted")
  assert_eq(part.content.length(), 2)
  for block in part.content {
    match block {
      @message.ToolCallBlock(_) =>
        abort("half-written tool call must not enter messages")
      _ => ()
    }
  }
}

///|
test "中断：还没有任何正文时不产出 aborted 消息" {
  let accumulator = StreamAccumulator::new()
  assert_true(aborted_part(accumulator, test_resolved("high").model) is None)
}

///|
/// 中断不再等空闲超时：读行与中断轮询并跑，provider 静默时 Esc 也在
/// ~100ms 内生效（此前要等满 idle_timeout_ms，默认 120s）。
async test "read_sse_line_or_abort 在空闲超时前返回中断" {
  // 本地 server：应答头之后就静默，一行 SSE 都不发。
  let server = @http.Server(@socket.Addr::parse("127.0.0.1:0"))
  @async.with_task_group() <| group => {
    group.spawn_bg(no_wait=true) <| async fn() {
      server.run_forever() <| ((_request, _body, conn) => {
        conn.send_response(200, "OK", extra_headers={
          "Content-Type": "text/event-stream",
        })
        // 不写正文也不 end_response：客户端挂在 read_until 上。
      })
    }
    group.add_defer(() => server.close())
    let client = @http.post_stream("http://127.0.0.1:\{server.addr.port()}")
    defer client.close()
    let _ = client.end_request()
    let started = @async.now()
    // 超时设 10s（远大于轮询周期），中断立刻立起 —— 若还是老实现，
    // 这里会挂到 10s 超时才返回。
    let outcome = read_sse_line_or_abort(client, 10000, fn() { true })
    let elapsed = @async.now() - started
    assert_true(outcome is Err(_))
    assert_true(elapsed < 5000)
  }
}

///|
/// 没有中断时行为不变：server 发一行就关，正常拿到那一行。
async test "read_sse_line_or_abort 无中断时正常读行" {
  let server = @http.Server(@socket.Addr::parse("127.0.0.1:0"))
  @async.with_task_group() <| group => {
    group.spawn_bg(no_wait=true) <| async fn() {
      server.run_forever() <| ((_request, _body, conn) => {
        conn.send_response(200, "OK", extra_headers={
          "Content-Type": "text/event-stream",
        })
        conn.write_string("data: {\"hello\":1}\n\n")
        conn.end_response()
      })
    }
    group.add_defer(() => server.close())
    let client = @http.post_stream("http://127.0.0.1:\{server.addr.port()}")
    defer client.close()
    let _ = client.end_request()
    let outcome = read_sse_line_or_abort(client, 10000, fn() { false })
    assert_true(outcome is Ok(Some(line)) && line.contains("hello"))
  }
}

///|

///|
/// R8-m2：等响应头也在中断检查点内。server 收下请求但不回头（客户端挂在
/// end_request 上，等价于 TTFT 阶段的网关），中断立刻立起 —— 修前这里要
/// 干等 server 回头，压缩中点「新会话」要等完整 TTFT。
async test "end_request_or_abort 在响应头前返回中断" {
  let server = @http.Server(@socket.Addr::parse("127.0.0.1:0"))
  @async.with_task_group() <| group => {
    group.spawn_bg(no_wait=true) <| async fn() {
      server.run_forever() <| ((_request, _body, _conn) => {
        // 不 send_response：客户端挂在等响应头上。
        return
      })
    }
    group.add_defer(() => server.close())
    let client = @http.post_stream("http://127.0.0.1:\{server.addr.port()}")
    defer client.close()
    client.write("{}")
    let started = @async.now()
    let outcome = end_request_or_abort(client, fn() { true })
    let elapsed = @async.now() - started
    assert_true(outcome is Err(_))
    assert_true(elapsed < 5000)
  }
}

///|
/// 没有中断时行为不变：server 正常回头，拿到响应。
async test "end_request_or_abort 无中断时拿到响应头" {
  let server = @http.Server(@socket.Addr::parse("127.0.0.1:0"))
  @async.with_task_group() <| group => {
    group.spawn_bg(no_wait=true) <| async fn() {
      server.run_forever() <| ((_request, _body, conn) => {
        conn.send_response(200, "OK", extra_headers={
          "Content-Type": "text/event-stream",
        })
        conn.end_response()
      })
    }
    group.add_defer(() => server.close())
    let client = @http.post_stream("http://127.0.0.1:\{server.addr.port()}")
    defer client.close()
    client.write("{}")
    let outcome = end_request_or_abort(client, fn() { false })
    assert_true(outcome is Ok(response) && response.code == 200)
  }
}

///|

// ─── 外部工具（扩展注册的工具）────────────────────────────────────────────────

///|
/// 外部工具的路由：名字归扩展就交给它跑，内置工具照旧走 `@tools.execute`；
/// 两个事件（start / end）对所有工具都发。
async test "外部工具：按名字路由，事件两头都发，内置工具不受影响" {
  let base = @state.create_initial_state({
    system_prompt: "",
    provider_name: "fake",
    model_id: "fake-1",
    thinking_level: "off",
    tool_names: ["ext_echo"],
    max_turns: None,
    max_llm_attempts: 2,
    llm_timeout_ms: 120000L,
    session_id: "s-ext",
    cwd: ".",
    session_path: "",
    trace: None,
  })
  let (state, _) = @loop.reduce(
    base,
    @action.PromptInit({
      system_prompt: "",
      tools: [
        {
          name: "ext_echo",
          description: "扩展的工具",
          parameters: "{\"type\":\"object\",\"properties\":{}}",
        },
        @tools.builtin_tool_definition("read").unwrap(),
      ],
    }),
    0L,
  )
  let events : Array[String] = []
  let ran : Array[String] = []
  let external : ExternalTools = {
    owns: fn(name) { name == "ext_echo" },
    run: async fn(call) {
      ran.push(call.name)
      {
        content: [@message.Text("扩展收到：" + call.arguments)],
        is_error: false,
      }
    },
    emit: async fn(event, payload) {
      events.push(event + " " + payload)
    },
  }
  let actions : Array[@action.AgentAction] = []
  let dispatch : @runtime.Dispatch = { emit: action => actions.push(action), }
  run_tools_with_hooks(
    state,
    [
      { id: "e1", name: "ext_echo", arguments: "{\"text\":\"hi\"}", },
      { id: "r1", name: "read", arguments: "{\"path\":\"missing-file\"}", },
    ],
    dispatch,
    noop_hooks(),
    external~,
  )
  assert_eq(ran, ["ext_echo"])
  assert_eq(events.length(), 4)
  assert_true(events[0].has_prefix("tool_execution_start"))
  assert_true(events[0].contains("\"toolCallId\":\"e1\""))
  assert_true(events[1].has_prefix("tool_execution_end"))
  assert_true(events[1].contains("扩展收到"))
  // 内置工具也发事件（pi 的口径），但执行仍走内置实现。
  assert_true(events[2].has_prefix("tool_execution_start"))
  assert_true(events[2].contains("\"toolCallId\":\"r1\""))
  assert_true(events[3].has_prefix("tool_execution_end"))
  let results : Array[String] = []
  for action in actions {
    match action {
      @action.ToolResult(result) =>
        results.push(@message.contents_text(result.content))
      _ => ()
    }
  }
  assert_eq(results.length(), 2)
  assert_eq(results[0], "扩展收到：{\"text\":\"hi\"}")
  assert_true(results[1].contains("missing-file"))
}

///|
test "resolve_agent_dir：默认 ~/.pi-moon/agent；PI_MOON_AGENT_DIR > PI_CODING_AGENT_DIR" {
  let base : Map[String, String] = Map([
    ("HOME", "/home/u"),
    ("USERPROFILE", "/home/u"),
  ])
  // 默认对齐 pi 的层级：~/.pi-moon/agent（#70）。
  assert_eq(resolve_agent_dir(base), "/home/u/.pi-moon/agent")
  // PI_CODING_AGENT_DIR 兼容保留。
  let pi_dir : Map[String, String] = Map([
    ("HOME", "/home/u"),
    ("PI_CODING_AGENT_DIR", "/old/pi"),
  ])
  assert_eq(resolve_agent_dir(pi_dir), "/old/pi")
  // pi-moon 自己的键优先于 pi 兼容键。
  let both : Map[String, String] = Map([
    ("HOME", "/home/u"),
    ("PI_MOON_AGENT_DIR", "/new/moon"),
    ("PI_CODING_AGENT_DIR", "/old/pi"),
  ])
  assert_eq(resolve_agent_dir(both), "/new/moon")
  // 空串视为未设置。
  let empty_moon : Map[String, String] = Map([
    ("HOME", "/home/u"),
    ("PI_MOON_AGENT_DIR", ""),
    ("PI_CODING_AGENT_DIR", "/old/pi"),
  ])
  assert_eq(resolve_agent_dir(empty_moon), "/old/pi")
}

///|
async test "默认目录语义等价：无环境变量时读 <HOME>/.pi-moon/agent/models.json（#70）" {
  // fixture 代替真目录：把 HOME 指进 _build，用 resolve_agent_dir 的默认分支
  // 推出目录，再验证 load_pi_config 确实读的是 <fixture>/.pi-moon/agent 下的
  // models.json（PI_MOON_AGENT_DIR / PI_CODING_AGENT_DIR 均不设）。
  let home = "_build/config-test/default-home"
  let env : Map[String, String] = Map([
    ("HOME", home),
    ("USERPROFILE", home),
  ])
  let dir = resolve_agent_dir(env)
  assert_eq(dir, home + "/.pi-moon/agent")
  @sys.mkdir_p(dir) catch {
    err => abort(err.to_string())
  }
  @sys.write_text(
    dir + "/models.json",
    "{\"providers\":{\"def-prov\":{\"baseUrl\":\"http://gw:1/v1\",\"models\":[{\"id\":\"def-model\",\"name\":\"Def\"}]}}}",
    append=false,
  ) catch {
    err => abort(err.to_string())
  }
  let config = load_pi_config(agent_dir=dir)
  assert_eq(config.providers.length(), 1)
  assert_eq(config.providers[0].name, "def-prov")
  assert_eq(config.providers[0].models[0].id, "def-model")
  @fs.remove(dir + "/models.json") catch {
    _ => ()
  }
}

///|
test "URL：openai 尾斜杠容忍；anthropic /v1 归一四例" {
  // openai：现逻辑字节不变。
  assert_eq(
    Protocol::url(OpenaiCompletions, "http://gw/v1"),
    "http://gw/v1/chat/completions",
  )
  assert_eq(
    Protocol::url(OpenaiCompletions, "http://gw/v1/"),
    "http://gw/v1/chat/completions",
  )
  // anthropic：无 /v1 → 拼 /v1/messages；有 /v1 → 只拼 /messages；尾斜杠归一。
  assert_eq(
    Protocol::url(AnthropicMessages, "http://h"),
    "http://h/v1/messages",
  )
  assert_eq(
    Protocol::url(AnthropicMessages, "http://h/"),
    "http://h/v1/messages",
  )
  assert_eq(
    Protocol::url(AnthropicMessages, "http://h/v1"),
    "http://h/v1/messages",
  )
  assert_eq(
    Protocol::url(AnthropicMessages, "http://h/v1/"),
    "http://h/v1/messages",
  )
}

///|
test "headers：anthropic 用 x-api-key + anthropic-version；openai 用 Bearer" {
  // anthropic：x-api-key + 钉死的版本头；不发 Authorization。
  let headers = request_headers(AnthropicMessages, "k-anthropic", Map([]))
  assert_eq(headers.get("x-api-key"), Some("k-anthropic"))
  assert_eq(headers.get("anthropic-version"), Some("2023-06-01"))
  assert_eq(headers.get("Authorization"), None)
  assert_eq(headers.get("Content-Type"), Some("application/json"))
  assert_eq(headers.get("Accept"), Some("text/event-stream"))
  // 空 key：认证头不发（与 openai 同口径）。
  let no_key = request_headers(AnthropicMessages, "", Map([]))
  assert_eq(no_key.get("x-api-key"), None)
  assert_eq(no_key.get("anthropic-version"), Some("2023-06-01"))
  // openai：Authorization: Bearer；不发 x-api-key / 版本头（字节不变）。
  let openai = request_headers(OpenaiCompletions, "k-openai", Map([]))
  assert_eq(openai.get("Authorization"), Some("Bearer k-openai"))
  assert_eq(openai.get("x-api-key"), None)
  assert_eq(openai.get("anthropic-version"), None)
  let openai_no_key = request_headers(OpenaiCompletions, "", Map([]))
  assert_eq(openai_no_key.get("Authorization"), None)
}

///|
async test "load_pi_config：无目录首启自建；缺 settings 回默认；自己的 settings 生效" {
  let dir = "_build/config-test/home"
  // 清掉上次可能留下的 settings。
  @fs.remove(dir + "/settings.json") catch {
    _ => ()
  }
  let config = load_pi_config(agent_dir=dir)
  // 首启自建：目录被创建。
  assert_true(@sys.exists(dir) catch { _ => false })
  // 缺 settings.json → 默认值（不是错误）。
  assert_true(config.default_provider is None)
  assert_true(config.default_tools is None)
  assert_true(config.diagnostics.is_empty())
  // 自己目录里的 settings.json 生效。
  @sys.write_text(
    dir + "/settings.json",
    "{\"defaultProvider\":\"prov-x\",\"defaultTools\":[\"bash\"]}",
    append=false,
  ) catch {
    err => abort(err.to_string())
  }
  let config2 = load_pi_config(agent_dir=dir)
  assert_eq(config2.default_provider, Some("prov-x"))
  assert_eq(config2.default_tools, Some(["bash"]))
  assert_true(config2.diagnostics.is_empty())
  @fs.remove(dir + "/settings.json") catch {
    _ => ()
  }
}

// ─── #62：传输层早期取消后回合循环无限挂起 ───────────────────────────────
//
// 复现路径：网关的上游调用死了（magpie 记 499），但对客户端的 SSE 连接
// 靠 keepalive 字节保活（`: ping` 注释 / 空行 / 空包 chunk）。修前「每读到
// 一行就重置 idle」——心跳行也算行，idle 永不触发，回合循环无限等。
// 修后只有「模型事件」续命，另有 `--max-call-time` 总时长硬顶兜底。

///|
///|
/// 进度判定（`ApplyOutcome.progress`）的分类表（#62 / 评审 M1）。
///
/// 不算进度：心跳注释、空行、非 data 行、空载荷、无 choices 载荷也无非零
/// usage 的空包 JSON、null/空串/空数组/空对象字段、畸形 JSON。
/// 算进度：文本增量、role 片、`reasoning` / `reasoning_text` 这类 OpenRouter
/// 口径思考字段与其它未知非空字段（fail-open）、tool_calls 分片、非零
/// usage、finish、[DONE]。
test "apply_line 进度表：心跳/空行/空包不算进度，真实事件算" {
  let acc = StreamAccumulator::new()
  // ── 不续命 ──
  assert_false(acc.apply_line(": ping").progress)
  assert_false(acc.apply_line("").progress)
  assert_false(acc.apply_line("event: keepalive").progress)
  assert_false(acc.apply_line("data: ").progress)
  assert_false(acc.apply_line("data: {\"choices\":[]}").progress)
  assert_false(
    acc.apply_line("data: {\"choices\":[{\"delta\":{\"content\":\"\"}}]}").progress,
  )
  assert_false(
    acc.apply_line("data: {\"choices\":[{\"delta\":{\"content\":null}}]}").progress,
  )
  assert_false(acc.apply_line("data: {\"choices\":[],\"usage\":null}").progress)
  assert_false(acc.apply_line("data: {\"choices\":[],\"usage\":{}}").progress)
  assert_false(
    acc.apply_line(
      "data: {\"choices\":[],\"usage\":{\"prompt_tokens\":0,\"completion_tokens\":0}}",
    ).progress,
  )
  assert_false(acc.apply_line("data: {bad").progress)
  // ── 续命 ──
  assert_true(
    acc.apply_line("data: {\"choices\":[{\"delta\":{\"content\":\"a\"}}]}").progress,
  )
  assert_true(
    acc.apply_line("data: {\"choices\":[{\"delta\":{\"role\":\"assistant\"}}]}").progress,
  )
  // 修前白名单不认 reasoning / reasoning_text，这类思考流会被当心跳挥掉（M1）。
  assert_true(
    acc.apply_line("data: {\"choices\":[{\"delta\":{\"reasoning\":\"x\"}}]}").progress,
  )
  assert_true(
    acc.apply_line("data: {\"choices\":[{\"delta\":{\"reasoning_text\":\"x\"}}]}").progress,
  )
  // 未知非空字段 fail-open：新型事件宁可续命，也别误杀合法慢流。
  assert_true(
    acc.apply_line("data: {\"choices\":[{\"delta\":{\"foo\":1}}]}").progress,
  )
  assert_true(
    acc.apply_line(
      "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"c1\",\"function\":{\"name\":\"bash\",\"arguments\":\"{\\\"c\\\"\"}}]}}]}",
    ).progress,
  )
  assert_true(
    acc.apply_line(
      "data: {\"choices\":[],\"usage\":{\"prompt_tokens\":1,\"completion_tokens\":2}}",
    ).progress,
  )
  // usage 搭在带 choices 的 chunk 上（DeepSeek / 网关形态）也算。
  assert_true(
    acc.apply_line(
      "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}],\"usage\":{\"prompt_tokens\":3,\"completion_tokens\":4}}",
    ).progress,
  )
  assert_true(
    acc.apply_line(
      "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}]}",
    ).progress,
  )
  assert_true(acc.apply_line("data: [DONE]").progress)
  // ── 流中 error（评审 m8）──
  // 不算进度，但会被提取出来让读行循环立即收工。
  let outcome = acc.apply_line("data: {\"error\":{\"message\":\"rate limited\"}}")
  assert_false(outcome.progress)
  assert_true(outcome.upstream_error is Some(_))
  // error:null 是正常 chunk 的可选字段，不算错误。
  assert_true(
    acc.apply_line("data: {\"choices\":[{\"delta\":{}}],\"error\":null}").upstream_error is None,
  )
  // tool_calls 非空数组但 id/name/arguments 全空：不是进度（N3，与
  // apply_tool_deltas 的 touched 同口径；非空分片的续命已在上面的用例）。
  assert_false(
    acc.apply_line(
      "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"\",\"function\":{\"name\":\"\",\"arguments\":\"\"}}]}}]}",
    ).progress,
  )
}

///|
/// N1：流中 error 的定性只允许 Timeout / Network —— 上游透传文案里的
/// abort / model / api key 字样不得判成 Aborted / Model / Auth（那会让
/// 可重试错误变成不可重试，Aborted 还会被当成用户主动中止展示）。
test "classify_upstream_error 只产出 Timeout 或 Network" {
  assert_true(
    classify_upstream_error("Upstream request aborted") == @common.Network,
  )
  assert_true(
    classify_upstream_error("Model is overloaded, try later") == @common.Network,
  )
  assert_true(classify_upstream_error("invalid api key") == @common.Network)
  assert_true(
    classify_upstream_error("HTTP 401 unauthorized") == @common.Network,
  )
  assert_true(classify_upstream_error("request timed out") == @common.Timeout)
  assert_true(classify_upstream_error("上游超时") == @common.Timeout)
}

///|
/// #62 的根因复现（守卫单元层）：每 100ms 一条心跳注释、永不 [DONE]、
/// 永不关连接。修前：每行都重置 idle → 永不超时；修后：心跳不续命，
/// idle 照常到点。
async test "read_line_guarded 心跳注释不续命，idle 照常到点" {
  let server = @http.Server(@socket.Addr::parse("127.0.0.1:0"))
  let done : @ref.Ref[Bool] = @ref.Ref(false)
  @async.with_task_group() <| group => {
    group.spawn_bg(no_wait=true) <| async fn() {
      server.run_forever(allow_failure=true) <| ((_request, _body, conn) => {
        conn.send_response(200, "OK", extra_headers={
          "Content-Type": "text/event-stream",
        })
        conn.write_string(
          "data: {\"choices\":[{\"delta\":{\"content\":\"first\"}}]}\n\n",
        )
        conn.flush()
        // 永远的心跳：客户端收工后 write 会失败，allow_failure 吞掉；
        // done 翻真是正常出口。
        while !done.val {
          @async.sleep(50)
          conn.write_string(": ping\n\n")
          conn.flush()
        }
        conn.end_response()
      })
    }
    group.add_defer(() => server.close())
    let client = @http.post_stream("http://127.0.0.1:\{server.addr.port()}")
    let _ = client.end_request()
    let clock : CallClock = {
      started_at: @async.now(),
      idle_ms: 600,
      total_ms: 0,
    }
    let acc = StreamAccumulator::new()
    let deadline : @ref.Ref[Int64] = @ref.Ref(clock.initial_progress_deadline())
    let started = @async.now()
    let outcome : @ref.Ref[LineOutcome] = @ref.Ref(GotLine(""))
    let lines : @ref.Ref[Int] = @ref.Ref(0)
    // M3：外层硬超时 —— 守卫一旦回归（心跳又续命），这里 8s 收不了工就
    // 必然红，而不是把整个测试进程挂死。
    let finished = try {
      @async.with_timeout(8000, async fn() {
        for ;; {
          let result = read_line_guarded(
            client,
            clock,
            deadline.val,
            fn() { false },
          )
          outcome.val = result
          match result {
            GotLine(line) => {
              lines.val = lines.val + 1
              let digested = acc.apply_line(line)
              if digested.progress {
                deadline.val = @async.now() + clock.idle_ms.to_int64()
              }
            }
            _ => break
          }
        }
      })
      true
    } catch {
      _ => false
    }
    let elapsed = @async.now() - started
    done.val = true
    client.close()
    // 心跳行被消费（首行 delta + 若干 ping），但进度只认模型事件：
    // 600ms 无模型事件 → idle 到点，而不是永远等下去。
    assert_true(finished)
    assert_true(outcome.val is GuardIdleTimeout)
    assert_true(lines.val >= 2)
    assert_true(elapsed < 1500)
  }
}

///|
/// 真实增量持续到达时 idle 被正当续命；总时长硬顶（--max-call-time）兜住
/// 「合法却永不收尾」的流。
async test "read_line_guarded 总时长硬顶：真实增量续命 idle 也会被掐" {
  let server = @http.Server(@socket.Addr::parse("127.0.0.1:0"))
  let done : @ref.Ref[Bool] = @ref.Ref(false)
  @async.with_task_group() <| group => {
    group.spawn_bg(no_wait=true) <| async fn() {
      server.run_forever(allow_failure=true) <| ((_request, _body, conn) => {
        conn.send_response(200, "OK", extra_headers={
          "Content-Type": "text/event-stream",
        })
        let mut n = 0
        while !done.val {
          n = n + 1
          conn.write_string(
            "data: {\"choices\":[{\"delta\":{\"content\":\"b\{n} \"}}]}\n\n",
          )
          conn.flush()
          @async.sleep(100)
        }
        conn.end_response()
      })
    }
    group.add_defer(() => server.close())
    let client = @http.post_stream("http://127.0.0.1:\{server.addr.port()}")
    let _ = client.end_request()
    // idle 10s（永远赶不上：每 100ms 就有真实增量），总时长 600ms。
    let clock : CallClock = {
      started_at: @async.now(),
      idle_ms: 10000,
      total_ms: 600,
    }
    let acc = StreamAccumulator::new()
    let deadline : @ref.Ref[Int64] = @ref.Ref(clock.initial_progress_deadline())
    let started = @async.now()
    let outcome : @ref.Ref[LineOutcome] = @ref.Ref(GotLine(""))
    let lines : @ref.Ref[Int] = @ref.Ref(0)
    // M3：外层硬超时，同上。
    let finished = try {
      @async.with_timeout(8000, async fn() {
        for ;; {
          let result = read_line_guarded(
            client,
            clock,
            deadline.val,
            fn() { false },
          )
          outcome.val = result
          match result {
            GotLine(line) => {
              lines.val = lines.val + 1
              let digested = acc.apply_line(line)
              if digested.progress {
                deadline.val = @async.now() + clock.idle_ms.to_int64()
              }
            }
            _ => break
          }
        }
      })
      true
    } catch {
      _ => false
    }
    let elapsed = @async.now() - started
    done.val = true
    client.close()
    assert_true(finished)
    assert_true(outcome.val is GuardTotalTimeout)
    assert_true(elapsed < 1500)
    assert_true(lines.val >= 3)
  }
}

///|
/// 中途断流（EOF，无 [DONE] 无 finish）：一个字节都没收到时按网络错误
/// 重试，报错带 provider/model 上下文。
async test "stream_completion EOF 断流按网络错误收工，报错带上下文" {
  let server = @http.Server(@socket.Addr::parse("127.0.0.1:0"))
  @async.with_task_group() <| group => {
    group.spawn_bg(no_wait=true) <| async fn() {
      server.run_forever() <| ((_request, _body, conn) => {
        conn.send_response(200, "OK", extra_headers={
          "Content-Type": "text/event-stream",
        })
        // 什么都不发，直接收尾：客户端读到 EOF，什么都没攒下。
        conn.end_response()
      })
    }
    group.add_defer(() => server.close())
    let config = test_config(
      "{\"providers\":{\"demo\":{\"baseUrl\":\"http://127.0.0.1:\{server.addr.port()}\",\"api\":\"openai-completions\",\"models\":[{\"id\":\"m1\"}]}}}",
      "{}",
      "{}",
    )
    let resolved = config.resolve(provider="demo", model="m1")
    let state = stream_test_state()
    let actions : Array[@action.AgentAction] = []
    let dispatch : @runtime.Dispatch = { emit: action => actions.push(action), }
    let options : ChatOptions = {
      ..ChatOptions::defaults(),
      idle_timeout_ms: 3000,
    }
    stream_completion(resolved, state, options, noop_hooks(), dispatch)
    let failure = last_llm_failure(actions)
    // 空流按「截断」处理：kind=Network（可重试），文案带 provider/model。
    assert_true(failure is Some(_))
    let (kind, _, error) = failure.unwrap()
    assert_true(kind == @common.Network)
    assert_true(error.contains("demo/m1"))
    assert_true(error.contains("stream ended before finish/[DONE]"))
  }
}

///|
/// #62 的端到端复现：网关上游死后靠心跳保活（每 50ms 一条 `: ping`），
/// idle 设 600ms。修前：回合循环无限挂起；修后：秒级报 timeout 走重试，
/// 报错带 provider/model/耗时/调参提示。
async test "stream_completion 心跳保活不再无限挂起（#62）" {
  let server = @http.Server(@socket.Addr::parse("127.0.0.1:0"))
  let done : @ref.Ref[Bool] = @ref.Ref(false)
  @async.with_task_group() <| group => {
    group.spawn_bg(no_wait=true) <| async fn() {
      server.run_forever(allow_failure=true) <| ((_request, _body, conn) => {
        conn.send_response(200, "OK", extra_headers={
          "Content-Type": "text/event-stream",
        })
        conn.write_string(
          "data: {\"choices\":[{\"delta\":{\"content\":\"first \"}}]}\n\n",
        )
        conn.flush()
        while !done.val {
          @async.sleep(50)
          conn.write_string(": ping\n\n")
          conn.flush()
        }
        conn.end_response()
      })
    }
    group.add_defer(() => server.close())
    let config = test_config(
      "{\"providers\":{\"demo\":{\"baseUrl\":\"http://127.0.0.1:\{server.addr.port()}\",\"api\":\"openai-completions\",\"models\":[{\"id\":\"m1\"}]}}}",
      "{}",
      "{}",
    )
    let resolved = config.resolve(provider="demo", model="m1")
    let state = stream_test_state()
    let actions : Array[@action.AgentAction] = []
    let dispatch : @runtime.Dispatch = { emit: action => actions.push(action), }
    let options : ChatOptions = {
      ..ChatOptions::defaults(),
      idle_timeout_ms: 600,
    }
    let started = @async.now()
    // M3：外层硬超时 —— 守卫一旦回归（心跳又续命 / TTFT 又无限等），
    // 8s 收不了工就必然红，而不是把整个测试进程挂死。
    let finished = try {
      @async.with_timeout(8000, async fn() {
        stream_completion(resolved, state, options, noop_hooks(), dispatch)
      })
      true
    } catch {
      _ => false
    }
    let elapsed = @async.now() - started
    done.val = true
    // 秒级收工，绝不无限等。
    assert_true(finished)
    assert_true(elapsed < 1500)
    let failure = last_llm_failure(actions)
    assert_true(failure is Some(_))
    let (kind, cause, error) = failure.unwrap()
    assert_true(kind == @common.Timeout)
    assert_true(cause == Some(@common.CauseTimeout))
    assert_true(error.contains("demo/m1"))
    // #59 字段锁定：尝试序号、已等耗时、秒单位（B1：600ms → "0.6s"）。
    assert_true(error.contains("第 1/2 次尝试"))
    assert_true(error.contains("已等"))
    assert_true(error.contains("空闲超时：0.6s"))
    assert_true(error.contains("--idle-timeout"))
    // 半截正文照常进过环（首个 delta 送达了）。
    let mut got_delta = false
    for action in actions {
      match action {
        @action.LlmDelta(_) => got_delta = true
        _ => ()
      }
    }
    assert_true(got_delta)
  }
}

///|
/// 正常路径零行为变化：完整流（首字 + finish + [DONE]）照常 LlmDone。
async test "stream_completion 正常流照常完成（真实增量续命，完整流照常 LlmDone）" {
  let server = @http.Server(@socket.Addr::parse("127.0.0.1:0"))
  @async.with_task_group() <| group => {
    group.spawn_bg(no_wait=true) <| async fn() {
      server.run_forever() <| ((_request, _body, conn) => {
        conn.send_response(200, "OK", extra_headers={
          "Content-Type": "text/event-stream",
        })
        conn.write_string(
          "data: {\"choices\":[{\"delta\":{\"content\":\"你好\"}}]}\n\n",
        )
        conn.write_string(
          "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n",
        )
        conn.write_string("data: [DONE]\n\n")
        conn.end_response()
      })
    }
    group.add_defer(() => server.close())
    let config = test_config(
      "{\"providers\":{\"demo\":{\"baseUrl\":\"http://127.0.0.1:\{server.addr.port()}\",\"api\":\"openai-completions\",\"models\":[{\"id\":\"m1\"}]}}}",
      "{}",
      "{}",
    )
    let resolved = config.resolve(provider="demo", model="m1")
    let state = stream_test_state()
    let actions : Array[@action.AgentAction] = []
    let dispatch : @runtime.Dispatch = { emit: action => actions.push(action), }
    let options : ChatOptions = {
      ..ChatOptions::defaults(),
      idle_timeout_ms: 3000,
    }
    stream_completion(resolved, state, options, noop_hooks(), dispatch)
    let failure = last_llm_failure(actions)
    assert_true(failure is None)
    let mut done_text = ""
    for action in actions {
      match action {
        @action.LlmDone(data) =>
          for block in data.message.content {
            match block {
              @message.Text(text) => done_text = done_text + text
              _ => ()
            }
          }
        _ => ()
      }
    }
    assert_eq(done_text, "你好")
  }
}

///|
/// TTFT 挂起（网关收下请求永不回头）：修前无限等；修后 idle 到点报
/// 「响应头超时」，kind=Timeout 可重试。
async test "stream_completion TTFT 挂起不再无限等（#62）" {
  let server = @http.Server(@socket.Addr::parse("127.0.0.1:0"))
  @async.with_task_group() <| group => {
    group.spawn_bg(no_wait=true) <| async fn() {
      server.run_forever() <| ((_request, _body, _conn) => {
        // 收下请求，不 send_response：客户端挂在等响应头上。
        return
      })
    }
    group.add_defer(() => server.close())
    let config = test_config(
      "{\"providers\":{\"demo\":{\"baseUrl\":\"http://127.0.0.1:\{server.addr.port()}\",\"api\":\"openai-completions\",\"models\":[{\"id\":\"m1\"}]}}}",
      "{}",
      "{}",
    )
    let resolved = config.resolve(provider="demo", model="m1")
    let state = stream_test_state()
    let actions : Array[@action.AgentAction] = []
    let dispatch : @runtime.Dispatch = { emit: action => actions.push(action), }
    let options : ChatOptions = {
      ..ChatOptions::defaults(),
      idle_timeout_ms: 600,
    }
    let started = @async.now()
    // M3：外层硬超时（TTFT 守卫一旦回归成裸 end_request 就会无限等）。
    let finished = try {
      @async.with_timeout(8000, async fn() {
        stream_completion(resolved, state, options, noop_hooks(), dispatch)
      })
      true
    } catch {
      _ => false
    }
    let elapsed = @async.now() - started
    let failure = last_llm_failure(actions)
    assert_true(finished)
    assert_true(failure is Some(_))
    let (kind, cause, error) = failure.unwrap()
    assert_true(kind == @common.Timeout)
    assert_true(cause == Some(@common.CauseTimeout))
    assert_true(error.contains("响应头超时"))
    assert_true(error.contains("--idle-timeout"))
    assert_true(elapsed < 1500)
  }
}

///|
/// 真实增量持续到达 + `--max-call-time`：idle 一直被正当续命，硬顶到点收工。
async test "stream_completion 总时长硬顶收工（--max-call-time）" {
  let server = @http.Server(@socket.Addr::parse("127.0.0.1:0"))
  let done : @ref.Ref[Bool] = @ref.Ref(false)
  @async.with_task_group() <| group => {
    group.spawn_bg(no_wait=true) <| async fn() {
      server.run_forever(allow_failure=true) <| ((_request, _body, conn) => {
        conn.send_response(200, "OK", extra_headers={
          "Content-Type": "text/event-stream",
        })
        let mut n = 0
        while !done.val {
          n = n + 1
          conn.write_string(
            "data: {\"choices\":[{\"delta\":{\"content\":\"b\{n} \"}}]}\n\n",
          )
          conn.flush()
          @async.sleep(100)
        }
        conn.end_response()
      })
    }
    group.add_defer(() => server.close())
    let config = test_config(
      "{\"providers\":{\"demo\":{\"baseUrl\":\"http://127.0.0.1:\{server.addr.port()}\",\"api\":\"openai-completions\",\"models\":[{\"id\":\"m1\"}]}}}",
      "{}",
      "{}",
    )
    let resolved = config.resolve(provider="demo", model="m1")
    let state = stream_test_state()
    let actions : Array[@action.AgentAction] = []
    let dispatch : @runtime.Dispatch = { emit: action => actions.push(action), }
    let options : ChatOptions = {
      ..ChatOptions::defaults(),
      idle_timeout_ms: 5000,
      max_call_time_ms: 800,
    }
    let started = @async.now()
    // M3：外层硬超时，同上。
    let finished = try {
      @async.with_timeout(8000, async fn() {
        stream_completion(resolved, state, options, noop_hooks(), dispatch)
      })
      true
    } catch {
      _ => false
    }
    let elapsed = @async.now() - started
    done.val = true
    let failure = last_llm_failure(actions)
    assert_true(finished)
    assert_true(failure is Some(_))
    let (kind, cause, error) = failure.unwrap()
    assert_true(kind == @common.Timeout)
    assert_true(cause == Some(@common.CauseTimeout))
    assert_true(error.contains("总时长超限"))
    assert_true(error.contains("--max-call-time 0.8s 已到"))
    assert_true(error.contains("按每次尝试计"))
    assert_true(error.contains("--max-call-time"))
    assert_true(elapsed < 1500)
  }
}

///|
/// TTFT 阶段的中断（Esc 在首字前）：end_request_guarded 的中断轮询生效，
/// ~100ms 内回 aborted。
async test "stream_completion TTFT 阶段中断秒级生效" {
  let server = @http.Server(@socket.Addr::parse("127.0.0.1:0"))
  @async.with_task_group() <| group => {
    group.spawn_bg(no_wait=true) <| async fn() {
      server.run_forever() <| ((_request, _body, _conn) => { return })
    }
    group.add_defer(() => server.close())
    let config = test_config(
      "{\"providers\":{\"demo\":{\"baseUrl\":\"http://127.0.0.1:\{server.addr.port()}\",\"api\":\"openai-completions\",\"models\":[{\"id\":\"m1\"}]}}}",
      "{}",
      "{}",
    )
    let resolved = config.resolve(provider="demo", model="m1")
    let state = stream_test_state()
    let actions : Array[@action.AgentAction] = []
    let dispatch : @runtime.Dispatch = { emit: action => actions.push(action), }
    let options : ChatOptions = {
      ..ChatOptions::defaults(),
      idle_timeout_ms: 10000,
    }
    let hooks : ProviderHooks = { ..noop_hooks(), should_abort: fn() { true }, }
    let started = @async.now()
    // M3：外层硬超时（中断轮询一旦回归就要干等 idle 或永远挂死）。
    let finished = try {
      @async.with_timeout(8000, async fn() {
        stream_completion(resolved, state, options, hooks, dispatch)
      })
      true
    } catch {
      _ => false
    }
    let elapsed = @async.now() - started
    let failure = last_llm_failure(actions)
    assert_true(finished)
    assert_true(failure is Some(_))
    let (kind, cause, _) = failure.unwrap()
    assert_true(kind == @common.Aborted)
    assert_true(cause == Some(@common.CauseUser))
    assert_true(elapsed < 1500)
  }
}

///|
/// M2：压缩路径（summarization_call）与主调用同一套守卫 —— 网关上游死后
/// 靠心跳保活时，idle 照常到点，报错带 provider/model 上下文与调参提示。
async test "summarization_call 心跳保活不再无限挂起" {
  let server = @http.Server(@socket.Addr::parse("127.0.0.1:0"))
  let done : @ref.Ref[Bool] = @ref.Ref(false)
  @async.with_task_group() <| group => {
    group.spawn_bg(no_wait=true) <| async fn() {
      server.run_forever(allow_failure=true) <| ((_request, _body, conn) => {
        conn.send_response(200, "OK", extra_headers={
          "Content-Type": "text/event-stream",
        })
        conn.write_string(
          "data: {\"choices\":[{\"delta\":{\"content\":\"partial \"}}]}\n\n",
        )
        conn.flush()
        while !done.val {
          @async.sleep(50)
          conn.write_string(": ping\n\n")
          conn.flush()
        }
        conn.end_response()
      })
    }
    group.add_defer(() => server.close())
    let config = test_config(
      "{\"providers\":{\"demo\":{\"baseUrl\":\"http://127.0.0.1:\{server.addr.port()}\",\"api\":\"openai-completions\",\"models\":[{\"id\":\"m1\"}]}}}",
      "{}",
      "{}",
    )
    let resolved = config.resolve(provider="demo", model="m1")
    let options : ChatOptions = {
      ..ChatOptions::defaults(),
      idle_timeout_ms: 600,
    }
    let result : @ref.Ref[Result[SummaryResult, String]] = @ref.Ref(Err(""))
    let started = @async.now()
    // M3：外层硬超时，守卫回归时必然红而不是挂死。
    let finished = try {
      @async.with_timeout(8000, async fn() {
        result.val = summarization_call(
          resolved,
          "SYS",
          "USER",
          options,
          512,
          fn() { false },
        )
      })
      true
    } catch {
      _ => false
    }
    let elapsed = @async.now() - started
    done.val = true
    assert_true(finished)
    assert_true(elapsed < 1500)
    match result.val {
      Err(message) => {
        assert_true(message.contains("空闲超时"))
        assert_true(message.contains("demo/m1"))
        assert_true(message.contains("--idle-timeout"))
      }
      Ok(_) => abort("expected idle timeout failure")
    }
  }
}

///|
/// M2：压缩路径的 TTFT 守卫 —— 网关收下请求永不回头时报「响应头超时」。
async test "summarization_call TTFT 挂起不再无限等" {
  let server = @http.Server(@socket.Addr::parse("127.0.0.1:0"))
  @async.with_task_group() <| group => {
    group.spawn_bg(no_wait=true) <| async fn() {
      server.run_forever() <| ((_request, _body, _conn) => {
        // 收下请求，不 send_response：客户端挂在等响应头上。
        return
      })
    }
    group.add_defer(() => server.close())
    let config = test_config(
      "{\"providers\":{\"demo\":{\"baseUrl\":\"http://127.0.0.1:\{server.addr.port()}\",\"api\":\"openai-completions\",\"models\":[{\"id\":\"m1\"}]}}}",
      "{}",
      "{}",
    )
    let resolved = config.resolve(provider="demo", model="m1")
    let options : ChatOptions = {
      ..ChatOptions::defaults(),
      idle_timeout_ms: 600,
    }
    let result : @ref.Ref[Result[SummaryResult, String]] = @ref.Ref(Err(""))
    let started = @async.now()
    let finished = try {
      @async.with_timeout(8000, async fn() {
        result.val = summarization_call(
          resolved,
          "SYS",
          "USER",
          options,
          512,
          fn() { false },
        )
      })
      true
    } catch {
      _ => false
    }
    let elapsed = @async.now() - started
    assert_true(finished)
    assert_true(elapsed < 1500)
    match result.val {
      Err(message) => assert_true(message.contains("响应头超时"))
      Ok(_) => abort("expected TTFT timeout failure")
    }
  }
}

///|
/// M2：压缩路径正常流照常拿到摘要（守卫不影响健康流）。
async test "summarization_call 正常流照常拿到摘要" {
  let server = @http.Server(@socket.Addr::parse("127.0.0.1:0"))
  @async.with_task_group() <| group => {
    group.spawn_bg(no_wait=true) <| async fn() {
      server.run_forever() <| ((_request, _body, conn) => {
        conn.send_response(200, "OK", extra_headers={
          "Content-Type": "text/event-stream",
        })
        conn.write_string(
          "data: {\"choices\":[{\"delta\":{\"content\":\"摘要内容\"}}]}\n\n",
        )
        conn.write_string(
          "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n",
        )
        conn.write_string("data: [DONE]\n\n")
        conn.end_response()
      })
    }
    group.add_defer(() => server.close())
    let config = test_config(
      "{\"providers\":{\"demo\":{\"baseUrl\":\"http://127.0.0.1:\{server.addr.port()}\",\"api\":\"openai-completions\",\"models\":[{\"id\":\"m1\"}]}}}",
      "{}",
      "{}",
    )
    let resolved = config.resolve(provider="demo", model="m1")
    let options : ChatOptions = {
      ..ChatOptions::defaults(),
      idle_timeout_ms: 3000,
    }
    let result : @ref.Ref[Result[SummaryResult, String]] = @ref.Ref(Err(""))
    let finished = try {
      @async.with_timeout(8000, async fn() {
        result.val = summarization_call(
          resolved,
          "SYS",
          "USER",
          options,
          512,
          fn() { false },
        )
      })
      true
    } catch {
      _ => false
    }
    assert_true(finished)
    match result.val {
      Ok(summary) => assert_eq(summary.text, "摘要内容")
      Err(message) => abort("expected Ok, got: " + message)
    }
  }
}

///|
/// 测试公用：一个带 system prompt 的初始 state（ModelInit 指向 demo/m1）。
fn stream_test_state() -> @state.AgentState {
  let (state, _) = @loop.reduce(
    @state.create_initial_state({
      system_prompt: "",
      provider_name: "demo",
      model_id: "m1",
      thinking_level: "off",
      tool_names: [],
      max_turns: None,
      max_llm_attempts: 2,
      llm_timeout_ms: 120000L,
      session_id: "s-stream",
      cwd: ".",
      session_path: "",
      trace: None,
    }),
    @action.ModelInit({
      provider: "demo",
      model_id: "m1",
      thinking_level: "off",
      reasoning: false,
      capabilities: @action.no_capabilities,
      context_window: 1000,
    }),
    1L,
  )
  state
}

///|
/// 取最后一条 llm.failed 的 (kind, cause, error)；没有则 None。
fn last_llm_failure(
  actions : Array[@action.AgentAction],
) -> (@common.LlmErrorKind, @common.StopCause?, String)? {
  let mut found : (@common.LlmErrorKind, @common.StopCause?, String)? = None
  for action in actions {
    match action {
      @action.LlmFailed(data) => found = Some((data.kind, data.cause, data.error))
      _ => ()
    }
  }
  found
}

// ─── #68：传输层撕裂重组与「畸形数据 + 连接不关」验收 ────────────────────

///|
/// #68 验收一：抓包语义的字节序列重放。
///
/// 真实抓包（/tmp/tap-log.txt）里 HTTP 分块边界把 SSE 行撕在 JSON 值中间
/// （`:0,"function\r\n800\r\n":{"arguments":" /"}}`）；js 后端 undici 已去
/// 分块，撕裂落在 body 字节流的任意位置。这里用 @io.pipe 以「任意分段」
/// 喂入（首段 4096B 正好切在 tool_calls JSON 的 `\"in` 处，其后按 13B 碎片
/// 喂），读侧走与真实路径同一套 `read_until(\"\\n\")` + `apply_line`——
/// 断言撕裂行被正确重组、全部事件被应用。
/// 注意：本用例在 native 验证 `read_until` 的「字节累积到整行」性质
/// （wbtest 入口 native-only）；js/undici 不撕裂的结论来自 #68 的抓包
/// 实证而非本用例。
async test "撕裂字节序列重组重放：分段落在行/JSON 中间也能正确应用（#68）" {
  // 首行 4000 字符正文（头部 + 行 ≈ 4048B），第二行 tool_calls 分片会在
  // 4096 边界被切开 —— 复刻抓包的「TCP 分段尺寸跳到 4KB」。
  let big_content = string_of(4000)
  let sse =
    (
      "data: {\"choices\":[{\"delta\":{\"content\":\"" +
      big_content +
      "\"}}]}\n\n" +
      "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"call_1\",\"function\":{\"name\":\"bash\",\"arguments\":\"{\\\"command\\\":\\\"ls\\\"}\"}}]}}]}\n\n" +
      "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"tool_calls\"}]}\n\n" +
      "data: [DONE]\n\n"
    )
  // 首段 4096B（切开第二行），其余按 13B 碎片——最恶劣的分段。
  let bytes = @utf8.encode(sse)
  let segments : Array[Bytes] = []
  let mut start = 0
  segments.push(bytes[0:4096].to_owned())
  start = 4096
  while start < bytes.length() {
    let end = if start + 13 > bytes.length() {
      bytes.length()
    } else {
      start + 13
    }
    segments.push(bytes[start:end].to_owned())
    start = end
  }
  let (reader, writer) = @io.pipe()
  @async.with_task_group() <| group => {
    group.spawn_bg(async fn() {
      for segment in segments {
        writer.write(segment)
        @async.sleep(1)
      }
      writer.close()
    })
    // 读侧：与 stream_completion 同一套（read_until 累积到完整行再解析）。
    // 撕裂本身发生在 read_until 的字节累积里（首段 4096B 切在第二行 JSON
    // 的 `\"in` 处），对 apply_line 不可见 —— 这正是「字节累积到完整行再
    // 解析」要保证的性质。
    let acc = StreamAccumulator::new()
    while !acc.done {
      let line = reader.read_until("\n")
      match line {
        Some(text) => {
          let _ = acc.apply_line(text)
        }
        None => break
      }
    }
    // 撕裂确实发生：首段 4096B 只覆盖到第二行 JSON 的前缀，其余是碎片段。
    assert_true(segments.length() > 10)
    // 重组结果：正文全量、工具调用参数完整拼接、[DONE] 到位。
    assert_eq(acc.text(), big_content)
    let calls = acc.tool_calls()
    assert_true(calls.length() == 1)
    assert_true(calls[0].name == "bash")
    assert_true(calls[0].id == "call_1")
    assert_eq(calls[0].arguments, "{\"command\":\"ls\"}")
    assert_true(acc.done)
    assert_true(!acc.is_truncated())
  }
}

///|
/// #68 验收二：流中途出现畸形 data 行、socket 保持打开（还会继续送心跳
/// 注释）——修前这种组合让回合循环无限等；修后畸形行不算进度（不续命），
/// idle 截止点照常到点，秒级走报错路径。
async test "畸形数据后 socket 不关：秒级报错不挂起（#68）" {
  let server = @http.Server(@socket.Addr::parse("127.0.0.1:0"))
  let done : @ref.Ref[Bool] = @ref.Ref(false)
  @async.with_task_group() <| group => {
    group.spawn_bg(no_wait=true) <| async fn() {
      server.run_forever(allow_failure=true) <| ((_request, _body, conn) => {
        conn.send_response(200, "OK", extra_headers={
          "Content-Type": "text/event-stream",
        })
        conn.write_string(
          "data: {\"choices\":[{\"delta\":{\"content\":\"first \"}}]}\n\n",
        )
        // 畸形 JSON：解析失败归 Ignore，不算进度、不报错。
        conn.write_string("data: {broken\n\n")
        conn.flush()
        // socket 保持打开 + 心跳保活（|#62 场景叠加）。
        while !(done.val) {
          @async.sleep(50)
          conn.write_string(": ping\n\n")
          conn.flush()
        }
        conn.end_response()
      })
    }
    group.add_defer(() => server.close())
    let config = test_config(
      "{\"providers\":{\"demo\":{\"baseUrl\":\"http://127.0.0.1:\{server.addr.port()}\",\"api\":\"openai-completions\",\"models\":[{\"id\":\"m1\"}]}}}",
      "{}",
      "{}",
    )
    let resolved = config.resolve(provider="demo", model="m1")
    let state = stream_test_state()
    let actions : Array[@action.AgentAction] = []
    let dispatch : @runtime.Dispatch = { emit: action => actions.push(action), }
    let options : ChatOptions = {
      ..ChatOptions::defaults(),
      idle_timeout_ms: 600,
    }
    let started = @async.now()
    // 外层硬超时：这条路径若回归成无限等，测试必然红而不是挂死（M3 口径）。
    let finished = try {
      @async.with_timeout(8000, async fn() {
        stream_completion(resolved, state, options, noop_hooks(), dispatch)
      })
      true
    } catch {
      _ => false
    }
    let elapsed = @async.now() - started
    done.val = true
    assert_true(finished)
    assert_true(elapsed < 1500)
    let failure = last_llm_failure(actions)
    assert_true(failure is Some(_))
    let (kind, cause, error) = failure.unwrap()
    assert_true(kind == @common.Timeout)
    assert_true(cause == Some(@common.CauseTimeout))
    assert_true(error.contains("空闲超时：0.6s"))
    // 首个正常 delta 照常进过环（畸形数据不打断已收下的内容）。
    let mut got_delta = false
    for action in actions {
      match action {
        @action.LlmDelta(_) => got_delta = true
        _ => ()
      }
    }
    assert_true(got_delta)
  }
}
///|
// ─── anthropic 请求体 ───

///|
fn anthropic_resolved(
  thinking_level~ : String = "high",
  model_max~ : Int32? = Some(128000),
  force_adaptive~ : Bool = false,
  reasoning~ : Bool = true,
  level_map~ : Map[String, String?] = Map([]),
) -> ResolvedProvider {
  {
    provider_name: "anthropic-gw",
    base_url: "http://gw",
    api: "anthropic-messages",
    protocol: AnthropicMessages,
    model: {
      id: "claude-test",
      name: "Claude Test",
      api: "anthropic-messages",
      base_url: None,
      reasoning,
      context_window: 200000,
      max_tokens: model_max,
      thinking_level_map: level_map,
      cost_input: 0.0,
      cost_output: 0.0,
      cost_cache_read: 0.0,
      cost_cache_write: 0.0,
      compat: {
        thinking_format: "openai",
        max_tokens_field: "max_tokens",
        supports_reasoning_effort: true,
        supports_usage_in_streaming: true,
        requires_reasoning_content: false,
        supports_developer_role: false,
        requires_tool_result_name: false,
        force_adaptive_thinking: force_adaptive,
      },
      headers: Map([]),
    },
    api_key: "k",
    thinking_level,
    agent_dir: "/tmp/pi",
  }
}

///|
fn anthropic_state(
  system_prompt~ : String = "SYS",
  tools~ : Array[@action.PromptToolDefinition] = [],
) -> @state.AgentState {
  let base = @state.create_initial_state({
    system_prompt,
    provider_name: "anthropic-gw",
    model_id: "claude-test",
    thinking_level: "high",
    tool_names: [],
    max_turns: None,
    max_llm_attempts: 2,
    llm_timeout_ms: 120000L,
    session_id: "s-anthropic",
    cwd: "/tmp",
    session_path: "",
    trace: None,
  })
  let (state, _) = @loop.reduce(
    base,
    @action.PromptInit({ system_prompt, tools }),
    0L,
  )
  state.messages.push(@message.user_message("你好", 0L))
  state
}

///|
fn anthropic_messages(body : Map[String, Json]) -> Array[Json] {
  match body.get("messages") {
    Some(Array(items)) => items
    _ => abort("messages missing")
  }
}

///|
fn block_type(block : Json) -> String {
  match jfield(block, "type") {
    Some(String(kind)) => kind
    _ => ""
  }
}

///|
test "compat.forceAdaptiveThinking 读入；缺省 false" {
  let config = test_config(
    "{\"providers\":{\"demo\":{\"baseUrl\":\"http://gw/v1\",\"models\":[{\"id\":\"m1\",\"compat\":{\"forceAdaptiveThinking\":true}},{\"id\":\"m2\"}]}}}",
    "{}", "{}",
  )
  assert_true(config.providers[0].models[0].compat.force_adaptive_thinking)
  assert_true(!config.providers[0].models[1].compat.force_adaptive_thinking)
}

///|
test "anthropic 请求体：system 分离、max_tokens 必有、无 openai 专属字段" {
  let state = anthropic_state(tools=[])
  let body = body_object(
    build_request_body(
      anthropic_resolved(thinking_level="off"),
      state,
      ChatOptions::defaults(),
      true,
    ),
  )
  assert_eq(body.get("model"), Some(Json::string("claude-test")))
  assert_eq(body.get("stream"), Some(Json::boolean(true)))
  // system 独立字段；messages[0] 是 user。
  assert_eq(body.get("system"), Some(Json::string("SYS")))
  let messages = anthropic_messages(body)
  assert_eq(jfield(messages[0], "role"), Some(Json::string("user")))
  // max_tokens 必有（不发 thinking 时 = 模型帽）。
  assert_eq(body.get("max_tokens"), Some(Json::number(128000.0)))
  // 反例：无 stream_options / temperature / metadata / tool_choice。
  assert_true(body.get("stream_options") is None)
  assert_true(body.get("temperature") is None)
  assert_true(body.get("metadata") is None)
  assert_true(body.get("tool_choice") is None)
}

///|
test "anthropic 请求体：tools schema；非法 parameters → {}；tools 空省略字段" {
  let state = anthropic_state(
    tools=[
      {
        name: "read",
        description: "r",
        parameters: "{\"type\":\"object\",\"properties\":{}}",
      },
      { name: "bad", description: "b", parameters: "not json" },
    ],
  )
  let body = body_object(
    build_request_body(
      anthropic_resolved(thinking_level="off"),
      state,
      ChatOptions::defaults(),
      true,
    ),
  )
  let tools = match body.get("tools") {
    Some(Array(items)) => items
    _ => abort("tools missing")
  }
  assert_eq(tools.length(), 2)
  assert_eq(jfield(tools[0], "name"), Some(Json::string("read")))
  // input_schema 是对象（不是字符串）。
  assert_true(jfield(tools[0], "input_schema") is Some(Object(_)))
  // 非法 parameters 解析失败 → 空对象。
  match jfield(tools[1], "input_schema") {
    Some(Object(obj)) => assert_true(obj.length() == 0)
    _ => abort("input_schema must be an object")
  }
  // tools 空 → 无 tools 键（openai 的空数组是 LiteLLM 变通，这里不发）。
  let no_tools = body_object(
    build_request_body(
      anthropic_resolved(thinking_level="off"),
      anthropic_state(tools=[]),
      ChatOptions::defaults(),
      true,
    ),
  )
  assert_true(no_tools.get("tools") is None)
}

///|
test "anthropic 请求体：assistant 历史 text + tool_use；空块省略；thinking 不回传" {
  let state = anthropic_state(tools=[])
  state.messages.push(
    @message.AssistantMsg({
      content: [
        @message.Thinking("想一想"),
        @message.Text(""),
        @message.Text("我读一下"),
        @message.ToolCallBlock(
          { id: "c1", name: "read", arguments: "{\"path\":\"a\"}" },
        ),
      ],
      stop_reason: "toolUse",
      error_message: None,
      usage: None,
      timestamp: 0L,
    }),
  )
  let body = body_object(
    build_request_body(
      anthropic_resolved(thinking_level="off"),
      state,
      ChatOptions::defaults(),
      true,
    ),
  )
  let messages = anthropic_messages(body)
  assert_eq(messages.length(), 2)
  let content = match jfield(messages[1], "content") {
    Some(Array(items)) => items
    _ => abort("assistant content missing")
  }
  // 空 text 块省略；thinking 块不回传（P1，无签名）。
  assert_eq(content.length(), 2)
  assert_eq(block_type(content[0]), "text")
  assert_eq(block_type(content[1]), "tool_use")
  match jfield(content[1], "input") {
    Some(Object(obj)) => assert_eq(jstring(obj.get("path")), Some("a"))
    _ => abort("tool_use input missing")
  }
  // arguments 非法 / 空 → input {}；content 全空的消息整条省略。
  let state2 = anthropic_state(tools=[])
  state2.messages.push(
    @message.AssistantMsg({
      content: [
        @message.Text(""),
        @message.ToolCallBlock({ id: "c2", name: "read", arguments: "not json" }),
      ],
      stop_reason: "toolUse",
      error_message: None,
      usage: None,
      timestamp: 0L,
    }),
  )
  state2.messages.push(
    @message.AssistantMsg({
      content: [@message.Text("")],
      stop_reason: "stop",
      error_message: None,
      usage: None,
      timestamp: 0L,
    }),
  )
  let body2 = body_object(
    build_request_body(
      anthropic_resolved(thinking_level="off"),
      state2,
      ChatOptions::defaults(),
      true,
    ),
  )
  let messages2 = anthropic_messages(body2)
  assert_eq(messages2.length(), 2)
  let content2 = match jfield(messages2[1], "content") {
    Some(Array(items)) => items
    _ => abort("assistant content missing")
  }
  assert_eq(content2.length(), 1)
  assert_eq(block_type(content2[0]), "tool_use")
  match jfield(content2[0], "input") {
    Some(Object(obj)) => assert_true(obj.length() == 0)
    _ => abort("tool_use input missing")
  }
}

///|
test "anthropic 请求体：并行 tool_result 合并进一条 user；steer 并入尾部 text 块" {
  let state = anthropic_state(tools=[])
  state.messages.push(
    @message.AssistantMsg({
      content: [
        @message.ToolCallBlock({ id: "c1", name: "read", arguments: "{}" }),
        @message.ToolCallBlock({ id: "c2", name: "bash", arguments: "{}" }),
      ],
      stop_reason: "toolUse",
      error_message: None,
      usage: None,
      timestamp: 0L,
    }),
  )
  state.messages.push(
    @message.tool_result_message(
      { id: "c1", name: "read", arguments: "{}" },
      "hello",
      false,
      0L,
    ),
  )
  state.messages.push(
    @message.tool_result_message(
      { id: "c2", name: "bash", arguments: "{}" },
      "boom",
      true,
      0L,
    ),
  )
  state.messages.push(@message.user_message("继续", 0L))
  let body = body_object(
    build_request_body(
      anthropic_resolved(thinking_level="off"),
      state,
      ChatOptions::defaults(),
      true,
    ),
  )
  let messages = anthropic_messages(body)
  // user → assistant → user（tool_result 合并 + steer 并入同一条）。
  assert_eq(messages.length(), 3)
  assert_eq(jfield(messages[2], "role"), Some(Json::string("user")))
  let content = match jfield(messages[2], "content") {
    Some(Array(items)) => items
    _ => abort("user content must be a block array")
  }
  assert_eq(content.length(), 3)
  assert_eq(block_type(content[0]), "tool_result")
  assert_eq(block_type(content[1]), "tool_result")
  assert_eq(block_type(content[2]), "text")
  assert_eq(jfield(content[0], "tool_use_id"), Some(Json::string("c1")))
  assert_eq(jfield(content[0], "content"), Some(Json::string("hello")))
  assert_eq(jfield(content[0], "is_error"), Some(Json::boolean(false)))
  assert_eq(jfield(content[1], "tool_use_id"), Some(Json::string("c2")))
  assert_eq(jfield(content[1], "content"), Some(Json::string("boom")))
  assert_eq(jfield(content[1], "is_error"), Some(Json::boolean(true)))
  assert_eq(jfield(content[2], "text"), Some(Json::string("继续")))
}

///|
test "anthropic 请求体：中途 system 折进 system 数组" {
  let state = anthropic_state(tools=[])
  state.messages.push(
    @message.SystemMsg({
      role: "system",
      content: "[toolset changed]",
      sections: [],
      source: Some("tools.changed"),
      timestamp: 0L,
    }),
  )
  let body = body_object(
    build_request_body(
      anthropic_resolved(thinking_level="off"),
      state,
      ChatOptions::defaults(),
      true,
    ),
  )
  let system = match body.get("system") {
    Some(Array(items)) => items
    _ => abort("system must be a block array")
  }
  assert_eq(system.length(), 2)
  assert_eq(jfield(system[0], "text"), Some(Json::string("SYS")))
  assert_eq(jfield(system[1], "text"), Some(Json::string("[toolset changed]")))
}

///|
test "anthropic thinking 预算式：off 不发；档位表；总帽让位与夹紧" {
  // off → 无 thinking（disabled 在新模型上是 400，省略即官方建议）。
  let off = body_object(
    build_request_body(
      anthropic_resolved(thinking_level="off"),
      anthropic_state(tools=[]),
      ChatOptions::defaults(),
      true,
    ),
  )
  assert_true(off.get("thinking") is None)
  assert_eq(off.get("max_tokens"), Some(Json::number(128000.0)))
  // high 无 --max-tokens：budget 16384，总帽 = 模型帽。
  let high = body_object(
    build_request_body(
      anthropic_resolved(thinking_level="high"),
      anthropic_state(tools=[]),
      ChatOptions::defaults(),
      true,
    ),
  )
  let thinking = body_object(high.get("thinking").unwrap())
  assert_eq(thinking.get("type"), Some(Json::string("enabled")))
  assert_eq(thinking.get("budget_tokens"), Some(Json::number(16384.0)))
  assert_eq(high.get("max_tokens"), Some(Json::number(128000.0)))
  // --max-tokens 4096 是答案预算：总帽 = min(4096+16384, 128000)。
  let capped = body_object(
    build_request_body(
      anthropic_resolved(thinking_level="high"),
      anthropic_state(tools=[]),
      { ..ChatOptions::defaults(), max_tokens: Some(4096) },
      true,
    ),
  )
  assert_eq(capped.get("max_tokens"), Some(Json::number(20480.0)))
  match capped.get("thinking") {
    Some(Object(obj)) =>
      assert_eq(obj.get("budget_tokens"), Some(Json::number(16384.0)))
    _ => abort("thinking missing")
  }
  // 档位 → 预算表（thinkingLevelMap 不参与，pi 同口径）。
  let budgets : Array[(String, Double)] = [
    ("minimal", 1024.0),
    ("low", 2048.0),
    ("medium", 8192.0),
    ("high", 16384.0),
    ("max", 16384.0),
  ]
  for pair in budgets {
    let (level, expected) = pair
    let body = body_object(
      build_request_body(
        anthropic_resolved(thinking_level=level),
        anthropic_state(tools=[]),
        ChatOptions::defaults(),
        true,
      ),
    )
    match body.get("thinking") {
      Some(Object(obj)) =>
        assert_eq(obj.get("budget_tokens"), Some(Json::number(expected)))
      _ => abort("thinking missing for " + level)
    }
  }
  // 模型帽 4096 且无 --max-tokens：夹紧留 1024 答案 → budget 3072。
  let small_model = anthropic_resolved(thinking_level="high")
  let small_resolved : ResolvedProvider = {
    ..small_model,
    model: { ..small_model.model, max_tokens: Some(4096) },
  }
  let small = body_object(
    build_request_body(
      small_resolved,
      anthropic_state(tools=[]),
      ChatOptions::defaults(),
      true,
    ),
  )
  match small.get("thinking") {
    Some(Object(obj)) =>
      assert_eq(obj.get("budget_tokens"), Some(Json::number(3072.0)))
    _ => abort("thinking missing")
  }
  assert_eq(small.get("max_tokens"), Some(Json::number(4096.0)))
}

///|
test "anthropic thinking 自适应：adaptive + output_config.effort 三种来源" {
  // 映射字符串在官方档位集内 → 原样。
  let mapped = anthropic_resolved(
    level_map=Map([("high", Some("high"))]),
    force_adaptive=true,
  )
  let body = body_object(
    build_request_body(
      mapped, anthropic_state(tools=[]), ChatOptions::defaults(), true,
    ),
  )
  match body.get("thinking") {
    Some(Object(obj)) =>
      assert_eq(obj.get("type"), Some(Json::string("adaptive")))
    _ => abort("thinking missing")
  }
  match body.get("output_config") {
    Some(Object(obj)) =>
      assert_eq(obj.get("effort"), Some(Json::string("high")))
    _ => abort("output_config missing")
  }
  // 映射显式 null → 无 output_config（模型默认 effort）。
  let nulled = anthropic_resolved(
    thinking_level="high",
    level_map=Map([("high", None)]),
    force_adaptive=true,
  )
  let body2 = body_object(
    build_request_body(
      nulled, anthropic_state(tools=[]), ChatOptions::defaults(), true,
    ),
  )
  assert_true(body2.get("output_config") is None)
  assert_true(body2.get("thinking") is Some(_))
  // 无映射 → pi 兜底表：minimal→low、medium→medium、其余→high。
  let fallbacks : Array[(String, String)] = [
    ("minimal", "low"),
    ("medium", "medium"),
    ("xhigh", "high"),
  ]
  for pair in fallbacks {
    let (level, expected) = pair
    let resolved = anthropic_resolved(
      thinking_level=level,
      force_adaptive=true,
    )
    let body = body_object(
      build_request_body(
        resolved, anthropic_state(tools=[]), ChatOptions::defaults(), true,
      ),
    )
    match body.get("output_config") {
      Some(Object(obj)) =>
        assert_eq(obj.get("effort"), Some(Json::string(expected)))
      _ => abort("output_config missing for " + level)
    }
  }
}
fn string_of(n : Int) -> String {
  let builder = StringBuilder()
  for _ in 0..<n {
    builder.write_string("a")
  }
  builder.to_string()
}

///|
test "anthropic thinking：reasoning=false 任何档位不发" {
  let no_reasoning = anthropic_resolved(thinking_level="high")
  let resolved : ResolvedProvider = {
    ..no_reasoning,
    model: { ..no_reasoning.model, reasoning: false },
  }
  let body = body_object(
    build_request_body(
      resolved,
      anthropic_state(tools=[]),
      ChatOptions::defaults(),
      true,
    ),
  )
  assert_true(body.get("thinking") is None)
  assert_true(body.get("output_config") is None)
  assert_eq(body.get("max_tokens"), Some(Json::number(128000.0)))
}

///|
test "anthropic thinking 预算式降级：工具循环里不发；自适应不受影响" {
  let with_tool_use = fn() {
    let state = anthropic_state(tools=[])
    state.messages.push(
      @message.AssistantMsg({
        content: [
          @message.ToolCallBlock({ id: "c1", name: "read", arguments: "{}" }),
        ],
        stop_reason: "toolUse",
        error_message: None,
        usage: None,
        timestamp: 0L,
      }),
    )
    state
  }
  // 预算式 + 末条 assistant 带裸 tool_use → 不发 thinking，留一次性提示。
  let degraded = body_object(
    build_request_body(
      anthropic_resolved(thinking_level="high"),
      with_tool_use(),
      ChatOptions::defaults(),
      true,
    ),
  )
  assert_true(degraded.get("thinking") is None)
  assert_eq(
    take_thinking_notice(),
    "[provider] anthropic: thinking omitted in tool loop (no signed thinking block)",
  )
  // 自适应 + 同历史 → 照常发（官方：缺块只是该轮按 thinking 关处理）。
  let adaptive = body_object(
    build_request_body(
      anthropic_resolved(force_adaptive=true),
      with_tool_use(),
      ChatOptions::defaults(),
      true,
    ),
  )
  assert_true(adaptive.get("thinking") is Some(_))
  assert_true(take_thinking_notice().is_empty())
}

///|
test "anthropic max_tokens 缺省 8192；temperature 与 thinking 互斥" {
  // 模型无 maxTokens、无 --max-tokens → 缺省 8192。
  let body = body_object(
    build_request_body(
      anthropic_resolved(thinking_level="off", model_max=None),
      anthropic_state(tools=[]),
      ChatOptions::defaults(),
      true,
    ),
  )
  assert_eq(body.get("max_tokens"), Some(Json::number(8192.0)))
  // 显式 temperature 且 thinking 关 → 发。
  let with_temp = body_object(
    build_request_body(
      anthropic_resolved(thinking_level="off"),
      anthropic_state(tools=[]),
      { ..ChatOptions::defaults(), temperature: Some(0.5) },
      true,
    ),
  )
  assert_eq(with_temp.get("temperature"), Some(Json::number(0.5)))
  // 显式 temperature 但 thinking 开 → 不发（两者同请求 400）。
  let thinking_temp = body_object(
    build_request_body(
      anthropic_resolved(thinking_level="high"),
      anthropic_state(tools=[]),
      { ..ChatOptions::defaults(), temperature: Some(0.5) },
      true,
    ),
  )
  assert_true(thinking_temp.get("temperature") is None)
  assert_true(thinking_temp.get("thinking") is Some(_))
}

///|
test "anthropic 摘要请求体：system、单 user、无 thinking、max_tokens=预算" {
  let prompt : @message.Message = @message.user_message(
    "<conversation>…</conversation>", 0L,
  )
  let body = body_object(
    build_summary_request_body(
      anthropic_resolved(thinking_level="high"),
      "SUM-SYS",
      [prompt],
      640,
    ),
  )
  assert_eq(body.get("system"), Some(Json::string("SUM-SYS")))
  assert_eq(body.get("stream"), Some(Json::boolean(true)))
  assert_eq(body.get("max_tokens"), Some(Json::number(640.0)))
  assert_true(body.get("thinking") is None)
  assert_true(body.get("tools") is None)
  assert_true(body.get("temperature") is None)
  let messages = anthropic_messages(body)
  assert_eq(messages.length(), 1)
  assert_eq(jfield(messages[0], "role"), Some(Json::string("user")))
}

///|
test "anthropic-messages：模型级 api 覆盖 provider 级，resolve 带出协议" {
  let config = test_config(
    "{\"providers\":{\"magpie\":{\"baseUrl\":\"http://gw/v1\",\"api\":\"openai-completions\"," +
    "\"apiKey\":\"k\",\"models\":[{\"id\":\"kongming/m\",\"api\":\"anthropic-messages\"," +
    "\"baseUrl\":\"http://gw\",\"reasoning\":true,\"maxTokens\":128000}]}}}",
    "{}", "{}",
  )
  let resolved = config.resolve(provider="magpie", model="kongming/m")
  assert_eq(resolved.protocol, AnthropicMessages)
  assert_eq(resolved.api, "anthropic-messages")
  // 模型级 baseUrl 无 /v1（pi 的 SDK 自己拼 /v1/messages）。
  assert_eq(resolved.base_url, "http://gw")
  assert_eq(resolved.model.max_tokens, Some(128000))
}

///|
test "内置 anthropic：ANTHROPIC_API_KEY + api.anthropic.com；未知模型按 anthropic 协议发" {
  let env : Map[String, String] = Map([])
  env["ANTHROPIC_API_KEY"] = "env-key"
  let config : PiConfig = {
    providers: [],
    default_provider: None,
    default_model: None,
    default_thinking_level: "off",
    default_tools: None,
    compaction: @compact.default_settings(),
    shell: { default_timeout_seconds: 300 },
    auth: Map([]),
    env,
    agent_dir: "/tmp/pi",
    diagnostics: [],
  }
  let resolved = config.resolve(provider="anthropic", model="claude-sonnet-4-7")
  assert_eq(resolved.base_url, "https://api.anthropic.com")
  assert_eq(resolved.api_key, "env-key")
  assert_eq(resolved.protocol, AnthropicMessages)
  assert_eq(resolved.api, "anthropic-messages")
}

///|
test "--list-models：模型级 api 差异标注；内置提示含 anthropic" {
  let config = test_config(
    "{\"providers\":{\"magpie\":{\"baseUrl\":\"http://gw/v1\",\"api\":\"openai-completions\"," +
    "\"models\":[{\"id\":\"a\",\"api\":\"anthropic-messages\"},{\"id\":\"b\"}]}}}",
    "{}", "{}",
  )
  let text = config.describe_models()
  assert_true(text.contains("  api=anthropic-messages"))
  // 与 provider 相同的模型不标注（行以 (b) 收尾，无 api= 后缀）。
  assert_true(text.contains("\n  - b  (b)"))
  let empty : PiConfig = {
    providers: [],
    default_provider: None,
    default_model: None,
    default_thinking_level: "off",
    default_tools: None,
    compaction: @compact.default_settings(),
    shell: { default_timeout_seconds: 300 },
    auth: Map([]),
    env: Map([]),
    agent_dir: "/tmp/pi",
    diagnostics: [],
  }
  assert_true(empty.describe_models().contains("anthropic"))
}

///|
test "anthropic SSE：完整流回放（网关 p2 帧原文内嵌）" {
  let body =
    #|event: message_start
    #|data: {"type":"message_start","message":{"id":"a2dcac12-d40a-45d0-a612-54c1a29f9040","type":"message","role":"assistant","model":"kongming/deepseek-flash-official","content":[],"stop_reason":null,"stop_sequence":null,"usage":{"input_tokens":274,"cache_creation_input_tokens":0,"cache_read_input_tokens":0,"output_tokens":0,"service_tier":"standard"}}}
    #|
    #|
    #|event: content_block_start
    #|data: {"type":"content_block_start","index":0,"content_block":{"type":"tool_use","id":"call_00_RAy1Ka5YiBcbbObvytIF5639","name":"bash","input":{}}}
    #|
    #|
    #|event: ping
    #|data: {"type":"ping"}
    #|
    #|
    #|event: content_block_delta
    #|data: {"type":"content_block_delta","index":0,"delta":{"type":"input_json_delta","partial_json":"{\""}}
    #|
    #|
    #|event: content_block_delta
    #|data: {"type":"content_block_delta","index":0,"delta":{"type":"input_json_delta","partial_json":"command"}}
    #|
    #|
    #|event: content_block_delta
    #|data: {"type":"content_block_delta","index":0,"delta":{"type":"input_json_delta","partial_json":"\""}}
    #|
    #|
    #|event: content_block_delta
    #|data: {"type":"content_block_delta","index":0,"delta":{"type":"input_json_delta","partial_json":": \""}}
    #|
    #|
    #|event: content_block_delta
    #|data: {"type":"content_block_delta","index":0,"delta":{"type":"input_json_delta","partial_json":"echo"}}
    #|
    #|
    #|event: content_block_delta
    #|data: {"type":"content_block_delta","index":0,"delta":{"type":"input_json_delta","partial_json":" hello"}}
    #|
    #|
    #|event: content_block_delta
    #|data: {"type":"content_block_delta","index":0,"delta":{"type":"input_json_delta","partial_json":"\""}}
    #|
    #|
    #|event: content_block_delta
    #|data: {"type":"content_block_delta","index":0,"delta":{"type":"input_json_delta","partial_json":"}"}}
    #|
    #|
    #|event: content_block_stop
    #|data: {"type":"content_block_stop","index":0}
    #|
    #|
    #|event: message_delta
    #|data: {"type":"message_delta","delta":{"stop_reason":"tool_use","stop_sequence":null},"usage":{"input_tokens":274,"cache_creation_input_tokens":0,"cache_read_input_tokens":0,"output_tokens":37,"service_tier":"standard","output_tokens_details":{"thinking_tokens":0,"safety_tokens":0}}}
    #|
    #|
    #|event: message_stop
    #|data: {"type":"message_stop"}
  let accumulator = StreamAccumulator::new()
  for line in body.split("\n") {
    let _ = accumulator.apply_protocol_line(AnthropicMessages, line.to_string())
  }
  // 无 text / thinking 块；tool_use 经 input_json_delta 四片拼出。
  assert_eq(accumulator.text(), "")
  assert_eq(accumulator.thinking(), "")
  assert_true(accumulator.done)
  assert_true(!accumulator.is_truncated())
  let calls = accumulator.tool_calls()
  assert_true(calls.length() == 1)
  assert_eq(calls[0].id, "call_00_RAy1Ka5YiBcbbObvytIF5639")
  assert_eq(calls[0].name, "bash")
  assert_eq(calls[0].arguments, "{\"command\": \"echo hello\"}")
  // usage：start 记 input / cache，delta 记 output（终值覆盖）。
  match accumulator.usage {
    Some(usage) => {
      assert_eq(usage.input_tokens, 274)
      assert_eq(usage.output_tokens, 37)
    }
    None => abort("usage missing")
  }
  let part = accumulator.to_assistant_part(anthropic_resolved(thinking_level="off").model)
  assert_eq(part.stop_reason, "toolUse")
}

///|
test "anthropic SSE：ping / event 行 / 空行 / 无 event 行 / CRLF 全部容忍" {
  let accumulator = StreamAccumulator::new()
  assert_eq(accumulator.apply_protocol_line(AnthropicMessages, "event: ping").delta, DeltaNone)
  assert_eq(accumulator.apply_protocol_line(AnthropicMessages, "").delta, DeltaNone)
  assert_eq(accumulator.apply_protocol_line(AnthropicMessages, ": comment").delta, DeltaNone)
  assert_eq(
    accumulator.apply_protocol_line(AnthropicMessages, "data: {\"type\":\"ping\"}").delta,
    DeltaNone,
  )
  // 无 event: 行，只有 data:；CRLF 行尾由 trim 剥掉。
  assert_eq(
    accumulator.apply_protocol_line(
      AnthropicMessages,
      "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"你好\"}}\r",
    ).delta,
    DeltaContent("你好"),
  )
  assert_eq(accumulator.text(), "你好")
}

///|
test "anthropic SSE：error 事件 → kind 对照表，文案带 type 与 message" {
  let kinds : Array[(String, @common.LlmErrorKind)] = [
    ("overloaded_error", @common.Network),
    ("api_error", @common.Network),
    ("rate_limit_error", @common.Network),
    ("timeout_error", @common.Timeout),
    ("authentication_error", @common.Auth),
    ("permission_error", @common.Auth),
    ("invalid_request_error", @common.Model),
  ]
  for pair in kinds {
    let (error_type, kind) = pair
    let accumulator = StreamAccumulator::new()
    let line = "data: {\"type\":\"error\",\"error\":{\"type\":\"" +
      error_type +
      "\",\"message\":\"prompt is too long\"}}"
    assert_eq(
      accumulator.apply_protocol_line(AnthropicMessages, line).delta,
      DeltaError("stream error: " + error_type + ": prompt is too long", kind),
    )
  }
  // 缺 error 对象 / 缺 type：忽略。
  let accumulator = StreamAccumulator::new()
  assert_eq(
    accumulator.apply_protocol_line(AnthropicMessages, "data: {\"type\":\"error\"}").delta,
    DeltaNone,
  )
}

///|
test "anthropic SSE：redacted_thinking / server_tool_use / 未知块与 signature_delta 忽略" {
  let accumulator = StreamAccumulator::new()
  let lines : Array[String] = [
    "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"redacted_thinking\",\"data\":\"xx\"}}",
    "data: {\"type\":\"content_block_start\",\"index\":1,\"content_block\":{\"type\":\"server_tool_use\",\"id\":\"t\",\"name\":\"web_search\"}}",
    "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"signature_delta\",\"signature\":\"sig\"}}",
    "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"citations_delta\"}}",
    "data: {\"type\":\"content_block_start\",\"index\":2,\"content_block\":{\"type\":\"mystery_block\"}}",
  ]
  for line in lines {
    assert_eq(accumulator.apply_protocol_line(AnthropicMessages, line).delta, DeltaNone)
  }
  assert_true(accumulator.thinking().is_empty())
  assert_true(accumulator.tool_calls().is_empty())
  assert_true(accumulator.text().is_empty())
}

///|
test "anthropic SSE：message_delta.usage 非 null 替换、null 保留 start 初值" {
  // input 缺失 → 保留 start 的 input。
  let accumulator = StreamAccumulator::new()
  let _ = accumulator.apply_protocol_line(
    AnthropicMessages,
    "data: {\"type\":\"message_start\",\"message\":{\"usage\":{\"input_tokens\":3,\"output_tokens\":0}}}",
  )
  let _ = accumulator.apply_protocol_line(
    AnthropicMessages,
    "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":32}}",
  )
  match accumulator.usage {
    Some(usage) => {
      assert_eq(usage.input_tokens, 3)
      assert_eq(usage.output_tokens, 32)
    }
    None => abort("usage missing")
  }
  // p15 的 3→13：有值即替换。
  let replaced = StreamAccumulator::new()
  let _ = replaced.apply_protocol_line(
    AnthropicMessages,
    "data: {\"type\":\"message_start\",\"message\":{\"usage\":{\"input_tokens\":3,\"output_tokens\":0}}}",
  )
  let _ = replaced.apply_protocol_line(
    AnthropicMessages,
    "data: {\"type\":\"message_delta\",\"delta\":{},\"usage\":{\"input_tokens\":13,\"output_tokens\":32}}",
  )
  match replaced.usage {
    Some(usage) => assert_eq(usage.input_tokens, 13)
    None => abort("usage missing")
  }
}

///|
test "anthropic SSE：stop_reason 矩阵七值" {
  // Finish 事件只累积不透明 → 增量为 DeltaNone，终值看 finish_reason。
  let stops : Array[(String, String)] = [
    ("end_turn", "stop"),
    ("stop_sequence", "stop"),
    ("pause_turn", "stop"),
    ("max_tokens", "length"),
    ("tool_use", "toolUse"),
    ("something_new", "stop"),
  ]
  for pair in stops {
    let (reason, expected) = pair
    let accumulator = StreamAccumulator::new()
    let line = "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"" +
      reason +
      "\"},\"usage\":{\"output_tokens\":1}}"
    assert_eq(
      accumulator.apply_protocol_line(AnthropicMessages, line).delta,
      DeltaNone,
    )
    assert_eq(accumulator.finish_reason, Some(expected))
  }
  // refusal 的 stop_details.explanation 并入文案。
  let accumulator = StreamAccumulator::new()
  let line = "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"refusal\",\"stop_details\":{\"explanation\":\"nope\"}},\"usage\":{}}"
  assert_eq(
    accumulator.apply_protocol_line(AnthropicMessages, line).delta,
    DeltaError("model refused: nope", @common.Model),
  )
}

///|
test "anthropic SSE：截断口径与 openai 一致（有内容即不截断）" {
  // 只有 message_start → 截断（无内容无 finish 无 done）。
  let only_start = StreamAccumulator::new()
  let _ = only_start.apply_protocol_line(
    AnthropicMessages,
    "data: {\"type\":\"message_start\",\"message\":{\"usage\":{\"input_tokens\":10,\"output_tokens\":0}}}",
  )
  assert_true(only_start.is_truncated())
  // 有内容无 message_stop → 不截断、finish None（与 openai 同口径）。
  let with_text = StreamAccumulator::new()
  let _ = with_text.apply_protocol_line(
    AnthropicMessages,
    "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"半截\"}}",
  )
  assert_true(!with_text.is_truncated())
  assert_true(with_text.finish_reason is None)
  assert_true(!with_text.done)
}

///|
test "anthropic usage 映射：input 不含缓存；thinking_tokens → reasoning；cost 公式" {
  let accumulator = StreamAccumulator::new()
  let _ = accumulator.apply_protocol_line(
    AnthropicMessages,
    "data: {\"type\":\"message_start\",\"message\":{\"usage\":{\"input_tokens\":100,\"cache_creation_input_tokens\":10,\"cache_read_input_tokens\":5,\"output_tokens\":0}}}",
  )
  let _ = accumulator.apply_protocol_line(
    AnthropicMessages,
    "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"input_tokens\":100,\"cache_creation_input_tokens\":10,\"cache_read_input_tokens\":5,\"output_tokens\":50,\"output_tokens_details\":{\"thinking_tokens\":20}}}",
  )
  let costed = anthropic_resolved(thinking_level="off")
  // 价 3 / 4 / cacheRead 1.0 / cacheWrite 2.0（美元 / 百万 token）。
  let model : PiModelInfo = {
    ..costed.model,
    cost_input: 3.0,
    cost_output: 4.0,
    cost_cache_read: 1.0,
    cost_cache_write: 2.0,
  }
  let part = accumulator.to_assistant_part(model)
  match part.usage {
    Some(usage) => {
      // input 不含缓存，三栏分开。
      assert_eq(usage.input_tokens, 100)
      assert_eq(usage.cache_read_tokens, 5)
      assert_eq(usage.cache_creation_tokens, 10)
      assert_eq(usage.output_tokens, 50)
      assert_eq(usage.total_tokens, 165)
      // cost = (100×3.0 + 5×1.0 + 10×2.0 + 50×4.0) / 1e6。
      assert_eq(
        usage.cost_total,
        (100.0 * 3.0 + 5.0 * 1.0 + 10.0 * 2.0 + 50.0 * 4.0) / 1000000.0,
      )
    }
    None => abort("usage missing")
  }
  // reasoning 记录 thinking_tokens（reasoning_ratio 可用）。
  match accumulator.usage {
    Some(usage) => assert_eq(usage.reasoning_tokens, 20)
    None => abort("usage missing")
  }
}

///|
test "anthropic 中断：thinking + 半截 text 保留，未完成的 tool_use 剥掉" {
  let accumulator = StreamAccumulator::new()
  let _ = accumulator.apply_protocol_line(
    AnthropicMessages,
    "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"thinking_delta\",\"thinking\":\"想\"}}",
  )
  let _ = accumulator.apply_protocol_line(
    AnthropicMessages,
    "data: {\"type\":\"content_block_delta\",\"index\":1,\"delta\":{\"type\":\"text_delta\",\"text\":\"半句\"}}",
  )
  let _ = accumulator.apply_protocol_line(
    AnthropicMessages,
    "data: {\"type\":\"content_block_start\",\"index\":2,\"content_block\":{\"type\":\"tool_use\",\"id\":\"c1\",\"name\":\"bash\",\"input\":{}}}",
  )
  let _ = accumulator.apply_protocol_line(
    AnthropicMessages,
    "data: {\"type\":\"content_block_delta\",\"index\":2,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"{\\\"co\"}}",
  )
  let part = aborted_part(accumulator, anthropic_resolved(thinking_level="off").model).unwrap()
  assert_eq(part.stop_reason, "aborted")
  assert_eq(part.content.length(), 2)
  for block in part.content {
    match block {
      @message.ToolCallBlock(_) =>
        abort("half-written tool call must not enter messages")
      _ => ()
    }
  }
}

///|
test "anthropic 与服务端桥互测：桥帧格式喂客户端解码器" {
  // cmd/pi-moon/webpage_stream.mbt 的 bridge_frame 产 "event: …\ndata: …\n\n"；
  // 桥产出的帧喂给解码器要得到同样的内核增量（#40 方向互补）。
  let frame =
    #|event: content_block_delta
    #|data: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"桥"}}
    #|
  let accumulator = StreamAccumulator::new()
  for line in frame.split("\n") {
    let _ = accumulator.apply_protocol_line(AnthropicMessages, line.to_string())
  }
  assert_eq(accumulator.text(), "桥")
}

// ─── anthropic 端到端 / 错误（假上游）─────────────────────────────

///|
fn anthropic_frame(data : String) -> String {
  "data: " + data + "\n\n"
}

///|
/// 第 1 轮剧本：thinking + text + tool_use(bash echo hello)，stop_reason=tool_use。
async fn anthropic_turn_one(conn : @http.ServerConnection) -> Unit {
  let frames : Array[String] = [
    anthropic_frame(
      "{\"type\":\"message_start\",\"message\":{\"usage\":{\"input_tokens\":50,\"output_tokens\":0}}}",
    ),
    anthropic_frame(
      "{\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"thinking\",\"thinking\":\"\"}}",
    ),
    anthropic_frame(
      "{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"thinking_delta\",\"thinking\":\"先跑一下。\"}}",
    ),
    anthropic_frame(
      "{\"type\":\"content_block_start\",\"index\":1,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}",
    ),
    anthropic_frame(
      "{\"type\":\"content_block_delta\",\"index\":1,\"delta\":{\"type\":\"text_delta\",\"text\":\"我来执行。\"}}",
    ),
    anthropic_frame(
      "{\"type\":\"content_block_start\",\"index\":2,\"content_block\":{\"type\":\"tool_use\",\"id\":\"toolu_1\",\"name\":\"bash\",\"input\":{}}}",
    ),
    anthropic_frame(
      "{\"type\":\"content_block_delta\",\"index\":2,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"{\\\"command\\\": \\\"echo hello\\\"}\"}}",
    ),
    anthropic_frame("{\"type\":\"content_block_stop\",\"index\":2}"),
    anthropic_frame(
      "{\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"tool_use\"},\"usage\":{\"input_tokens\":50,\"output_tokens\":80}}",
    ),
    anthropic_frame("{\"type\":\"message_stop\"}"),
  ]
  for frame in frames {
    conn.write_string(frame) catch { _ => () }
  }
  conn.end_response() catch { _ => () }
}

///|
/// 第 2 轮剧本：看到 tool_result → 文本回答，end_turn。
async fn anthropic_turn_two(conn : @http.ServerConnection) -> Unit {
  let frames : Array[String] = [
    anthropic_frame(
      "{\"type\":\"message_start\",\"message\":{\"usage\":{\"input_tokens\":90,\"output_tokens\":0}}}",
    ),
    anthropic_frame(
      "{\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}",
    ),
    anthropic_frame(
      "{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"输出是 hello。\"}}",
    ),
    anthropic_frame(
      "{\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"input_tokens\":90,\"output_tokens\":12}}",
    ),
    anthropic_frame("{\"type\":\"message_stop\"}"),
  ]
  for frame in frames {
    conn.write_string(frame) catch { _ => () }
  }
  conn.end_response() catch { _ => () }
}

///|
/// bash 工具定义（与 run_tools_default 的执行实现同一份）。
fn anthropic_bash_tools() -> Array[@action.PromptToolDefinition] {
  @tools.definitions_for(["bash"])
}

///|
async test "anthropic 端到端：tool 往返两轮，第 2 轮无 thinking（预算式降级）" {
  let bodies : @ref.Ref[Array[String]] = @ref.Ref([])
  let server = @http.Server(@socket.Addr::parse("127.0.0.1:0"))
  @async.with_task_group() <| group => {
    group.spawn_bg(no_wait=true) <| async fn() {
      server.run_forever(allow_failure=true) <| ((request, body, conn) => {
        let _ = request
        let text = body.read_all().text() catch { _ => "" }
        bodies.val.push(text)
        conn.send_response(200, "OK", extra_headers={
          "Content-Type": "text/event-stream",
        })
        if text.contains("tool_result") {
          anthropic_turn_two(conn)
        } else {
          anthropic_turn_one(conn)
        }
      })
    }
    group.add_defer(() => server.close())
    let resolved = anthropic_resolved(thinking_level="high")
    let resolved : ResolvedProvider = {
      ..resolved,
      base_url: "http://127.0.0.1:\{server.addr.port()}",
    }
    let state = anthropic_state(
      tools=anthropic_bash_tools(),
      system_prompt="SYS",
    )
    let options = ChatOptions::defaults()
    // ── 第 1 轮：thinking + text + tool_use ──
    let actions : Array[@action.AgentAction] = []
    let dispatch : @runtime.Dispatch = { emit: action => actions.push(action) }
    stream_completion(resolved, state, options, noop_hooks(), dispatch)
    let mut part : @message.AssistantPart? = None
    for action in actions {
      match action {
        @action.LlmDone(data) => part = Some(data.message)
        _ => ()
      }
    }
    let part = match part {
      Some(part) => part
      None => abort("turn 1 did not produce LlmDone")
    }
    assert_eq(part.stop_reason, "toolUse")
    assert_eq(part.content.length(), 3)
    let calls = part.tool_calls()
    assert_true(calls.length() == 1)
    assert_eq(calls[0].name, "bash")
    assert_eq(calls[0].arguments, "{\"command\": \"echo hello\"}")
    // 进历史（与 reducer 同形状：assistant 消息追加）。
    state.messages.push(@message.AssistantMsg(part))
    // ── 工具执行（真 bash）→ tool_result 进历史 ──
    let tool_actions : Array[@action.AgentAction] = []
    let tool_dispatch : @runtime.Dispatch = {
      emit: action => tool_actions.push(action)
    }
    run_tools_default(state, calls, tool_dispatch)
    for action in tool_actions {
      match action {
        @action.ToolResult(result) =>
          state.messages.push(
            @message.ToolResultMsg({
              tool_call_id: result.tool_call_id,
              tool_name: result.tool_name,
              content: result.content,
              is_error: result.is_error,
              timestamp: 0L,
            }),
          )
        _ => ()
      }
    }
    // ── 第 2 轮：tool_result 已在历史，模型答「输出是 hello。」──
    let actions2 : Array[@action.AgentAction] = []
    let dispatch2 : @runtime.Dispatch = { emit: action => actions2.push(action) }
    stream_completion(resolved, state, options, noop_hooks(), dispatch2)
    let mut text2 = ""
    for action in actions2 {
      match action {
        @action.LlmDone(data) =>
          text2 = @message.contents_text(data.message.content)
        _ => ()
      }
    }
    assert_eq(text2, "输出是 hello。")
    // ── 两份请求体断言 ──
    assert_eq(bodies.val.length(), 2)
    let body1 = body_object(@json.parse(bodies.val[0]) catch { _ => abort("bad body 1") })
    assert_eq(body1.get("system"), Some(Json::string("SYS")))
    assert_eq(
      jfield(anthropic_messages(body1)[0], "role"),
      Some(Json::string("user")),
    )
    let tools = match body1.get("tools") {
      Some(Array(items)) => items
      _ => abort("tools missing")
    }
    assert_eq(jfield(tools[0], "name"), Some(Json::string("bash")))
    assert_true(jfield(tools[0], "input_schema") is Some(Object(_)))
    // 第 1 轮没有工具历史 → thinking 照发（预算式）。
    assert_true(body1.get("thinking") is Some(_))
    let body2 = body_object(@json.parse(bodies.val[1]) catch { _ => abort("bad body 2") })
    // 第 2 轮末条 user 含 tool_result(content 带 hello)。
    let messages2 = anthropic_messages(body2)
    let last = messages2[messages2.length() - 1]
    assert_eq(jfield(last, "role"), Some(Json::string("user")))
    let content2 = match jfield(last, "content") {
      Some(Array(items)) => items
      _ => abort("turn-2 tool_result content missing")
    }
    assert_eq(block_type(content2[0]), "tool_result")
    match jfield(content2[0], "content") {
      Some(String(text)) => assert_true(text.contains("hello"))
      _ => abort("tool_result content missing")
    }
    // 预算式降级：第 2 轮不发 thinking；一次性提示已被 stream_completion 取走。
    assert_true(body2.get("thinking") is None)
    assert_true(take_thinking_notice().is_empty())
  }
}

///|
async test "anthropic 端到端：自适应模型工具循环照发 thinking" {
  let bodies : @ref.Ref[Array[String]] = @ref.Ref([])
  let server = @http.Server(@socket.Addr::parse("127.0.0.1:0"))
  @async.with_task_group() <| group => {
    group.spawn_bg(no_wait=true) <| async fn() {
      server.run_forever(allow_failure=true) <| ((request, body, conn) => {
        let _ = request
        let text = body.read_all().text() catch { _ => "" }
        bodies.val.push(text)
        conn.send_response(200, "OK", extra_headers={
          "Content-Type": "text/event-stream",
        })
        if text.contains("tool_result") {
          anthropic_turn_two(conn)
        } else {
          anthropic_turn_one(conn)
        }
      })
    }
    group.add_defer(() => server.close())
    let resolved = anthropic_resolved(force_adaptive=true)
    let resolved : ResolvedProvider = {
      ..resolved,
      base_url: "http://127.0.0.1:\{server.addr.port()}",
    }
    let state = anthropic_state(tools=anthropic_bash_tools())
    let options = ChatOptions::defaults()
    let actions : Array[@action.AgentAction] = []
    let dispatch : @runtime.Dispatch = { emit: action => actions.push(action) }
    stream_completion(resolved, state, options, noop_hooks(), dispatch)
    let mut part : @message.AssistantPart? = None
    for action in actions {
      match action {
        @action.LlmDone(data) => part = Some(data.message)
        _ => ()
      }
    }
    let part = match part {
      Some(part) => part
      None => abort("turn 1 did not produce LlmDone")
    }
    state.messages.push(@message.AssistantMsg(part))
    let calls = part.tool_calls()
    let tool_actions : Array[@action.AgentAction] = []
    let tool_dispatch : @runtime.Dispatch = {
      emit: action => tool_actions.push(action)
    }
    run_tools_default(state, calls, tool_dispatch)
    for action in tool_actions {
      match action {
        @action.ToolResult(result) =>
          state.messages.push(
            @message.ToolResultMsg({
              tool_call_id: result.tool_call_id,
              tool_name: result.tool_name,
              content: result.content,
              is_error: result.is_error,
              timestamp: 0L,
            }),
          )
        _ => ()
      }
    }
    let actions2 : Array[@action.AgentAction] = []
    let dispatch2 : @runtime.Dispatch = { emit: action => actions2.push(action) }
    stream_completion(resolved, state, options, noop_hooks(), dispatch2)
    let mut text2 = ""
    for action in actions2 {
      match action {
        @action.LlmDone(data) =>
          text2 = @message.contents_text(data.message.content)
        _ => ()
      }
    }
    assert_eq(text2, "输出是 hello。")
    // 自适应：第 2 轮 thinking 照发（官方：缺块只是该轮按 thinking 关处理）。
    assert_eq(bodies.val.length(), 2)
    let body2 = body_object(@json.parse(bodies.val[1]) catch { _ => abort("bad body 2") })
    match body2.get("thinking") {
      Some(Object(obj)) =>
        assert_eq(obj.get("type"), Some(Json::string("adaptive")))
      _ => abort("adaptive thinking missing in turn 2")
    }
  }
}

///|
/// 分块跨行：一帧拆 3 次写（间隔 20ms），read_until("\n") 要拼出完整 data 行。
async test "anthropic SSE：分块跨行（@http.Server）" {
  let server = @http.Server(@socket.Addr::parse("127.0.0.1:0"))
  @async.with_task_group() <| group => {
    group.spawn_bg(no_wait=true) <| async fn() {
      server.run_forever(allow_failure=true) <| ((_request, _body, conn) => {
        conn.send_response(200, "OK", extra_headers={
          "Content-Type": "text/event-stream",
        })
        conn.write_string("data: {\"type\":\"content_block_delta\",")
        @async.sleep(20)
        conn.write_string("\"index\":0,\"delta\":{\"type\":\"text_delta\",")
        @async.sleep(20)
        conn.write_string("\"text\":\"分块\"}}\n\n")
        conn.end_response() catch { _ => () }
      })
    }
    group.add_defer(() => server.close())
    let client = @http.post_stream("http://127.0.0.1:\{server.addr.port()}")
    defer client.close()
    let _ = client.end_request()
    let line = client.read_until("\n")
    let accumulator = StreamAccumulator::new()
    let delta = accumulator.apply_protocol_line(
      AnthropicMessages,
      line.unwrap_or("").to_string(),
    ).delta
    assert_eq(delta, DeltaContent("分块"))
    // CRLF 变体同解。
    let accumulator2 = StreamAccumulator::new()
    assert_eq(
      accumulator2.apply_protocol_line(
        AnthropicMessages,
        "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"CRLF\"}}\r\n",
      ).delta,
      DeltaContent("CRLF"),
    )
  }
}

///|
/// 非 2xx 矩阵：码 + 信封 → kind 与文案（可重试口径见 reducer，协议无关）。
async test "anthropic 非 2xx：信封分类与文案" {
  // (状态码, 信封体, 期望 kind, 文案必须含)
  let cases : Array[(Int32, String, @common.LlmErrorKind, String)] = [
    (529, "{\"type\":\"error\",\"error\":{\"type\":\"overloaded_error\",\"message\":\"Overloaded\"}}", @common.Network, "http 529: overloaded_error: Overloaded"),
    (503, "{\"type\":\"error\",\"error\":{\"type\":\"api_error\",\"message\":\"boom\"}}", @common.Network, "http 503: api_error: boom"),
    (500, "{\"type\":\"error\",\"error\":{\"type\":\"api_error\",\"message\":\"boom\"}}", @common.Network, "http 500: api_error: boom"),
    (429, "{\"type\":\"error\",\"error\":{\"type\":\"rate_limit_error\",\"message\":\"slow down\"}}", @common.Network, "http 429: rate_limit_error: slow down"),
    (401, "{\"type\":\"error\",\"error\":{\"type\":\"authentication_error\",\"message\":\"bad key\"}}", @common.Auth, "http 401: authentication_error: bad key"),
    (403, "{\"type\":\"error\",\"error\":{\"type\":\"permission_error\",\"message\":\"no\"}}", @common.Auth, "http 403: permission_error: no"),
    (402, "{\"type\":\"error\",\"error\":{\"type\":\"billing_error\",\"message\":\"pay up\"}}", @common.Auth, "http 402: billing_error: pay up"),
    (404, "{\"type\":\"error\",\"error\":{\"type\":\"not_found_error\",\"message\":\"model not found\"}}", @common.Model, "http 404: not_found_error: model not found"),
    (400, "{\"type\":\"error\",\"error\":{\"type\":\"invalid_request_error\",\"message\":\"prompt is too long\"}}", @common.Model, "prompt is too long"),
    (413, "{\"type\":\"error\",\"error\":{\"type\":\"request_too_large\",\"message\":\"big\"}}", @common.Model, "http 413: request_too_large: big"),
  ]
  for case in cases {
    let (code, body, kind, fragment) = case
    let server = @http.Server(@socket.Addr::parse("127.0.0.1:0"))
    @async.with_task_group() <| group => {
      group.spawn_bg(no_wait=true) <| async fn() {
        server.run_forever(allow_failure=true) <| ((_request, _body, conn) => {
          conn.send_response(code.to_int(), "Err", extra_headers={
            "Content-Type": "application/json",
          })
          conn.write_string(body)
          conn.end_response() catch { _ => () }
        })
      }
      group.add_defer(() => server.close())
      let resolved = anthropic_resolved(thinking_level="off")
      let resolved : ResolvedProvider = {
        ..resolved,
        base_url: "http://127.0.0.1:\{server.addr.port()}",
      }
      let actions : Array[@action.AgentAction] = []
      let dispatch : @runtime.Dispatch = { emit: action => actions.push(action) }
      stream_completion(
        resolved,
        anthropic_state(tools=[]),
        ChatOptions::defaults(),
        noop_hooks(),
        dispatch,
      )
      let mut failure : @action.LlmFailedData? = None
      for action in actions {
        match action {
          @action.LlmFailed(data) => failure = Some(data)
          _ => ()
        }
      }
      let failure = match failure {
        Some(data) => data
        None => abort("expected LlmFailed for \{code}")
      }
      assert_eq(failure.kind, kind)
      assert_true(failure.error.contains(fragment))
    }
  }
  // magpie 形状（信封无 type）：只取 message。
  let server = @http.Server(@socket.Addr::parse("127.0.0.1:0"))
  @async.with_task_group() <| group => {
    group.spawn_bg(no_wait=true) <| async fn() {
      server.run_forever(allow_failure=true) <| ((_request, _body, conn) => {
        conn.send_response(404, "Err", extra_headers={
          "Content-Type": "application/json",
        })
        conn.write_string("{\"error\":{\"message\":\"model not found: nope\"}}")
        conn.end_response() catch { _ => () }
      })
    }
    group.add_defer(() => server.close())
    let resolved = anthropic_resolved(thinking_level="off")
    let resolved : ResolvedProvider = {
      ..resolved,
      base_url: "http://127.0.0.1:\{server.addr.port()}",
    }
    let actions : Array[@action.AgentAction] = []
    let dispatch : @runtime.Dispatch = { emit: action => actions.push(action) }
    stream_completion(
      resolved,
      anthropic_state(tools=[]),
      ChatOptions::defaults(),
      noop_hooks(),
      dispatch,
    )
    let mut failure : @action.LlmFailedData? = None
    for action in actions {
      match action {
        @action.LlmFailed(data) => failure = Some(data)
        _ => ()
      }
    }
    match failure {
      // magpie 形状（信封无 type）只取 message；#59 上下文前缀在前面。
      Some(data) => assert_true(data.error.contains("http 404: model not found: nope"))
      None => abort("expected LlmFailed")
    }
  }
  // 非 JSON 体：原文截断（与 openai 同风格）。
  let server2 = @http.Server(@socket.Addr::parse("127.0.0.1:0"))
  @async.with_task_group() <| group => {
    group.spawn_bg(no_wait=true) <| async fn() {
      server2.run_forever(allow_failure=true) <| ((_request, _body, conn) => {
        conn.send_response(502, "Bad Gateway")
        conn.write_string("<html>gateway exploded</html>")
        conn.end_response() catch { _ => () }
      })
    }
    group.add_defer(() => server2.close())
    let resolved = anthropic_resolved(thinking_level="off")
    let resolved : ResolvedProvider = {
      ..resolved,
      base_url: "http://127.0.0.1:\{server2.addr.port()}",
    }
    let actions : Array[@action.AgentAction] = []
    let dispatch : @runtime.Dispatch = { emit: action => actions.push(action) }
    stream_completion(
      resolved,
      anthropic_state(tools=[]),
      ChatOptions::defaults(),
      noop_hooks(),
      dispatch,
    )
    let mut failure : @action.LlmFailedData? = None
    for action in actions {
      match action {
        @action.LlmFailed(data) => failure = Some(data)
        _ => ()
      }
    }
    match failure {
      Some(data) => {
        assert_eq(data.kind, @common.Network)
        assert_true(data.error.contains("gateway exploded"))
      }
      None => abort("expected LlmFailed")
    }
  }
}

///|
/// 流中 error 事件：LlmFailed(Network)，已发的增量不落成 LlmDone。
async test "anthropic 流中 error 事件 → LlmFailed，半截不进 messages" {
  let server = @http.Server(@socket.Addr::parse("127.0.0.1:0"))
  @async.with_task_group() <| group => {
    group.spawn_bg(no_wait=true) <| async fn() {
      server.run_forever(allow_failure=true) <| ((_request, _body, conn) => {
        conn.send_response(200, "OK", extra_headers={
          "Content-Type": "text/event-stream",
        })
        conn.write_string(
          anthropic_frame(
            "{\"type\":\"message_start\",\"message\":{\"usage\":{\"input_tokens\":5,\"output_tokens\":0}}}",
          ),
        )
        conn.write_string(
          anthropic_frame(
            "{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"半截\"}}",
          ),
        )
        conn.write_string(
          anthropic_frame(
            "{\"type\":\"error\",\"error\":{\"type\":\"overloaded_error\",\"message\":\"Overloaded\"}}",
          ),
        )
        conn.end_response() catch { _ => () }
      })
    }
    group.add_defer(() => server.close())
    let resolved = anthropic_resolved(thinking_level="off")
    let resolved : ResolvedProvider = {
      ..resolved,
      base_url: "http://127.0.0.1:\{server.addr.port()}",
    }
    let actions : Array[@action.AgentAction] = []
    let dispatch : @runtime.Dispatch = { emit: action => actions.push(action) }
    stream_completion(
      resolved,
      anthropic_state(tools=[]),
      ChatOptions::defaults(),
      noop_hooks(),
      dispatch,
    )
    let mut saw_delta = false
    let mut failure : @action.LlmFailedData? = None
    for action in actions {
      match action {
        @action.LlmDelta(_) => saw_delta = true
        @action.LlmFailed(data) => failure = Some(data)
        _ => ()
      }
    }
    assert_true(saw_delta)
    match failure {
      Some(data) => {
        assert_eq(data.kind, @common.Network)
        assert_true(
          data.error.contains("stream error: overloaded_error: Overloaded"),
        )
      }
      None => abort("expected LlmFailed")
    }
  }
}

///|
/// 摘要调用走 anthropic：URL / 体 / 解析 / length 判定。
async test "anthropic summarization_call：URL、体、解析与 length 判定" {
  let captures : @ref.Ref[Array[(String, String)]] = @ref.Ref([])
  let mode : @ref.Ref[String] = @ref.Ref("ok")
  let server = @http.Server(@socket.Addr::parse("127.0.0.1:0"))
  @async.with_task_group() <| group => {
    group.spawn_bg(no_wait=true) <| async fn() {
      server.run_forever(allow_failure=true) <| ((request, body, conn) => {
        let text = body.read_all().text() catch { _ => "" }
        captures.val.push((request.path, text))
        conn.send_response(200, "OK", extra_headers={
          "Content-Type": "text/event-stream",
        })
        if mode.val == "length" {
          conn.write_string(
            anthropic_frame(
              "{\"type\":\"message_start\",\"message\":{\"usage\":{\"input_tokens\":10,\"output_tokens\":0}}}",
            ),
          )
          conn.write_string(
            anthropic_frame(
              "{\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"max_tokens\"},\"usage\":{\"output_tokens\":640}}",
            ),
          )
          conn.write_string(anthropic_frame("{\"type\":\"message_stop\"}"))
        } else if mode.val == "error" {
          // 半截 text 之后流中 error，随后关连接（无 message_stop）：
          // 半截摘要绝不许被当成成功摘要返回。
          conn.write_string(
            anthropic_frame(
              "{\"type\":\"message_start\",\"message\":{\"usage\":{\"input_tokens\":10,\"output_tokens\":0}}}",
            ),
          )
          conn.write_string(
            anthropic_frame(
              "{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"半截摘要\"}}",
            ),
          )
          conn.write_string(
            anthropic_frame(
              "{\"type\":\"error\",\"error\":{\"type\":\"overloaded_error\",\"message\":\"Overloaded\"}}",
            ),
          )
        } else {
          conn.write_string(
            anthropic_frame(
              "{\"type\":\"message_start\",\"message\":{\"usage\":{\"input_tokens\":10,\"output_tokens\":0}}}",
            ),
          )
          conn.write_string(
            anthropic_frame(
              "{\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}",
            ),
          )
          conn.write_string(
            anthropic_frame(
              "{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"对话讲了测试。\"}}",
            ),
          )
          conn.write_string(
            anthropic_frame(
              "{\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":6}}",
            ),
          )
          conn.write_string(anthropic_frame("{\"type\":\"message_stop\"}"))
        }
        conn.end_response() catch { _ => () }
      })
    }
    group.add_defer(() => server.close())
    let resolved = anthropic_resolved(thinking_level="high")
    let resolved : ResolvedProvider = {
      ..resolved,
      base_url: "http://127.0.0.1:\{server.addr.port()}",
    }
    let result = summarization_call(
      resolved,
      "SUM-SYS",
      "<conversation>…</conversation>",
      ChatOptions::defaults(),
      640,
      fn() { false },
    )
    let ok = match result {
      Ok(value) => value
      Err(error) => abort("summary failed: " + error)
    }
    assert_eq(ok.text, "对话讲了测试。")
    match ok.usage {
      Some(usage) => {
        assert_eq(usage.input_tokens, 10)
        assert_eq(usage.output_tokens, 6)
      }
      None => abort("summary usage missing")
    }
    // URL 与体。
    assert_eq(captures.val.length(), 1)
    let (path, body) = captures.val[0]
    assert_eq(path, "/v1/messages")
    let parsed = body_object(@json.parse(body) catch { _ => abort("bad summary body") })
    assert_eq(parsed.get("system"), Some(Json::string("SUM-SYS")))
    assert_eq(parsed.get("max_tokens"), Some(Json::number(640.0)))
    assert_true(parsed.get("thinking") is None)
    assert_true(parsed.get("tools") is None)
    let messages = anthropic_messages(parsed)
    assert_eq(messages.length(), 1)
    assert_eq(jfield(messages[0], "role"), Some(Json::string("user")))
    // length 判定：撞帽的摘要必须报错，半截不进 messages。
    mode.val = "length"
    let capped = summarization_call(
      resolved,
      "SUM-SYS",
      "<conversation>…</conversation>",
      ChatOptions::defaults(),
      640,
      fn() { false },
    )
    match capped {
      Err(error) =>
        assert_true(
          error.contains("generation hit the token cap"),
        )
      Ok(_) => abort("capped summary must fail")
    }
    // 流中 error：必须 Err 且不返回半截文本（打回修复：摘要循环补 DeltaError 臂）。
    mode.val = "error"
    let errored = summarization_call(
      resolved,
      "SUM-SYS",
      "<conversation>…</conversation>",
      ChatOptions::defaults(),
      640,
      fn() { false },
    )
    match errored {
      Err(error) =>
        assert_true(
          error.contains("stream error: overloaded_error: Overloaded"),
        )
      Ok(result) =>
        abort(
          "half summary must not be accepted, got: " + result.text,
        )
    }
  }
}

///|
/// settings JSON → parse_shell 的取值与诊断数。
fn shell_setting_of(settings_text : String) -> (Int32, Int) {
  let parsed : Json = @json.parse(settings_text) catch { _ => Json::null() }
  let settings : Map[String, Json] = match parsed {
    Object(obj) => obj
    _ => Map([])
  }
  let diagnostics : Array[String] = []
  let shell = parse_shell(settings, diagnostics)
  (shell.default_timeout_seconds, diagnostics.length())
}

///|
test "T18：shell.defaultTimeoutSeconds 解析 —— 合法收、非法回落带诊断、0 关闭、24h 封顶" {
  // 合法整数：直接收。
  assert_eq(shell_setting_of("{\"shell\":{\"defaultTimeoutSeconds\":600}}"), (600, 0))
  assert_eq(shell_setting_of("{\"shell\":{\"defaultTimeoutSeconds\":300.0}}"), (300, 0))
  // 0 = 显式关闭默认超时，无诊断。
  assert_eq(shell_setting_of("{\"shell\":{\"defaultTimeoutSeconds\":0}}"), (0, 0))
  // 非法：负数 / 字符串 / 小数 / 布尔 → 回落 300 + 一条诊断。
  assert_eq(shell_setting_of("{\"shell\":{\"defaultTimeoutSeconds\":-5}}"), (300, 1))
  assert_eq(shell_setting_of("{\"shell\":{\"defaultTimeoutSeconds\":\"abc\"}}"), (300, 1))
  assert_eq(shell_setting_of("{\"shell\":{\"defaultTimeoutSeconds\":0.5}}"), (300, 1))
  assert_eq(shell_setting_of("{\"shell\":{\"defaultTimeoutSeconds\":true}}"), (300, 1))
  // 超过 24h：夹到 86400 + 诊断。
  assert_eq(shell_setting_of("{\"shell\":{\"defaultTimeoutSeconds\":999999}}"), (86400, 1))
  // 缺键 / shell 不是对象：默认，无诊断。
  assert_eq(shell_setting_of("{}"), (300, 0))
  assert_eq(shell_setting_of("{\"shell\":[1,2]}"), (300, 0))
}

///|
fn map_str(obj : Map[String, Json], key : String) -> String {
  match obj.get(key) {
    Some(String(text)) => text
    _ => abort("field is not a string: " + key)
  }
}

///|
/// T23：unattended note 只出现在请求尾部 —— OpenAI-compat 最后一条是
/// system note；Anthropic system 数组末块是 note；默认（假）请求体逐字节
/// 不变；state.messages 与摘要请求都不含 note。
async test "T23：hooks.unattended 真时请求尾部附 system note，假时逐字节不变" {
  // OpenAI-compat：本地 server 抓请求体，回 500 让流收场（抓到即达意）。
  let server = @http.Server(@socket.Addr::parse("127.0.0.1:0"))
  let captured : @ref.Ref[String] = @ref.Ref("")
  @async.with_task_group() <| group => {
    group.spawn_bg(no_wait=true) <| async fn() {
      server.run_forever(allow_failure=true) <| ((_request, body, conn) => {
        let bytes = body.read_all().binary() catch { _ => b"" }
        captured.val = @utf8.decode_lossy(bytes)
        conn.send_response(500, "Err", extra_headers={
          "Content-Type": "application/json",
        })
        conn.write_string("{\"error\":{\"message\":\"captured\"}}")
        conn.end_response() catch { _ => () }
      })
    }
    group.add_defer(() => server.close())
    let resolved = test_resolved("off")
    let resolved : ResolvedProvider = {
      ..resolved,
      base_url: "http://127.0.0.1:\{server.addr.port()}",
    }
    let state = anthropic_state(system_prompt="SYS", tools=[])
    // 真：最后一条 message 是 system note。
    let hooks : ProviderHooks = {
      ..noop_hooks(),
      unattended: fn() { true },
    }
    stream_completion(resolved, state, ChatOptions::defaults(), hooks, {
      emit: fn(_action) { () }
    })
    let body = body_object(@json.parse(captured.val) catch {
      _ => abort("captured body is not JSON")
    })
    let messages = match body.get("messages") {
      Some(Array(items)) => items
      _ => abort("messages missing")
    }
    assert_true(messages.length() >= 2)
    let last = match messages[messages.length() - 1] {
      Object(obj) => obj
      _ => abort("last message is not an object")
    }
    assert_eq(map_str(last, "role"), "system")
    assert_eq(map_str(last, "content"), unattended_note)
    // note 不在 state.messages 里：不带 note 的纯函数体不含它，且 state 原样。
    let plain = build_request_body(resolved, state, ChatOptions::defaults(), true)
    assert_false(plain.stringify().contains("running unattended"))
    // head 逐字节不变、消息历史不被插入 note（机制只在请求组装时注入；
    // stream_completion 不改 state —— 两次调用后消息数不变）。
    assert_eq(state.prompt.system_prompt, "SYS")
    assert_eq(state.messages.length(), 1)
    // 假：请求体与「不带参数」的纯函数体逐字节相同（机制默认零侵入）。
    captured.val = ""
    stream_completion(resolved, state, ChatOptions::defaults(), noop_hooks(), {
      emit: fn(_action) { () }
    })
    assert_eq(captured.val, plain.stringify())
    // 摘要请求永远不带 note。
    assert_false(
      build_summary_request_body(resolved, "SUM-SYS", state.messages, 640).stringify().contains(
        "running unattended",
      ),
    )
  }
}

///|
test "T23b：Anthropic 路径 —— note 是 system 数组末块，摘要不带" {
  let resolved = anthropic_resolved(thinking_level="off")
  let state = anthropic_state(system_prompt="SYS", tools=[])
  let body = build_anthropic_request_body(
    resolved,
    state,
    ChatOptions::defaults(),
    true,
    system_note=unattended_note,
  )
  let system = match body_object(body).get("system") {
    Some(Array(blocks)) => blocks
    Some(_) => abort("anthropic system should be an array when note appended")
    None => abort("system missing")
  }
  assert_true(system.length() >= 2)
  let last = match system[system.length() - 1] {
    Object(obj) => obj
    _ => abort("last system block is not an object")
  }
  assert_eq(map_str(last, "type"), "text")
  assert_eq(map_str(last, "text"), unattended_note)
  // 默认（不带 note）：system 是单块字符串（字节不变路径）。
  let plain = build_anthropic_request_body(
    resolved,
    state,
    ChatOptions::defaults(),
    true,
  )
  match body_object(plain).get("system") {
    Some(String(text)) => assert_eq(text, "SYS")
    _ => abort("plain anthropic system should stay a single string")
  }
  // 摘要请求体不带 note。
  assert_false(
    build_anthropic_summary_request_body(resolved, "SUM-SYS", state.messages, 640).stringify().contains(
      "running unattended",
    ),
  )
}
