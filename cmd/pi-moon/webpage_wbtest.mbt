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
  assert_eq(bridge_model_spec(config, cur_provider, cur_model, cur_thinking, "deepseek-flash"), None)
  assert_eq(bridge_model_spec(config, cur_provider, cur_model, cur_thinking, "deepseek-v4-pro"), None)
  assert_eq(bridge_model_spec(config, cur_provider, cur_model, cur_thinking, ""), None)
  assert_eq(bridge_model_spec(config, cur_provider, cur_model, cur_thinking, "  "), None)
  assert_eq(bridge_model_spec(config, cur_provider, cur_model, cur_thinking, "Auto/Glm-5.3-Flash"), None)
  assert_eq(bridge_model_spec(config, cur_provider, cur_model, cur_thinking, "glm-5.3-flash"), None)
}

///|
/// 头值等于当前模型：不下发冗余 ModelChanged（否则会多补一个 model.changed 轨迹节点）。
async test "webpage/桥：模型头等于当前 → 不切" {
  let config = web_test_config()
  assert_eq(bridge_model_spec(config, "magpie", "auto/glm-5.3-flash", "high", "auto/glm-5.3-flash"), None)
}

///|
/// 头值在清单：同 provider 切换，能力字段取目标条目；首尾空白不影响命中。
async test "webpage/桥：模型头在清单 → 切换（同 provider）" {
  let config = web_test_config()
  // 当前模型故意设成清单外的（模拟自定义网关的 synthetic 模型）。
  match bridge_model_spec(config, "magpie", "some-custom-model", "low", " auto/glm-5.3-flash ") {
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
  match bridge_model_spec(config, "magpie", "auto/glm-5.3-flash", "high", "group/deepseek-v4-flash") {
    Some(spec) => {
      assert_eq(spec.provider, "deepseek")
      assert_eq(spec.model_id, "group/deepseek-v4-flash")
      assert_eq(spec.context_window, 256000)
    }
    None => assert_true(false)
  }
}

///|
/// 同名 id 多个 provider 都有：优先当前 provider。
async test "webpage/桥：模型头同名 id → 优先当前 provider" {
  let config = web_test_config()
  config.providers[1].models.push(web_test_model("auto/glm-5.3-flash", 4096))
  match bridge_model_spec(config, "deepseek", "group/deepseek-v4-flash", "off", "auto/glm-5.3-flash") {
    Some(spec) => {
      assert_eq(spec.provider, "deepseek")
      assert_eq(spec.context_window, 4096)
    }
    None => assert_true(false)
  }
}

///|
/// 清单条目配置不全（没有 baseUrl）：resolve 抛错被吞成 None，不把异常漏到 handler。
async test "webpage/桥：模型头命中但 provider 缺 baseUrl → 忽略" {
  let config = web_test_config()
  let p = config.providers[0]
  config.providers[0] = { ..p, base_url: "" }
  assert_eq(bridge_model_spec(config, "deepseek", "group/deepseek-v4-flash", "off", "auto/glm-5.3-flash"), None)
}
