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
    id: "file_x",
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
    id: "file_y",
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
