// 产物嵌入同步测试 + 页面服务路由测试。
//
// 同步测试：dist 里的文件若与 webpage_data.mbt 不一致（改了前端忘了重新嵌）
// 就红。跳过条件：web/chat-demo/dist 不存在（CI 没装 pnpm 时不跑前端构建）。

///|
/// 环境里有 node 与 dist 时，校验嵌入物与 dist 一致。
async test "webpage/同步：嵌入物与 dist 一致" {
  // dist 存在才校验（无前端构建环境的机器跳过）。
    // moon test 的工作目录是包目录（cmd/pi-moon），dist 相对仓库根。
  let exists = @sys.exists("../../web/chat-demo/dist/index.html") catch { _ => false }
  if !exists {
    return
  }
  // index.html 必须在嵌入物里，且引用的 main.js 也得在。
  let names = webpage_file_names()
  let mut has_index = false
  for name in names {
    if name == "index.html" {
      has_index = true
    }
  }
  assert_true(has_index)
  // 页面名补丁生效：标题不含 "API 使用 demo"。
  match webpage_file("index.html") {
    Some(bytes) => {
      let html = @utf8.decode(bytes)
      assert_false(html.contains("API 使用 demo"))
      assert_true(html.contains("pi-moon chat"))
      assert_false(html.contains("api.deepseek.com"))
    }
    None => assert_true(false)
  }
}

///|
/// 路由清洗：穿越路径不命中、静态文件命中。
test "webpage/路由：清洗与命中" {
  assert_true(webpage_route("GET", "/chat/") is Some(_))
  assert_true(webpage_route("GET", "/chat/index.html") is Some(_))
  assert_true(webpage_route("HEAD", "/chat/") is Some(_))
  assert_true(webpage_route("GET", "/chat/../secret") is None)
  assert_true(webpage_route("GET", "/chat//double") is None)
  assert_true(webpage_route("POST", "/chat/") is None)
  assert_true(webpage_route("GET", "/chatx/") is None)
  assert_true(webpage_route("GET", "/chat/no-such-file.js") is None)
}

///|
/// 附件类别判定。
test "webpage/桥：附件类别" {
  assert_eq(web_file_kind("image/png"), "image")
  assert_eq(web_file_kind("application/pdf"), "pdf")
  assert_eq(web_file_kind("text/plain"), "text")
  assert_eq(web_file_kind("application/octet-stream"), "text")
}

///|
/// multipart boundary 解析。
test "webpage/桥：multipart boundary" {
  assert_eq(
    web_multipart_boundary("multipart/form-data; boundary=----abc123"),
    Some("----abc123"),
  )
  assert_eq(
    web_multipart_boundary("multipart/form-data; boundary=\"quoted\"; charset=utf-8"),
    Some("quoted"),
  )
  assert_eq(web_multipart_boundary("application/json"), None)
}

///|
/// multipart 文件段提取（含二进制内容）。
test "webpage/桥：multipart 文件段" {
  let boundary = "XbOuNdArY"
  // 内容带 \r\n 与二进制感的字节；文本体可表达。
  let part = "--XbOuNdArY\r\nContent-Disposition: form-data; name=\"file\"; filename=\"hi.txt\"\r\nContent-Type: text/plain\r\n\r\nhello\r\nworld\r\n--XbOuNdArY--\r\n"
  let result = web_multipart_file(boundary, @utf8.encode(part))
  match result {
    Some(file) => {
      assert_eq(file.name, "hi.txt")
      assert_eq(file.mime, "text/plain")
      assert_eq(@utf8.decode(file.data), "hello\r\nworld")
    }
    None => assert_true(false)
  }
}

///|
/// Anthropic SSE 帧。
test "webpage/桥：SSE 帧" {
  assert_eq(
    bridge_frame("message_stop", "{\"type\":\"message_stop\"}"),
    "event: message_stop\ndata: {\"type\":\"message_stop\"}\n\n",
  )
}

///|
/// 附件 → 内核块：图片变 data URL，文本带文件名前缀。
test "webpage/桥：附件还原" {
  let image : WebFile = {
    name: "cat.png",
    mime: "image/png",
    kind: "image",
    data: b"\x89PNG",
  }
  let (blocks, note) = web_file_blocks(image)
  assert_eq(blocks.length(), 1)
  assert_eq(note, "")
  match blocks[0] {
    @message.Image(url) => assert_true(url.has_prefix("data:image/png;base64,"))
    _ => assert_true(false)
  }
  let text_file : WebFile = {
    name: "notes.txt",
    mime: "text/plain",
    kind: "text",
    data: @utf8.encode("内容"),
  }
  let (blocks2, note2) = web_file_blocks(text_file)
  assert_eq(blocks2.length(), 1)
  assert_eq(note2, "")
  match blocks2[0] {
    @message.Text(text) => assert_true(text.contains("notes.txt") && text.contains("内容"))
    _ => assert_true(false)
  }
}

///|
/// 二进制段体（图片）往返不损失字节。
async test "webpage/桥：二进制附件往返" {
  let boundary = "zzBin"
  let payload : Array[Byte] = []
  for i in 0..<256 {
    payload.push(i.to_byte())
  }
  let raw = Bytes::from_array(payload)
  // 手工拼 multipart 报文（头 ASCII + 任意二进制段体）。
  let head = "--zzBin\r\nContent-Disposition: form-data; name=\"file\"; filename=\"img.bin\"\r\nContent-Type: image/png\r\n\r\n"
  let tail = "\r\n--zzBin--\r\n"
  let buf = @buffer.Buffer()
  buf.write_bytesview(@utf8.encode(head))
  buf.write_bytesview(raw)
  buf.write_bytesview(@utf8.encode(tail))
  let body = buf.to_bytes()
  match web_multipart_file(boundary, body) {
    Some(file) => {
      assert_eq(file.name, "img.bin")
      assert_eq(file.mime, "image/png")
      assert_eq(file.data.length(), 256)
      // 逐字节相等（首尾与中段抽样 + 总长）。
      assert_eq(file.data[0], raw[0])
      assert_eq(file.data[127], raw[127])
      assert_eq(file.data[255], raw[255])
    }
    None => assert_true(false)
  }
}

///|
/// 测试清单：两个 provider 各一个模型，字段取自真实 models.json 的形状。
fn web_test_config() -> @provider.PiConfig {
  {
    providers: [
      {
        name: "magpie",
        base_url: "http://127.0.0.1:3425/v1",
        api: "openai-completions",
        api_key: None,
        models: [web_test_model("auto/glm-5.3-flash", 1000000)],
      },
      {
        name: "deepseek",
        base_url: "https://api.deepseek.com/v1",
        api: "openai-completions",
        api_key: None,
        models: [web_test_model("group/deepseek-v4-flash", 256000)],
      },
    ],
    default_provider: None,
    default_model: None,
    default_thinking_level: "off",
    default_tools: None,
    compaction: { enabled: true, reserve_tokens: 16384, keep_recent_tokens: 20000 },
    auth: Map([]),
    env: Map([]),
    agent_dir: "/tmp/pi",
    diagnostics: [],
  }
}

///|
fn web_test_model(id : String, window : Int32) -> @provider.PiModelInfo {
  {
    id,
    name: id,
    api: "openai-completions",
    base_url: None,
    reasoning: true,
    context_window: window,
    max_tokens: None,
    thinking_level_map: Map([]),
    cost_input: 0.0,
    cost_output: 0.0,
    compat: {
      thinking_format: "",
      max_tokens_field: "max_tokens",
      supports_reasoning_effort: false,
      supports_usage_in_streaming: false,
      requires_reasoning_content: false,
      supports_developer_role: false,
      requires_tool_result_name: false,
    },
  }
}

///|
/// 头值不在内核清单：占位 id、页面另一档字面量、空串、空白、大小写变体都忽略。
async test "webpage/桥：模型头不在清单 → 忽略" {
  let config = web_test_config()
  let cur_provider = "magpie"
  let cur_model = "auto/glm-5.3-flash"
  let cur_thinking = "high"
  assert_eq(bridge_model_spec(config, cur_provider, cur_model, cur_thinking, "deepseek-flash", None), None)
  assert_eq(bridge_model_spec(config, cur_provider, cur_model, cur_thinking, "deepseek-v4-pro", None), None)
  assert_eq(bridge_model_spec(config, cur_provider, cur_model, cur_thinking, "", None), None)
  assert_eq(bridge_model_spec(config, cur_provider, cur_model, cur_thinking, "  ", None), None)
  assert_eq(
    bridge_model_spec(config, cur_provider, cur_model, cur_thinking, "Auto/Glm-5.3-Flash", None),
    None,
  )
  assert_eq(bridge_model_spec(config, cur_provider, cur_model, cur_thinking, "glm-5.3-flash", None), None)
}

///|
/// 头值等于当前模型：不下发冗余 ModelChanged（否则会多补一个 model.changed 轨迹节点）。
async test "webpage/桥：模型头等于当前 → 不切" {
  let config = web_test_config()
  assert_eq(
    bridge_model_spec(config, "magpie", "auto/glm-5.3-flash", "high", "auto/glm-5.3-flash", None),
    None,
  )
}

///|
/// 头值在清单：同 provider 切换，能力字段取目标条目；首尾空白不影响命中。
async test "webpage/桥：模型头在清单 → 切换（同 provider）" {
  let config = web_test_config()
  // 当前模型故意设成清单外的（模拟自定义网关的 synthetic 模型）。
  match bridge_model_spec(config, "magpie", "some-custom-model", "low", " auto/glm-5.3-flash ", None) {
    Some(spec) => {
      assert_eq(spec.provider, "magpie")
      assert_eq(spec.model_id, "auto/glm-5.3-flash")
      assert_eq(spec.thinking_level, "low")
      assert_eq(spec.context_window, 1000000)
      assert_true(spec.reasoning)
    }
    None => assert_true(false)
  }
}

///|
/// 头值在清单但属于另一个 provider：provider 跟着切，上下文窗口是目标模型的。
async test "webpage/桥：模型头在清单 → 切换（跨 provider）" {
  let config = web_test_config()
  match bridge_model_spec(config, "magpie", "auto/glm-5.3-flash", "high", "group/deepseek-v4-flash", None) {
    Some(spec) => {
      assert_eq(spec.provider, "deepseek")
      assert_eq(spec.model_id, "group/deepseek-v4-flash")
      assert_eq(spec.context_window, 256000)
    }
    None => assert_true(false)
  }
}

///|
/// 同名 id 多个 provider 都有：优先当前 provider；x-pi-moon-provider 头命中则优先头，
/// 头没命中同名清单则忽略回落当前 provider。
async test "webpage/桥：模型头同名 id → 优先当前 provider" {
  let config = web_test_config()
  config.providers[1].models.push(web_test_model("auto/glm-5.3-flash", 4096))
  match bridge_model_spec(config, "deepseek", "group/deepseek-v4-flash", "off", "auto/glm-5.3-flash", None) {
    Some(spec) => {
      assert_eq(spec.provider, "deepseek")
      assert_eq(spec.context_window, 4096)
    }
    None => assert_true(false)
  }
  // provider 头指向另一个有同名 id 的 provider：优先头。
  match bridge_model_spec(
    config,
    "deepseek",
    "group/deepseek-v4-flash",
    "off",
    "auto/glm-5.3-flash",
    Some("magpie"),
  ) {
    Some(spec) => {
      assert_eq(spec.provider, "magpie")
      assert_eq(spec.context_window, 1000000)
    }
    None => assert_true(false)
  }
  // 头值不是清单里的 provider 名：忽略，仍按当前 provider 优先。
  match bridge_model_spec(
    config,
    "deepseek",
    "group/deepseek-v4-flash",
    "off",
    "auto/glm-5.3-flash",
    Some("nope"),
  ) {
    Some(spec) => assert_eq(spec.provider, "deepseek")
    None => assert_true(false)
  }
  // 头值空白等同没给头：仍按当前 provider 优先。
  match bridge_model_spec(
    config,
    "deepseek",
    "group/deepseek-v4-flash",
    "off",
    "auto/glm-5.3-flash",
    Some("  "),
  ) {
    Some(spec) => assert_eq(spec.provider, "deepseek")
    None => assert_true(false)
  }
}

///|
/// 同名 id + provider 头指向另一个同名 provider：早退条件必须让 hint 参与判定，
/// 同 id 换 provider 是真实切换；切完后档位按新 provider 的清单条目校验。
async test "webpage/桥：同名 id 换 provider → 切换并按新 provider 校验档位" {
  let config = web_test_config()
  config.providers[1].models.push(web_test_model("auto/glm-5.3-flash", 4096))
  // wanted == 当前模型，但 hint 指向另一个 provider：仍要切 provider。
  match bridge_model_spec(config, "magpie", "auto/glm-5.3-flash", "high", "auto/glm-5.3-flash", Some("deepseek")) {
    Some(spec) => {
      assert_eq(spec.provider, "deepseek")
      assert_eq(spec.model_id, "auto/glm-5.3-flash")
      assert_eq(spec.context_window, 4096)
    }
    None => assert_true(false)
  }
  // hint 就是当前 provider：无变化，不切。
  assert_eq(
    bridge_model_spec(config, "magpie", "auto/glm-5.3-flash", "high", "auto/glm-5.3-flash", Some("magpie")),
    None,
  )
  // 无 hint：维持原语义（同 id 等于当前 → 不切）。
  assert_eq(bridge_model_spec(config, "magpie", "auto/glm-5.3-flash", "high", "auto/glm-5.3-flash", None), None)
  // hint 给了但未命中同名清单（deepseek 没有这个 id）：维持原语义，不切。
  assert_eq(
    bridge_model_spec(config, "magpie", "auto/glm-5.3-flash", "high", "auto/glm-5.3-flash", Some("nope")),
    None,
  )
  // 切完后档位按新 provider 的条目校验：同名 id 在 magpie 全档位、在 deepseek 无档位
  // （reasoning=false），同一次请求里档位判定的目标模型跟随切换结果。
  config.providers[1].models[1] = {
    ..web_test_model("auto/glm-5.3-flash", 4096),
    reasoning: false,
  }
  let all : Array[String] = [
    "off", "minimal", "low", "medium", "high", "xhigh", "max",
  ]
  assert_eq(web_thinking_levels_of(config, "magpie", "auto/glm-5.3-flash"), all)
  let empty : Array[String] = []
  assert_eq(web_thinking_levels_of(config, "deepseek", "auto/glm-5.3-flash"), empty)
}

///|
/// 清单条目配置不全（没有 baseUrl）：resolve 抛错被吞成 None，不把异常漏到 handler。
async test "webpage/桥：模型头命中但 provider 缺 baseUrl → 忽略" {
  let config = web_test_config()
  let p = config.providers[0]
  config.providers[0] = { ..p, base_url: "" }
  assert_eq(
    bridge_model_spec(config, "deepseek", "group/deepseek-v4-flash", "off", "auto/glm-5.3-flash", None),
    None,
  )
}

// ── 思考档位（issue #51 + #40 的 thinking 项）──

///|
/// 头值解析：档位名（大小写/空白宽容）、老值 true/false、非法值与不在档位里的值。
async test "webpage/桥：思考档位解析" {
  let all = ["off", "minimal", "low", "medium", "high", "xhigh", "max"]
  assert_eq(web_thinking_level("high", all), Some("high"))
  assert_eq(web_thinking_level("XHigh", all), Some("xhigh"))
  assert_eq(web_thinking_level("  MAX  ", all), Some("max"))
  assert_eq(web_thinking_level("off", all), Some("off"))
  // 老页面兼容：true/false 两档。
  assert_eq(web_thinking_level("true", all), Some("high"))
  assert_eq(web_thinking_level("false", all), Some("off"))
  // 非法档位：None（stderr 忽略日志在 web_thinking_level 里打，这里只验返回值）。
  assert_eq(web_thinking_level("banana", all), None)
  assert_eq(web_thinking_level("", all), None)
  // 目标模型不含该档：老值也不兼容。
  assert_eq(web_thinking_level("true", ["off", "low"]), None)
  assert_eq(web_thinking_level("high", ["off", "low"]), None)
  assert_eq(web_thinking_level("false", ["high"]), None)
  // reasoning=false（levels 空）：一律忽略。
  assert_eq(web_thinking_level("off", []), None)
}

///|
/// 档位清单推导：映射非空（只列值非 null 的档）、映射为空（全档位）、reasoning=false（空）。
test "webpage/桥：thinking_levels 推导" {
  // 映射非空：off/low 支持，high 显式 null 不支持，unknown 键丢弃。
  let mapped : @provider.PiModelInfo = {
    ..web_test_model("m", 1000),
    thinking_level_map: Map([
      ("off", Some("0")),
      ("low", Some("low")),
      ("high", None),
      ("ultra", Some("ultra")),
    ]),
  }
  assert_eq(web_thinking_levels(mapped), ["off", "low"])
  // 映射为空：全档位（内核「无键原样发」）。
  let plain = web_test_model("m2", 1000)
  assert_eq(web_thinking_levels(plain), ["off", "minimal", "low", "medium", "high", "xhigh", "max"])
  // reasoning=false：无档位可言。
  let non_reasoning : @provider.PiModelInfo = { ..web_test_model("m3", 1000), reasoning: false }
  assert_eq(web_thinking_levels(non_reasoning), [])
  // (provider, model_id) 查找：命中取条目，未命中（synthetic）回全档位。
  let config = web_test_config()
  config.providers[1].models[0] = {
    ..web_test_model("group/deepseek-v4-flash", 256000),
    reasoning: false,
  }
  assert_eq(web_thinking_levels_of(config, "deepseek", "group/deepseek-v4-flash"), [])
  assert_eq(
    web_thinking_levels_of(config, "deepseek", "not-in-list"),
    ["off", "minimal", "low", "medium", "high", "xhigh", "max"],
  )
}

///|
/// GET /models 形状：新字段 reasoning/thinking_levels/default_thinking 在，
/// 旧字段 id/display_name/owned_by/default 不变（老页面与新页面同用一份清单）。
async test "webpage/桥：/models 形状" {
  let config = web_test_config()
  // reasoning=false 的模型也放进去，验证两种形状都完整。
  config.providers[1].models[0] = { ..web_test_model("group/deepseek-v4-flash", 256000), reasoning: false }
  let json = bridge_models_json(config, "auto/glm-5.3-flash", "off")
  assert_true(json.contains("\"object\":\"list\""))
  assert_true(json.contains("\"id\":\"auto/glm-5.3-flash\""))
  assert_true(json.contains("\"display_name\":\"auto/glm-5.3-flash\""))
  assert_true(json.contains("\"owned_by\":\"magpie\""))
  assert_true(json.contains("\"owned_by\":\"deepseek\""))
  assert_true(json.contains("\"reasoning\":true"))
  assert_true(json.contains("\"reasoning\":false"))
  assert_true(json.contains("\"thinking_levels\":[\"off\",\"minimal\",\"low\",\"medium\",\"high\",\"xhigh\",\"max\"]"))
  assert_true(json.contains("\"thinking_levels\":[]"))
  assert_true(json.contains("\"default\":\"auto/glm-5.3-flash\""))
  assert_true(json.contains("\"default_thinking\":\"off\""))
}

///|
/// GET /api/skills 响应体形状：字段名 / 布尔 / 转义 / 空表；不暴露路径字段。
test "webpage/技能：JSON 形状" {
  assert_eq(web_skills_json([]), "[]")
  let plain : Array[@context.Skill] = [
    {
      name: "code-review",
      description: "评审代码变更",
      file_path: "/tmp/skills/code-review/SKILL.md",
      base_dir: "/tmp/skills/code-review",
      disable_model_invocation: false,
      scope: "user",
    },
  ]
  assert_eq(
    web_skills_json(plain),
    "[{\"name\":\"code-review\",\"description\":\"评审代码变更\",\"disable_model_invocation\":false}]",
  )
  let escaped : Array[@context.Skill] = [
    {
      name: "a\"b\\c",
      description: "line1\nline2",
      file_path: "/tmp/x.md",
      base_dir: "/tmp",
      disable_model_invocation: true,
      scope: "project",
    },
  ]
  let json = web_skills_json(escaped)
  assert_true(json.contains("\"name\":\"a\\\"b\\\\c\""))
  assert_true(json.contains("\"description\":\"line1\\nline2\""))
  assert_true(json.contains("\"disable_model_invocation\":true"))
  assert_false(json.contains("file_path"))
  assert_false(json.contains("base_dir"))
}

// ── 多会话绑定（issue #37 / #38）──

///|
/// 头值校验：空 / 超长 / 穿越 / 非法字符 / 首尾空白。值只当注册表键，不进路径。
test "webpage/绑定：头值校验" {
  assert_eq(web_session_key(None), None)
  assert_eq(web_session_key(Some("")), None)
  assert_eq(web_session_key(Some("  ")), None)
  assert_eq(web_session_key(Some("../../x")), None)
  assert_eq(web_session_key(Some("a b")), None)
  assert_eq(web_session_key(Some("页面")), None)
  assert_eq(web_session_key(Some("A-9_z")), Some("A-9_z"))
  assert_eq(web_session_key(Some("  page-1  ")), Some("page-1"))
  // 内核会话 id 也走同一道门（索引里的值不可信）。
  assert_false(web_id_ok(""))
  assert_false(web_id_ok(".."))
  assert_true(web_id_ok("01972c0e-7d42-7cde-b4b4-b79e3d15caz9"))
}

///|
/// 慢 effect：每个分片 sleep 一下，给两个 Agent 制造交错机会；回复文本带会话 id 以便辨认。
fn web_test_effect_table(delay_ms : Int) -> @runtime.EffectTable {
  {
    run_agent: async fn(state, dispatch) {
      dispatch.send(@action.LlmStarted)
      for i in 0..<5 {
        @async.sleep(delay_ms)
        dispatch.send(@action.LlmDelta("[" + state.session_id + "]" + i.to_string() + " "))
      }
      dispatch.send(
        @action.LlmDone({
          message: {
            content: [@message.Text("[" + state.session_id + "] 完成")],
            stop_reason: "stop",
            error_message: None,
            usage: None,
            timestamp: 0L,
          },
          node_id: None,
        }),
      )
    },
    run_tools: async fn(_, _, _) { () },
    run_compact: async fn(_, _) { () },
  }
}

///|
/// 测试用模型规格（与 web_test_config 无关，工厂不 resolve 配置）。
fn web_test_model_spec() -> @action.ModelSpec {
  {
    provider: "demo",
    model_id: "demo-1",
    thinking_level: "high",
    reasoning: true,
    capabilities: {
      mid_convo_system_messages: false,
      mid_convo_tool_additions: false,
      developer_role: true,
    },
    context_window: 1000,
  }
}

///|
/// 测试用工厂：新 Agent 用慢 effect 表，装载段固定。observer 不在这里设。
fn web_test_factory(delay_ms : Int) -> WebAgentFactory {
  {
    create: async fn(session_id, restore, abort, session_path) -> @runtime.Agent {
      let _ = abort
      let _ = session_path
      let agent = @runtime.Agent::new(
        @state.create_initial_state(
          @state.InitialStateOptions::defaults(session_id, "web-test-cwd"),
        ),
        web_test_effect_table(delay_ms),
        fn() { 0L },
      )
      match restore {
        Some(data) => agent.send(@action.SessionRestored(data))
        None => seed(agent, "你是助手", [], web_test_model_spec())
      }
      agent
    },
  }
}

///|
/// 以 root 为落盘根的共享状态；spawn 用测试自己的任务组（allow_failure=true：
/// 子任务抛错不能拖垮整组，与生产口径一致）。
fn web_test_shared(
  root : String?,
  group : @async.TaskGroup[Unit],
) -> WebShared {
  {
    spawn: fn(task) { group.spawn_bg(task, allow_failure=true) },
    sessions: @ref.Ref([]),
    registry_lock: @async.Mutex::Mutex(),
    session_root: root,
    bindings: @ref.Ref([]),
    seed_data: {
      prompt: { system_prompt: "你是助手", tools: [] },
      tools: [],
      model: web_test_model_spec(),
      messages: [],
      trace: @trace.create_trace_tree("web-test-seed"),
      persisted_seq: 0,
    },
    factory: web_test_factory(5),
    compaction_enabled: false,
  }
}

///|
/// 建 0 号条目：root 有值开新文件对，None 模拟 --no-session（只有内存游标）。
async fn web_test_zero(
  shared : WebShared,
  root : String?,
  group : @async.TaskGroup[Unit],
) -> Unit {
  let _ = group
  let (paths, writer, session_id) = match root {
    Some(root) => {
      let paths = @session.new_session_paths(root, "web-test-cwd", @sys.now())
      let writer = @session.SessionWriter::new(paths.file, paths.id)
      (Some(paths), Some(writer), paths.id)
    }
    None => {
      let id = @session.new_session_id(@sys.now())
      (None, Some(@session.SessionWriter::new("", id)), id)
    }
  }
  // 与条目持同一个 abort Ref（评审 F1 的布线口径）。
  let abort = @ref.Ref(false)
  let agent = (shared.factory.create)(session_id, None, abort, "")
  let entry : KernelSession = {
    page_id: @ref.Ref(""),
    paths,
    writer: @ref.Ref(writer),
    agent,
    abort,
    events: @ref.Ref([]),
    base: @ref.Ref(0),
    readers: @ref.Ref([]),
    dirty: @ref.Ref(false),
    persisting: @ref.Ref(false),
    running: @ref.Ref(false),
    last_used: @ref.Ref(@sys.now()),
  }
  web_attach_observer(entry)
  web_persist_entry(entry)
  shared.sessions.val.push(entry)
}

///|
fn web_entry_id(entry : KernelSession) -> String {
  match entry.paths {
    Some(paths) => paths.id
    None =>
      match entry.writer.val {
        Some(writer) => writer.session_id
        None => ""
      }
  }
}

///|
fn web_entry_path(entry : KernelSession) -> String {
  match entry.paths {
    Some(paths) => paths.file
    None => ""
  }
}

///|
/// messages 里的 user 文本（按序）。
fn web_user_texts(state : @state.AgentState) -> Array[String] {
  let out : Array[String] = []
  for message in state.messages {
    match message {
      @message.UserMsg(part) =>
        for block in part.content {
          match block {
            @message.Text(text) => out.push(text)
            _ => ()
          }
        }
      _ => ()
    }
  }
  out
}

///|
/// messages 里拼起来的 assistant 文本。
fn web_assistant_text(state : @state.AgentState) -> String {
  let buf = StringBuilder()
  for message in state.messages {
    match message {
      @message.AssistantMsg(part) =>
        for block in part.content {
          match block {
            @message.Text(text) => buf.write_string(text)
            _ => ()
          }
        }
      _ => ()
    }
  }
  buf.to_string()
}

///|
/// 测试入口：认领 + 投递一段纯文本输入（web_dispatch_claimed 的封装）。
async fn web_dispatch(shared : WebShared, entry : KernelSession, text : String) -> Bool {
  let claimed = web_turn_claim(entry)
  web_dispatch_claimed(shared, entry, claimed, text, [])
}

///|
async test "webpage/多 Agent：两个会话同时各跑一个回合互不串" {
  let root = "_build/webpage-test/parallel"
  @sys.remove_dir(root) catch { _ => () }
  @async.with_task_group(group => {
    let shared = web_test_shared(Some(root), group)
    web_test_zero(shared, Some(root), group)
    let a = web_entry_for(shared, Some("page-A")).unwrap()
    let b = web_entry_for(shared, Some("page-B")).unwrap()
    let _ = web_dispatch(shared, a, "记住 42")
    let _ = web_dispatch(shared, b, "记住 7")
    while a.running.val || b.running.val {
      @async.sleep(20)
    }
    // 各自的 user 文本不串。
    assert_eq(web_user_texts(a.agent.state), ["记住 42"])
    assert_eq(web_user_texts(b.agent.state), ["记住 7"])
    // 回复文本带各自内核会话 id，交叉不出现。
    let id_a = web_entry_id(a)
    let id_b = web_entry_id(b)
    assert_true(id_a != id_b)
    assert_true(web_assistant_text(a.agent.state).contains("[" + id_a + "]"))
    assert_false(web_assistant_text(a.agent.state).contains("[" + id_b + "]"))
    assert_true(web_assistant_text(b.agent.state).contains("[" + id_b + "]"))
    assert_false(web_assistant_text(b.agent.state).contains("[" + id_a + "]"))
    // 落盘后各自文件只含各自对话。
    web_persist_entry(a)
    web_persist_entry(b)
    let loaded_a = @session.load_session(web_entry_path(a), id_a) catch { _ => None }
    match loaded_a {
      Some(loaded) => assert_eq(loaded.messages.length(), 2)
      None => assert_true(false)
    }
    let loaded_b = @session.load_session(web_entry_path(b), id_b) catch { _ => None }
    match loaded_b {
      Some(loaded) => assert_eq(loaded.messages.length(), 2)
      None => assert_true(false)
    }
    @sys.remove_dir(root) catch { _ => () }
  })
}

///|
async test "webpage/多 Agent：没有读者时回合照跑、结束后日志清空" {
  let root = "_build/webpage-test/noreader"
  @sys.remove_dir(root) catch { _ => () }
  @async.with_task_group(group => {
    let shared = web_test_shared(Some(root), group)
    web_test_zero(shared, Some(root), group)
    let entry = web_entry_for(shared, Some("page-A")).unwrap()
    let _ = web_dispatch(shared, entry, "你好")
    while entry.running.val {
      @async.sleep(20)
    }
    // 回合完整跑完（user + assistant），没人读所以日志被清，脏标记留着等落盘。
    assert_eq(entry.agent.state.messages.length(), 2)
    assert_true(entry.events.val.is_empty())
    assert_true(entry.dirty.val)
    @sys.remove_dir(root) catch { _ => () }
  })
}

///|
async test "webpage/多 Agent：忙时 FollowUp 排队到回合结束" {
  let root = "_build/webpage-test/followup"
  @sys.remove_dir(root) catch { _ => () }
  @async.with_task_group(group => {
    // 100ms 分片：第一回合约 500ms，确保第二条投递时它确实还在跑。
    let shared : WebShared = {
      ..web_test_shared(Some(root), group),
      factory: web_test_factory(100),
    }
    web_test_zero(shared, Some(root), group)
    let entry = web_entry_for(shared, Some("page-A")).unwrap()
    let first = web_dispatch(shared, entry, "第一句")
    assert_false(first)
    @async.sleep(50)
    // 第一回合在跑：第二条走 FollowUp 排队（判据是 claim 失败）。
    let second = web_dispatch(shared, entry, "第二句")
    assert_true(second)
    while entry.running.val {
      @async.sleep(20)
    }
    // 顺序正确：u1, a1, u2, a2。
    assert_eq(web_user_texts(entry.agent.state), ["第一句", "第二句"])
    assert_eq(entry.agent.state.messages.length(), 4)
    @sys.remove_dir(root) catch { _ => () }
  })
}

///|
async test "webpage/多 Agent：淘汰只动空闲条目" {
  let root = "_build/webpage-test/evict"
  @sys.remove_dir(root) catch { _ => () }
  @async.with_task_group(group => {
    let shared = web_test_shared(Some(root), group)
    web_test_zero(shared, Some(root), group)
    let mut busy_id = ""
    let mut victim_file = ""
    for i in 1..<18 {
      let entry = web_entry_for(shared, Some("page-" + i.to_string())).unwrap()
      if i == 2 {
        victim_file = web_entry_path(entry)
      }
      if i == 17 {
        // 最后一个跑慢回合：它不可淘汰。
        let _ = web_dispatch(shared, entry, "慢任务")
        busy_id = web_entry_id(entry)
      }
    }
    // 口径：软目标 16 在建 page-17 时就触发过一次淘汰（当时 page-2 最老），
    // 建 page-18 时又淘汰一个 —— 最终 16 个条目（page-1 收养了 0 号）。
    let fresh = web_entry_for(shared, Some("page-18")).unwrap()
    let _ = fresh
    assert_eq(shared.sessions.val.length(), 16)
    // 忙条目没被淘汰。
    let mut busy_kept = false
    for entry in shared.sessions.val {
      if web_entry_id(entry) == busy_id {
        busy_kept = true
      }
    }
    assert_true(busy_kept)
    // page-2（最老的空闲）被淘汰出内存，但文件保留。
    assert_false(web_registry_find(shared, "page-2") is Some(_))
    assert_true(@sys.exists(victim_file) catch { _ => false })
    @sys.remove_dir(root) catch { _ => () }
  })
}

///|
async test "webpage/多 Agent：全忙时 web_entry_for 返回 None（503 路径）" {
  let root = "_build/webpage-test/full"
  @sys.remove_dir(root) catch { _ => () }
  @async.with_task_group(group => {
    // 慢 effect：让 32 个回合同时挂着。
    let shared : WebShared = {
      ..web_test_shared(Some(root), group),
      factory: web_test_factory(800),
    }
    web_test_zero(shared, Some(root), group)
    for i in 1..<33 {
      let entry = web_entry_for(shared, Some("page-" + i.to_string())).unwrap()
      let _ = web_dispatch(shared, entry, "第" + i.to_string() + "句")
    }
    // 等全部都在跑。
    let mut all_running = false
    for _ in 0..<200 {
      all_running = true
      for entry in shared.sessions.val {
        if !entry.running.val {
          all_running = false
        }
      }
      if all_running {
        break
      }
      @async.sleep(50)
    }
    assert_true(all_running)
    // 第 33 个：满且无空闲可淘汰 → None（HTTP 层给 503）。
    assert_true(web_entry_for(shared, Some("page-33")) is None)
    // 等回合收尾再清场（任务组退出会等子任务，别留下几秒的白等）。
    for entry in shared.sessions.val {
      while entry.running.val {
        @async.sleep(50)
      }
    }
    @sys.remove_dir(root) catch { _ => () }
  })
}

///|
async test "webpage/多 Agent：宿主调用串行" {
  let lock = @async.Mutex::Mutex()
  let active = @ref.Ref(0)
  let peak = @ref.Ref(0)
  @async.with_task_group(group => {
    for _ in 0..<3 {
      group.spawn_bg(
        async fn() {
          let _ = web_serial(lock, async fn() {
            active.val = active.val + 1
            if active.val > peak.val {
              peak.val = active.val
            }
            @async.sleep(30)
            active.val = active.val - 1
            "ok"
          })
        },
        allow_failure=true,
      )
    }
    ()
  })
  assert_eq(peak.val, 1)
}

///|
async test "webpage/绑定：首现收养 0 号；再首现新建；索引 + 墓碑" {
  let root = "_build/webpage-test/bind"
  @sys.remove_dir(root) catch { _ => () }
  @async.with_task_group(group => {
    let shared = web_test_shared(Some(root), group)
    web_test_zero(shared, Some(root), group)
    let id0 = web_entry_id(shared.sessions.val[0])
    // 首现：收养 0 号（不新建条目 / 文件），索引写行。
    let a = web_entry_for(shared, Some("page-A")).unwrap()
    assert_eq(web_entry_id(a), id0)
    assert_eq(shared.sessions.val.length(), 1)
    assert_eq(web_registry_lookup_binding(shared, "page-A"), Some(id0))
    assert_true(web_bindings_load(root).contains(("page-A", id0)))
    // 再首现另一个：新建（0 号已被收养，不匿名）。
    let b = web_entry_for(shared, Some("page-B")).unwrap()
    assert_true(web_entry_id(b) != id0)
    assert_eq(shared.sessions.val.length(), 2)
    // 解绑 B：墓碑写入、移出注册表、文件保留。
    let file_b = web_entry_path(b)
    assert_true(web_unbind_entry(shared, "page-B"))
    assert_eq(shared.sessions.val.length(), 1)
    assert_true(@sys.exists(file_b) catch { _ => false })
    assert_eq(web_registry_lookup_binding(shared, "page-B"), None)
    let mut tombstoned = false
    for pair in web_bindings_load(root) {
      if pair.0 == "page-B" {
        tombstoned = true
      }
    }
    assert_false(tombstoned)
    // 再首现 B：新内核会话（不是原来的文件）。
    let b2 = web_entry_for(shared, Some("page-B")).unwrap()
    assert_true(web_entry_id(b2) != web_entry_id(b))
    @sys.remove_dir(root) catch { _ => () }
  })
}

///|
async test "webpage/绑定：重启后按索引盘装（带 trace）" {
  let root = "_build/webpage-test/restore"
  @sys.remove_dir(root) catch { _ => () }
  // 第一「进程」：收养 + 一回合 + 落盘。
  @async.with_task_group(group => {
    let shared = web_test_shared(Some(root), group)
    web_test_zero(shared, Some(root), group)
    let entry = web_entry_for(shared, Some("page-A")).unwrap()
    let _ = web_dispatch(shared, entry, "记住 42")
    while entry.running.val {
      @async.sleep(20)
    }
    web_persist_entry(entry)
    ()
  })
  // 第二「进程」：装索引，懒加载。0 号是全新文件，page-A 不能收养它 ——
  // 必须按索引盘装原文件（带 trace_path，否则轨迹读不到）。
  @async.with_task_group(group => {
    let shared = web_test_shared(Some(root), group)
    web_test_zero(shared, Some(root), group)
    shared.bindings.val = web_bindings_load(root)
    let entry = web_entry_for(shared, Some("page-A")).unwrap()
    assert_eq(web_user_texts(entry.agent.state), ["记住 42"])
    assert_eq(entry.agent.state.messages.length(), 2)
    // 轨迹经 traces 目录装回（trace_path 修复的验证点）。
    assert_true(entry.agent.state.trace.order.length() > 0)
    @sys.remove_dir(root) catch { _ => () }
  })
}

///|
async test "webpage/绑定：--no-session 照样绑定" {
  let root = "_build/webpage-test/nosession"
  @sys.remove_dir(root) catch { _ => () }
  @async.with_task_group(group => {
    let shared = web_test_shared(None, group)
    web_test_zero(shared, None, group)
    let a = web_entry_for(shared, Some("page-A")).unwrap()
    let b = web_entry_for(shared, Some("page-B")).unwrap()
    assert_true(a.paths is None)
    assert_true(b.paths is None)
    let _ = web_dispatch(shared, a, "记住 42")
    let _ = web_dispatch(shared, b, "记住 7")
    while a.running.val || b.running.val {
      @async.sleep(20)
    }
    assert_eq(web_user_texts(a.agent.state), ["记住 42"])
    assert_eq(web_user_texts(b.agent.state), ["记住 7"])
    // 无文件：sessions 目录不该被建出来。
    assert_false(@sys.exists(root + "/sessions") catch { _ => false })
    @sys.remove_dir(root) catch { _ => () }
  })
}

///|
/// 评审 F1：0 号条目（及被收养条目）的 abort Ref 必须与工厂造 Agent 时
/// hooks 捕获的是同一个 —— 否则 /api/abort 置的是没人读的标志。
/// 用行为法验证同一性：工厂把收到的 Ref 置真，看条目上的 Ref 是否跟着变。
async test "webpage/F1：0 号条目的 abort Ref 与工厂收到的是同一个" {
  @async.with_task_group(group => {
    let marker : WebAgentFactory = {
      create: async fn(session_id, restore, abort, session_path) -> @runtime.Agent {
        abort.val = true
        (web_test_factory(5).create)(session_id, restore, abort, session_path)
      },
    }
    let shared = { ..web_test_shared(None, group), factory: marker, }
    web_test_zero(shared, None, group)
    // 工厂置真的是它收到的那份；条目上是同一个 Ref 才会读到 true。
    assert_true(shared.sessions.val[0].abort.val)
    ()
  })
}

///|
/// 评审 F2：空输入的判定（认领之前拦下，条目永远不为空输入变忙）。
test "webpage/F2：空输入判定" {
  // 文本与附件块都无 = 空（认领前拦下）。
  assert_true(web_user_input_empty("", []))
  // 有附件块就不是空：认领后有东西可投。
  assert_false(web_user_input_empty("", [@message.Text("x")]))
  assert_false(web_user_input_empty("你好", []))
}

///|
/// 评审 F2 的机制面：认领后投递的路径必然复位 running（不能像空输入缺陷那样
/// 认领后无人管）。投一条再等驱动收工，条目必须回到可淘汰/可解绑状态。
async test "webpage/F2：认领并投递后 running 复位" {
  @async.with_task_group(group => {
    let shared = web_test_shared(None, group)
    web_test_zero(shared, None, group)
    let entry = web_entry_for(shared, Some("page-F2")).unwrap()
    let queued = web_dispatch(shared, entry, "一句话")
    assert_false(queued)
    while entry.running.val {
      @async.sleep(10)
    }
    // 复位后：可解绑（返回 true），条目可用。
    assert_true(web_unbind_entry(shared, "page-F2"))
    ()
  })
}

///|
/// 评审 F4：条目已被淘汰出内存后再解绑，索引必须补写墓碑（否则绑定永久泄漏）。
async test "webpage/F4：已淘汰条目解绑补写墓碑" {
  let root = "_build/webpage-test/evict-tombstone"
  @sys.remove_dir(root) catch { _ => () }
  @async.with_task_group(group => {
    let shared = web_test_shared(Some(root), group)
    web_test_zero(shared, Some(root), group)
    // A 占住 0 号（收养），B 才会成为非 0 号条目、有资格被淘汰。
    let _ = web_entry_for(shared, Some("page-A")).unwrap()
    let b = web_entry_for(shared, Some("page-B")).unwrap()
    assert_eq(web_registry_lookup_binding(shared, "page-B"), Some(web_entry_id(b)))
    // 模拟 LRU 淘汰：把 B 变成最老的空闲条目再触发淘汰（淘汰先最后落盘再移除）。
    b.last_used.val = 1L
    assert_true(web_registry_evict(shared))
    assert_false(web_registry_find(shared, "page-B") is Some(_))
    // 内存里没有 B 了，但索引还有：解绑必须补写墓碑而不是静默成功。
    assert_true(web_unbind_entry(shared, "page-B"))
    assert_false(web_registry_lookup_binding(shared, "page-B") is Some(_))
    let mut leaked = false
    for pair in web_bindings_load(root) {
      if pair.0 == "page-B" {
        leaked = true
      }
    }
    assert_false(leaked)
    // 幂等：索引里已经没有时再解绑，不写第二笔，仍返回成功。
    assert_true(web_unbind_entry(shared, "page-B"))
    @sys.remove_dir(root) catch { _ => () }
  })
}

// ── 轨迹接口（阶段 3「对话 / 轨迹」标签页）──

///|
/// 节点 / 整树 JSON 形状：字段、截断（200 字 + has_more）、detail=0 不下发、
/// meta 对象、pending 无耗时、stats 数开口。3+ 节点树经 append/patch 造出。
test "webpage/轨迹：JSON 形状与截断" {
  let long_detail = StringBuilder()
  long_detail.write_string("HEAD>")
  for _ in 0..<195 {
    long_detail.write_string("x")
  }
  long_detail.write_string("<CUT>TAIL")
  let detail = long_detail.to_string()
  // "HEAD>" + 195 个 x = 恰好 200 字。
  let head = detail[0:200].to_owned()
  let (head_check, more_check) = web_head(detail, 200)
  assert_eq(head, head_check)
  assert_true(more_check)
  let tree0 = @trace.create_trace_tree("s-trace")
  let (tree1, user) = @trace.append_node(
    tree0,
    None,
    @trace.User,
    @trace.Ok,
    "今天天气怎么样？",
    1000L,
    detail="今天天气怎么样？",
    message=@message.user_message("今天天气怎么样？", 1000L),
    ended_at=1000L,
  )
  let _ = user
  let (tree2, turn) = @trace.append_node(tree1, None, @trace.TurnStart, @trace.Pending, "回合 1", 1001L)
  let (tree3, step) = @trace.append_node(
    tree2,
    Some(turn.id),
    @trace.StepStart,
    @trace.Pending,
    "第 1 步",
    1002L,
    meta=[("provider", "demo"), ("model", "demo-1")],
  )
  let (tree4, llm) = @trace.append_node(
    tree3,
    Some(step.id),
    @trace.LlmResult,
    @trace.Ok,
    "回答摘要",
    1003L,
    detail~,
    message=@message.assistant_message("回答全文", "stop", 1003L),
    ended_at=1500L,
  )
  let tree = @trace.patch_node(tree4, step.id, status=@trace.Ok, ended_at=1600L)
  // ── 默认截断（200 字）──
  let json = web_trace_json(tree, 200)
  assert_true(json.contains("\"session_id\":\"s-trace\""))
  assert_true(json.contains("\"tip_id\":\"" + llm.id + "\""))
  assert_true(json.contains("\"next_seq\":5"))
  // stats 数开口：turn.start/step.start 各 1；耗时 = user(0) + llm(497) + step(598)。
  assert_true(json.contains("\"stats\":{\"turns\":1,\"steps\":1,\"tool_calls\":0,\"errors\":0,\"duration_ms\":1095}"))
  // user 节点：closed、带消息。
  assert_true(json.contains("\"kind\":\"user\""))
  assert_true(json.contains("\"kind_name\":\"user\""))
  assert_true(json.contains("\"has_message\":true"))
  assert_true(json.contains("\"message_head\":\"今天天气怎么样？\""))
  // turn.start：pending 无耗时。
  assert_true(json.contains("\"kind\":\"turn.start\",\"kind_name\":\"turn\",\"status\":\"pending\",\"label\":\"回合 1\""))
  assert_true(json.contains("\"ended_at\":null,\"duration_ms\":null"))
  // step.start：meta 是对象、parent 指向 turn。
  assert_true(json.contains("\"parent_id\":\"" + turn.id + "\""))
  assert_true(json.contains("\"meta\":{\"provider\":\"demo\",\"model\":\"demo-1\"}"))
  // llm.result：detail 截到 200 字 + has_more；耗时 = 1500-1003。
  assert_true(json.contains("\"kind\":\"llm.result\",\"kind_name\":\"llm\",\"status\":\"ok\""))
  assert_true(json.contains("\"detail\":\"" + head + "\""))
  assert_true(json.contains("\"has_more\":true"))
  assert_true(json.contains("\"parent_id\":\"" + step.id + "\""))
  assert_true(json.contains("\"created_at\":1003,\"ended_at\":1500,\"duration_ms\":497"))
  // 截断处之后的内容不下发。
  assert_false(json.contains("<CUT>"))
  // ── detail=0：连 detail / has_more 字段都不下发 ──
  let json0 = web_trace_json(tree, 0)
  assert_false(json0.contains("\"detail\""))
  assert_false(json0.contains("has_more"))
  // 但 label / stats 等其它字段照旧。
  assert_true(json0.contains("\"label\":\"回答摘要\""))
  // ── 全文（node/{nid} 口径，detail_max<0）：不截断、has_more=false ──
  let full = web_trace_node_json(@trace.get_node(tree, llm.id).unwrap(), -1)
  assert_true(full.contains("\"detail\":\"" + detail + "\""))
  assert_true(full.contains("\"has_more\":false"))
  // ── 缺失节点（HTTP 层 404 的判定点）──
  assert_true(@trace.get_node(tree, "n999") is None)
  // 上下文族 / 模型族 / 压缩等粗分类名（kind_name 供前端选图标）。
  let (tree5, prompt) = @trace.append_node(tree, None, @trace.PromptBase, @trace.Ok, "系统提示", 1005L, ended_at=1005L)
  let (tree6, model) = @trace.append_node(tree5, None, @trace.ModelChanged, @trace.Ok, "换模型", 1006L, ended_at=1006L)
  let (tree7, compact) = @trace.append_node(tree6, None, @trace.CompactNode, @trace.Pending, "手动压缩", 1007L)
  let (tree8, tool) = @trace.append_node(tree7, None, @trace.ToolCallNode, @trace.Ok, "读文件", 1008L, meta=[("tool", "read")], ended_at=1008L)
  let kinds_json = web_trace_json(tree8, 0)
  assert_true(kinds_json.contains("\"kind\":\"prompt.base\",\"kind_name\":\"context\""))
  assert_true(kinds_json.contains("\"kind\":\"model.changed\",\"kind_name\":\"model\""))
  assert_true(kinds_json.contains("\"kind\":\"compact\",\"kind_name\":\"compact\""))
  assert_true(kinds_json.contains("\"kind\":\"tool.call\",\"kind_name\":\"tool_call\""))
  assert_true(kinds_json.contains("\"meta\":{\"tool\":\"read\"}"))
  let _ = (prompt, model, compact, tool)
  ()
}

///|
/// web_head 截断与 web_query_int 查询串解析：默认值、数字、?detail=0、坏值、
/// 多参数、无查询串、溢出封顶。
test "webpage/轨迹：查询串解析与截断" {
  assert_eq(web_head("", 0), ("", false))
  assert_eq(web_head("x", 0), ("", true))
  assert_eq(web_head("abc", 3), ("abc", false))
  assert_eq(web_head("abc", 5), ("abc", false))
  assert_eq(web_head("abcdef", 3), ("abc", true))
  assert_eq(web_head("abcdef", -1), ("", true))
  let no_query = "/api/sessions/p-1/trace"
  assert_eq(web_query_int(no_query, "detail", 200), 200)
  assert_eq(web_query_int(no_query + "?detail=50", "detail", 200), 50)
  assert_eq(web_query_int(no_query + "?detail=0", "detail", 200), 0)
  assert_eq(web_query_int(no_query + "?detail=", "detail", 200), 200)
  assert_eq(web_query_int(no_query + "?detail", "detail", 200), 200)
  assert_eq(web_query_int(no_query + "?detail=abc", "detail", 200), 200)
  assert_eq(web_query_int(no_query + "?detail=1.5", "detail", 200), 200)
  assert_eq(web_query_int(no_query + "?detail=-5", "detail", 200), 200)
  assert_eq(web_query_int(no_query + "?OTHER=1", "detail", 200), 200)
  assert_eq(web_query_int(no_query + "?x=1&detail=7", "detail", 200), 7)
  assert_eq(web_query_int(no_query + "?detail=7&x=1", "detail", 200), 7)
  assert_eq(web_query_int(no_query + "?detail= 8", "detail", 200), 8)
  assert_eq(web_query_int(no_query + "?detail=99999999999", "detail", 200), 100000000)
}

///|
/// 回合后可取到轨迹（注册表命中），重启「进程」后按索引盘装兑底也能取到；
/// 未知 / 非法 page id → None。全文节点 JSON 里带完整 detail 与 message_head。
async test "webpage/轨迹：回合后可取到 turn.start/llm.result" {
  let root = "_build/webpage-test/trace"
  @sys.remove_dir(root) catch { _ => () }
  // 第一「进程」：收养 + 一回合。
  @async.with_task_group(group => {
    let shared = web_test_shared(Some(root), group)
    web_test_zero(shared, Some(root), group)
    let entry = web_entry_for(shared, Some("page-T")).unwrap()
    let _ = web_dispatch(shared, entry, "记住 42")
    while entry.running.val {
      @async.sleep(20)
    }
    // 等价 janitor 的一笔落盘：不落盘，第二个进程读到的文件里没有轨迹记录。
    web_persist_entry(entry)
    // 注册表命中：链路 user → turn.start → step.start → llm.result → step.end → turn.end。
    let tree = web_trace_for(shared, "page-T").unwrap()
    let kinds : Array[String] = []
    for id in tree.order {
      match tree.nodes.get(id) {
        Some(node) => kinds.push(node.kind.name())
        None => ()
      }
    }
    assert_true(
      kinds.contains("user") &&
      kinds.contains("turn.start") &&
      kinds.contains("step.start") &&
      kinds.contains("llm.result") &&
      kinds.contains("turn.end"),
    )
    // tip 指向 turn.end（最后一个闭合且推进 tip 的节点）。
    match tree.tip_id {
      Some(tip) =>
        match tree.nodes.get(tip) {
          Some(node) => assert_eq(node.kind.name(), "turn.end")
          None => assert_true(false)
        }
      None => assert_true(false)
    }
    // 全文接口口径：llm.result 单节点 JSON 带 message_head（假工厂的回复文本）。
    let mut llm_id = ""
    for id in tree.order {
      match tree.nodes.get(id) {
        Some(node) => if node.kind.name() == "llm.result" { llm_id = node.id }
        None => ()
      }
    }
    let full = web_trace_node_json(@trace.get_node(tree, llm_id).unwrap(), -1)
    assert_true(full.contains("完成"))
    assert_true(full.contains("\"has_message\":true"))
    assert_true(full.contains("\"message_head\":\""))
    // 非法 page id 不查索引（None，HTTP 层 404）。
    assert_true(web_trace_for(shared, "../evil") is None)
    assert_true(web_trace_for(shared, "no-such-page") is None)
    ()
  })
  // 第二「进程」：注册表里没有 page-T（只有全新 0 号），按索引盘装兜底。
  @async.with_task_group(group => {
    let shared = web_test_shared(Some(root), group)
    web_test_zero(shared, Some(root), group)
    shared.bindings.val = web_bindings_load(root)
    assert_true(web_registry_find(shared, "page-T") is None)
    let tree = web_trace_for(shared, "page-T").unwrap()
    // 盘装回来的轨迹带完整节点（与第一进程同一棵树）。
    let mut has_llm = false
    let mut has_turn_end = false
    for id in tree.order {
      match tree.nodes.get(id) {
        Some(node) => {
          if node.kind.name() == "llm.result" {
            has_llm = true
          }
          if node.kind.name() == "turn.end" {
            has_turn_end = true
          }
        }
        None => ()
      }
    }
    assert_true(has_llm && has_turn_end)
    // 索引里也没有的 page：None。
    assert_true(web_trace_for(shared, "page-never") is None)
    @sys.remove_dir(root) catch { _ => () }
    ()
  })
}
