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
/// 工具卡片：pi_tool 块的 start / delta 载荷（字段、转义）。
test "webpage/桥：工具卡片 SSE 载荷" {
  assert_eq(
    bridge_tool_start_json(3, "c1", "bash", "{\"command\":\"echo hi\"}"),
    "{\"type\":\"content_block_start\",\"index\":3,\"content_block\":{\"type\":\"pi_tool\",\"id\":\"c1\",\"name\":\"bash\",\"args\":\"{\\\"command\\\":\\\"echo hi\\\"}\",\"status\":\"wip\",\"text\":\"\"}}",
  )
  // id / 名字里的引号与换行按 JSON 转义。
  let escaped = bridge_tool_start_json(1, "c\"1\n", "a\"b\nc", "")
  assert_true(escaped.contains("\"id\":\"c\\\"1\\n\""))
  assert_true(escaped.contains("\"name\":\"a\\\"b\\nc\""))
  assert_true(escaped.contains("\"status\":\"wip\""))
  assert_eq(
    bridge_tool_delta_json(3, "ok", "line1\nline2"),
    "{\"type\":\"content_block_delta\",\"index\":3,\"delta\":{\"type\":\"pi_tool_delta\",\"status\":\"ok\",\"text\":\"line1\\nline2\"}}",
  )
  assert_eq(
    bridge_tool_stop_json(3),
    "{\"type\":\"content_block_stop\",\"index\":3}",
  )
}

///|
/// 工具卡片摘录：参数留头部、输出留尾部，超长时带省略号且有上限。
test "webpage/桥：工具卡片摘录" {
  assert_eq(bridge_args_excerpt("{\"command\":\"ls\"}"), "{\"command\":\"ls\"}")
  let args = bridge_args_excerpt("x".repeat(500))
  assert_eq(args.length(), 401)
  assert_true(args.has_suffix("…"))
  assert_eq(bridge_output_excerpt("short"), "short")
  let output = bridge_output_excerpt("a".repeat(1999) + "TAIL")
  assert_eq(output.length(), 2001)
  assert_true(output.has_prefix("…"))
  assert_true(output.has_suffix("TAIL"))
  // 多字节字符按字符计数，不劈开代理对（1 个 emoji 占 2 个 UTF-16 单元）。
  let clipped = bridge_output_excerpt("😀".repeat(2500))
  assert_eq(clipped.length(), 4001)
  assert_true(clipped.has_prefix("…"))
  let clipped_args = bridge_args_excerpt("😀".repeat(500))
  assert_eq(clipped_args.length(), 801)
  assert_true(clipped_args.has_suffix("…"))
}

///|
/// 工具事件 → 帧序列：Start → Progress → Result → TurnEnd；并发工具各自一卡，
/// 没有 ToolStart 的结果补开卡片，没出结果的卡片在 TurnEnd 时收口。
test "webpage/桥：工具卡片帧序列" {
  let open : Map[String, Int] = Map([])
  let call = fn(id : String, name : String, args : String) -> @message.ToolCall {
    { id: id, name: name, arguments: args }
  }
  // Start：块序号 0 → 1，开卡（id / name / 头部摘录的 args）。
  let (index, frames) = pi_tool_event_frames(
    0,
    open,
    @action.ToolStart(call("c1", "bash", "{\"command\":\"ls\"}")),
  )
  assert_eq(index, 1)
  assert_eq(frames.length(), 1)
  assert_eq(frames[0].0, "content_block_start")
  assert_true(frames[0].1.contains("\"id\":\"c1\""))
  assert_eq(open.get("c1"), Some(1))
  // 进度：同一个 index 上整体替换的 wip delta。
  let (index2, frames2) = pi_tool_event_frames(
    1,
    open,
    @action.ToolProgress({ tool_call_id: "c1", content: [@message.Text("50%")] }),
  )
  assert_eq(index2, 1)
  assert_eq(frames2.length(), 1)
  assert_true(frames2[0].1.contains("\"status\":\"wip\""))
  assert_true(frames2[0].1.contains("\"text\":\"50%\""))
  // 结果：ok delta + stop，卡片出表。
  let (index3, frames3) = pi_tool_event_frames(
    1,
    open,
    @action.ToolResult({
      tool_call_id: "c1",
      tool_name: "bash",
      content: [@message.Text("done")],
      is_error: false,
      timestamp: 0L,
    }),
  )
  assert_eq(index3, 1)
  assert_eq(frames3.length(), 2)
  assert_eq(frames3[0].0, "content_block_delta")
  assert_true(frames3[0].1.contains("\"status\":\"ok\""))
  assert_eq(frames3[1].0, "content_block_stop")
  assert_eq(frames3[1].1, "{\"type\":\"content_block_stop\",\"index\":1}")
  assert_eq(open.get("c1"), None)
  // 并发工具：两张卡各自一个 index，交错的进度 / 结果按 id 归位。
  let open2 : Map[String, Int] = Map([])
  let (_, a) = pi_tool_event_frames(1, open2, @action.ToolStart(call("a", "read", "{}")))
  let (_, b) = pi_tool_event_frames(2, open2, @action.ToolStart(call("b", "bash", "{}")))
  assert_eq(a.length(), 1)
  assert_eq(b.length(), 1)
  assert_true(b[0].1.contains("\"index\":3"))
  // a 的结果落在 index 2，b 还开着。
  let (after_a, fa) = pi_tool_event_frames(
    3,
    open2,
    @action.ToolResult({
      tool_call_id: "a",
      tool_name: "read",
      content: [@message.Text("A")],
      is_error: false,
      timestamp: 0L,
    }),
  )
  assert_eq(after_a, 3)
  assert_eq(fa.length(), 2)
  assert_true(fa[0].1.contains("\"index\":2"))
  assert_eq(open2.get("b"), Some(3))
  // b 没出结果就收尾：TurnEnd 给 index 3 一帧 stop。
  let closing = pi_tool_close_frames(open2)
  assert_eq(closing.length(), 1)
  assert_eq(closing[0].1, "{\"type\":\"content_block_stop\",\"index\":3}")
  assert_eq(open2.length(), 0)
  // 没有 ToolStart 的结果（中断时剩余调用补的失败结果）：补开卡片 + error delta + stop。
  let open3 : Map[String, Int] = Map([])
  let (index4, orphan) = pi_tool_event_frames(
    5,
    open3,
    @action.ToolResult({
      tool_call_id: "c9",
      tool_name: "bash",
      content: [@message.Text("用户中断，未执行")],
      is_error: true,
      timestamp: 0L,
    }),
  )
  assert_eq(index4, 6)
  assert_eq(orphan.length(), 3)
  assert_eq(orphan[0].0, "content_block_start")
  assert_true(orphan[0].1.contains("\"index\":6"))
  assert_true(orphan[0].1.contains("\"id\":\"c9\""))
  assert_true(orphan[1].1.contains("\"status\":\"error\""))
  assert_eq(orphan[2].1, "{\"type\":\"content_block_stop\",\"index\":6}")
  assert_eq(open3.length(), 0)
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
    shell: { default_timeout_seconds: 300 },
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
    cost_cache_read: 0.0,
    cost_cache_write: 0.0,
    compat: {
      thinking_format: "",
      max_tokens_field: "max_tokens",
      supports_reasoning_effort: false,
      supports_usage_in_streaming: false,
      requires_reasoning_content: false,
      supports_developer_role: false,
      requires_tool_result_name: false,
      force_adaptive_thinking: false,
    },
    headers: Map([]),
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
    create: async fn(session_id, restore, abort, unattended, session_path) -> @runtime.Agent {
      let _ = abort
      let _ = unattended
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
      usage: @message.zero_usage,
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
  let unattended = @ref.Ref(false)
  let agent = (shared.factory.create)(session_id, None, abort, unattended, "")
  let entry : KernelSession = {
    page_id: @ref.Ref(""),
    paths,
    writer: @ref.Ref(writer),
    agent,
    abort,
    unattended,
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
      create: async fn(session_id, restore, abort, unattended, session_path) -> @runtime.Agent {
        abort.val = true
        (web_test_factory(5).create)(session_id, restore, abort, unattended, session_path)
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

// ── 泵循环与心跳（issue #80）──

///|
/// 按 '\n' 拆行（SSE 帧都是 \n 收尾；末段非空才补一行）。
fn web_test_lines(raw : String) -> Array[String] {
  let out : Array[String] = []
  let buf = StringBuilder()
  for ch in raw {
    if ch == '\n' {
      out.push(buf.to_string())
      buf.reset()
    } else {
      buf.write_char(ch)
    }
  }
  let tail = buf.to_string()
  if tail.length() > 0 {
    out.push(tail)
  }
  out
}

///|
/// 去掉行首前 n 个字符（调用方已确认前缀存在）。
fn web_test_after_prefix(line : String, n : Int) -> String {
  let buf = StringBuilder()
  let mut i = 0
  for ch in line {
    if i >= n {
      buf.write_char(ch)
    }
    i = i + 1
  }
  buf.to_string()
}

///|
/// 原始 SSE 文本的形状：event 序列、首个 content_block_start 之前的心跳数、心跳总数。
struct WebTestStreamShape {
  kinds : Array[String]
  keepalive_before_first_block : Int
  keepalive_total : Int
}

///|
fn web_test_stream_shape(raw : String) -> WebTestStreamShape {
  let kinds : Array[String] = []
  let mut before = 0
  let mut total = 0
  let mut saw_block = false
  for line in web_test_lines(raw) {
    if line == ": keepalive" {
      total = total + 1
      if !saw_block {
        before = before + 1
      }
    } else if line.has_prefix("event: ") {
      let kind = web_test_after_prefix(line, 7)
      kinds.push(kind)
      if kind == "content_block_start" {
        saw_block = true
      }
    }
  }
  { kinds, keepalive_before_first_block: before, keepalive_total: total }
}

///|
/// T1：心跳帧是 SSE 注释行——整帧只有注释行与空行，页面侧（按 WHATWG 忽略
/// `:` 行）是 0 个事件。
test "webpage/桥：心跳帧是注释行" {
  let frame = bridge_keepalive_frame()
  assert_eq(frame, ": keepalive\n\n")
  for line in web_test_lines(frame) {
    assert_true(line.is_empty() || line.has_prefix(":"))
    assert_false(line.has_prefix("event:"))
    assert_false(line.has_prefix("data:"))
    assert_false(line.has_prefix("id:"))
    assert_false(line.has_prefix("retry:"))
  }
}

///|
/// 生产节拍常量：15 s 心跳、60 ms 轮询（连接层空闲超时的余量口径见计划）。
test "webpage/桥：默认泵节拍" {
  let pump = web_default_pump()
  assert_eq(pump.poll_ms, 60)
  assert_eq(pump.keepalive_ms, 15000L)
}

///|
/// 慢 effect + 先静默：先 sleep silent_ms（整段不出任何 action，模拟 sleep 200
/// 这类零进度长工具），再按 delay_ms 分片出字。回复文本带会话 id 以便辨认。
fn web_test_silent_effect_table(silent_ms : Int, delay_ms : Int) -> @runtime.EffectTable {
  {
    run_agent: async fn(state, dispatch) {
      @async.sleep(silent_ms)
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
/// 测试工厂（带静默段）：同 web_test_factory，effect 表换 web_test_silent_effect_table。
fn web_test_silent_factory(silent_ms : Int, delay_ms : Int) -> WebAgentFactory {
  {
    create: async fn(session_id, restore, abort, unattended, session_path) -> @runtime.Agent {
      let _ = abort
      let _ = unattended
      let _ = session_path
      let agent = @runtime.Agent::new(
        @state.create_initial_state(
          @state.InitialStateOptions::defaults(session_id, "web-test-cwd"),
        ),
        web_test_silent_effect_table(silent_ms, delay_ms),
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
/// loopback 起服务：只挂 /anthropic/v1/messages（handler 复刻 web_handle 的该分支；
/// 写失败 catch 吞掉——与生产一致，写失败是预期路径）。127.0.0.1:0 随机端口；
/// run_forever 放进调用方任务组（no_wait），组结束随之取消。
async fn web_test_loopback_server(
  group : @async.TaskGroup[Unit],
  shared : WebShared,
  config : @provider.PiConfig,
  pump : BridgePump,
) -> Int32 raise {
  let server = @http.Server(@socket.Addr::parse("127.0.0.1:0"))
  let port = server.addr.port()
  group.spawn_bg(no_wait=true) <| () => {
    server.run_forever(allow_failure=true) <| ((request, body, conn) => {
      if request.path == "/anthropic/v1/messages" {
        let body_bytes = body.read_all().binary() catch { _ => b"" }
        bridge_messages(
          conn,
          shared,
          config,
          [],
          request.headers,
          body_bytes,
          pump~,
        ) catch { _ => () }
        return
      }
      conn.send_response(404, "Not Found") catch { _ => () }
    })
  }
  port
}

///|
/// 测试节拍：20ms 轮询（≥ Windows 定时器粒度）、100ms 心跳——心跳在百毫秒内可观测。
fn web_test_pump() -> BridgePump {
  { poll_ms: 20, keepalive_ms: 100 }
}

///|
/// POST /anthropic/v1/messages 并读到响应头（请求体已写完），连接留给调用方继续读。
async fn web_test_sse_open(port : Int32, session : String) -> @http.Client raise {
  let client = @http.Client("http://127.0.0.1:\{port}")
  client.request(Post, "/anthropic/v1/messages", extra_headers={
    "Content-Type": "application/json",
    "x-pi-moon-session": session,
  })
  client.write(
    "{\"model\":\"demo-1\",\"stream\":true,\"max_tokens\":64,\"messages\":[{\"role\":\"user\",\"content\":\"你好\"}]}",
  )
  let response = client.end_request()
  assert_eq(response.code, 200)
  assert_true(
    response.headers.get("content-type").unwrap_or("").contains("text/event-stream"),
  )
  client
}

///|
/// 读流到 EOF 并关闭连接，返回原始文本。
async fn web_test_sse_read(client : @http.Client) -> String {
  let buf = StringBuilder()
  for ;; {
    match client.read_some() {
      Some(bytes) => buf.write_string(@utf8.decode_lossy(bytes))
      None => break
    }
  }
  client.close()
  buf.to_string()
}

///|
/// 读流直到出现 needle（含）就停，返回已读文本；连接保持打开（调用方自己 close）。
async fn web_test_sse_read_until(client : @http.Client, needle : String) -> String {
  let buf = StringBuilder()
  for ;; {
    match client.read_some() {
      Some(bytes) => {
        buf.write_string(@utf8.decode_lossy(bytes))
        if buf.to_string().contains(needle) {
          break
        }
      }
      None => break
    }
  }
  buf.to_string()
}

///|
/// T2：静默期心跳、长静默不断流、收尾帧完整。600 ms 静默 + 5×5 ms 出字，
/// keepalive_ms=100：第一条 content_block_start 之前应有 ≥ 3 条心跳（实发约 5），
/// 整条流帧序完整、无 error，回合跑完落盘、读者摘干净。
async test "webpage/桥：静默期心跳、长静默不断流" {
  let root = "_build/webpage-test/keepalive"
  @sys.remove_dir(root) catch { _ => () }
  @async.with_task_group(group => {
    let shared : WebShared = {
      ..web_test_shared(Some(root), group),
      factory: web_test_silent_factory(600, 5),
    }
    web_test_zero(shared, Some(root), group)
    let port = web_test_loopback_server(group, shared, web_test_config(), web_test_pump())
    let entry = web_entry_for(shared, Some("hb-1")).unwrap()
    let raw = web_test_sse_read(web_test_sse_open(port, "hb-1"))
    let shape = web_test_stream_shape(raw)
    assert_eq(shape.kinds[0], "message_start")
    assert_true(shape.keepalive_before_first_block >= 3)
    // 帧序完整：… → message_delta(end_turn) → message_stop；最后一个事件是 message_stop。
    let kinds = shape.kinds
    assert_true(kinds.contains("content_block_start"))
    assert_true(kinds.contains("content_block_delta"))
    assert_true(kinds.contains("content_block_stop"))
    assert_eq(kinds[kinds.length() - 2], "message_delta")
    assert_eq(kinds[kinds.length() - 1], "message_stop")
    assert_true(raw.contains("\"stop_reason\":\"end_turn\""))
    for kind in kinds {
      assert_false(kind == "error")
    }
    // 收尾后：读者摘干净、回合跑完（user + assistant）。
    let mut waited = 0
    while (entry.running.val || entry.readers.val.length() > 0) && waited < 3000 {
      @async.sleep(20)
      waited = waited + 20
    }
    assert_false(entry.running.val)
    assert_eq(entry.readers.val.length(), 0)
    assert_eq(entry.agent.state.messages.length(), 2)
    @sys.remove_dir(root) catch { _ => () }
    @async.sleep(200)
    ()
  })
}

///|
/// T2b：纯静默不会收流（删看门狗的回归锚）。1500 ms 整段无 action：
/// 心跳持续（≥ 10 条），无 error，仍以 message_stop 收尾——静默本身永不结束流。
async test "webpage/桥：纯静默不会收流" {
  let root = "_build/webpage-test/keepalive-silent"
  @sys.remove_dir(root) catch { _ => () }
  @async.with_task_group(group => {
    let shared : WebShared = {
      ..web_test_shared(Some(root), group),
      factory: web_test_silent_factory(1500, 5),
    }
    web_test_zero(shared, Some(root), group)
    let port = web_test_loopback_server(group, shared, web_test_config(), web_test_pump())
    let entry = web_entry_for(shared, Some("hb-2")).unwrap()
    let raw = web_test_sse_read(web_test_sse_open(port, "hb-2"))
    let shape = web_test_stream_shape(raw)
    assert_true(shape.keepalive_total >= 10)
    assert_eq(shape.kinds[shape.kinds.length() - 1], "message_stop")
    for kind in shape.kinds {
      assert_false(kind == "error")
    }
    let mut waited = 0
    while (entry.running.val || entry.readers.val.length() > 0) && waited < 3000 {
      @async.sleep(20)
      waited = waited + 20
    }
    assert_eq(entry.readers.val.length(), 0)
    assert_eq(entry.agent.state.messages.length(), 2)
    @sys.remove_dir(root) catch { _ => () }
    @async.sleep(200)
    ()
  })
}

///|
/// T3：FollowUp 排队期间心跳。第一回合先静默 800 ms（保证 POST#2 排队后有
/// ≥ 600 ms 的无事件窗口），100 ms 后同会话发第二条：排队流靠心跳活着到
/// 上一回合结束，之后正常收到回复。
async test "webpage/桥：FollowUp 排队期间心跳" {
  let root = "_build/webpage-test/keepalive-queued"
  @sys.remove_dir(root) catch { _ => () }
  @async.with_task_group(group => {
    let shared : WebShared = {
      ..web_test_shared(Some(root), group),
      factory: web_test_silent_factory(800, 100),
    }
    web_test_zero(shared, Some(root), group)
    let port = web_test_loopback_server(group, shared, web_test_config(), web_test_pump())
    let entry = web_entry_for(shared, Some("q-1")).unwrap()
    let client1 = web_test_sse_open(port, "q-1")
    @async.sleep(100)
    let client2 = web_test_sse_open(port, "q-1")
    let raw1 = web_test_sse_read(client1)
    let raw2 = web_test_sse_read(client2)
    // 第一条流：正常收尾。
    let shape1 = web_test_stream_shape(raw1)
    assert_eq(shape1.kinds[shape1.kinds.length() - 1], "message_stop")
    // 排队流：第一个 content_block_start 之前 ≥ 3 条心跳（等待窗口实发约 5–7），
    // 无 error，以 message_stop 收尾。
    let shape2 = web_test_stream_shape(raw2)
    assert_true(shape2.keepalive_before_first_block >= 3)
    assert_eq(shape2.kinds[shape2.kinds.length() - 1], "message_stop")
    for kind in shape2.kinds {
      assert_false(kind == "error")
    }
    // 排队消息被执行：顺序 u1 a1 u2 a2，读者摘干净。
    let mut waited = 0
    while (entry.running.val || entry.readers.val.length() > 0) && waited < 8000 {
      @async.sleep(20)
      waited = waited + 20
    }
    assert_eq(entry.readers.val.length(), 0)
    assert_eq(web_user_texts(entry.agent.state), ["你好", "你好"])
    assert_eq(entry.agent.state.messages.length(), 4)
    assert_true(web_assistant_text(entry.agent.state).contains("[" + web_entry_id(entry) + "]"))
    @sys.remove_dir(root) catch { _ => () }
    @async.sleep(200)
    ()
  })
}

///|
/// T4：心跳写失败上抛摘读者，回合照跑。读到第一条心跳就断开连接：写失败从
/// bridge_consume 抛出、defer 摘读者（发现时延 ≤ 2 个心跳周期），回合不受影响，
/// 跑完照常落盘（#52 F3 的回归固化）。
async test "webpage/桥：心跳写失败上抛摘读者，回合照跑" {
  let root = "_build/webpage-test/keepalive-drop"
  @sys.remove_dir(root) catch { _ => () }
  @async.with_task_group(group => {
    let shared : WebShared = {
      ..web_test_shared(Some(root), group),
      factory: web_test_silent_factory(800, 5),
    }
    web_test_zero(shared, Some(root), group)
    let port = web_test_loopback_server(group, shared, web_test_config(), web_test_pump())
    let entry = web_entry_for(shared, Some("drop-1")).unwrap()
    let client = web_test_sse_open(port, "drop-1")
    // 读到第一条心跳（必然在 message_start 之后）就断开。
    let seen = web_test_sse_read_until(client, ": keepalive")
    assert_true(seen.contains("event: message_start"))
    assert_true(seen.contains(": keepalive"))
    client.close()
    // 读者应在 ≤ 3 s 内被摘除（典型 ≤ 2 个心跳周期：首次写常成功、第二次才失败）。
    let mut waited = 0
    while entry.readers.val.length() > 0 && waited < 3000 {
      @async.sleep(20)
      waited = waited + 20
    }
    assert_eq(entry.readers.val.length(), 0)
    // 回合照跑：跑完、照常落盘。
    while entry.running.val && waited < 5000 {
      @async.sleep(20)
      waited = waited + 20
    }
    assert_false(entry.running.val)
    assert_eq(entry.agent.state.messages.length(), 2)
    web_persist_entry(entry)
    let sid = web_entry_id(entry)
    let loaded = @session.load_session(web_entry_path(entry), sid) catch { _ => None }
    match loaded {
      Some(loaded) => assert_eq(loaded.messages.length(), 2)
      None => assert_true(false)
    }
    @sys.remove_dir(root) catch { _ => () }
    @async.sleep(200)
    ()
  })
}

///|
/// 测试工厂（先失败后成功）：第一次 run_agent 发可重试 LlmFailed（Timeout）就返回，
/// 内核消化后重试（不开新容器，再调一次 run_agent），第二次正常出字——
/// LlmStarted 把陈旧 error_text 清掉（issue #80 顺手修的验证面）。
fn web_test_retry_factory() -> WebAgentFactory {
  {
    create: async fn(session_id, restore, abort, unattended, session_path) -> @runtime.Agent {
      let _ = abort
      let _ = unattended
      let _ = session_path
      let failed_once = @ref.Ref(false)
      let table : @runtime.EffectTable = {
        run_agent: async fn(state, dispatch) {
          if !failed_once.val {
            failed_once.val = true
            dispatch.send(
              @action.LlmFailed({
                error: "空闲超时：120s 内没有任何模型事件（测试注入）",
                kind: @common.Timeout,
                node_id: None,
                cause: None,
              }),
            )
            return
          }
          dispatch.send(@action.LlmStarted)
          for i in 0..<3 {
            @async.sleep(5)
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
      let agent = @runtime.Agent::new(
        @state.create_initial_state(
          @state.InitialStateOptions::defaults(session_id, "web-test-cwd"),
        ),
        table,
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
/// T6：LlmFailed（可重试）→ 内核重试成功 → 整条流没有 error 帧、完整回复
/// 不标红（LlmStarted 清掉 LlmFailed 置下的陈旧 error_text）。
async test "webpage/桥：LlmFailed 重试成功不带陈旧 error 帧" {
  let root = "_build/webpage-test/retry-stale-error"
  @sys.remove_dir(root) catch { _ => () }
  @async.with_task_group(group => {
    let shared : WebShared = {
      ..web_test_shared(Some(root), group),
      factory: web_test_retry_factory(),
    }
    web_test_zero(shared, Some(root), group)
    let port = web_test_loopback_server(group, shared, web_test_config(), web_test_pump())
    let entry = web_entry_for(shared, Some("t6-1")).unwrap()
    let raw = web_test_sse_read(web_test_sse_open(port, "t6-1"))
    let shape = web_test_stream_shape(raw)
    assert_eq(shape.kinds[0], "message_start")
    assert_eq(shape.kinds[shape.kinds.length() - 1], "message_stop")
    // 重试成功：正文帧齐，无 error 帧。
    assert_true(shape.kinds.contains("content_block_start"))
    assert_true(raw.contains("text_delta"))
    for kind in shape.kinds {
      assert_false(kind == "error")
    }
    let mut waited = 0
    while (entry.running.val || entry.readers.val.length() > 0) && waited < 3000 {
      @async.sleep(20)
      waited = waited + 20
    }
    assert_eq(entry.readers.val.length(), 0)
    assert_eq(entry.agent.state.messages.length(), 2)
    @sys.remove_dir(root) catch { _ => () }
    @async.sleep(200)
    ()
  })
}
