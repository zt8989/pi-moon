// Anthropic /messages 协议桥：把 chat-demo 页面的 Anthropic 形状请求
// 接到 pi-moon 内核（agent 的 action 环）上。
//
// 页面协议（见 web/chat-demo/src/services/api/client.ts）：
//   GET    /models                  → 模型清单（页面启动时校验 key / 拉取列表）
//   POST   /anthropic/v1/messages   → SSE 流式对话（message_start → … → message_stop）
//   POST   /anthropic/v1/files      → 附件上传（multipart，字段 file）
//   DELETE /anthropic/v1/files/{id} → 删附件
//
// 桥的职责（内核会话是真相）：
//   - messages 数组里只取**最后一条 user 输入**投给 agent（内核自己的会话、
//     工具循环、压缩、落盘全部保留；页面历史不进内核）。
//   - user 输入的附件块（file_id 引用）还原成本地附件（图片 → Image data URL，
//     文本 → 拼进正文；PDF 暂以文本占位提示）。
//   - agent 的 action 流（observe 回调）实时翻译成 Anthropic SSE 事件写回连接。
//   - x-pi-moon-model / x-pi-moon-provider / x-pi-moon-thinking / x-pi-moon-search
//     请求头切换内核模型（同名 id 可用 provider 头消歧）、思考档位与工具开关。
//     模型头只在内核清单（GET /models 同源）里命中才切，否则忽略（issue #49）；
//     思考头按目标模型公布的档位校验，不在档位里则忽略并打一行 stderr；
//     search 头暂忽略。
//   - x-pi-moon-session 请求头把页面会话绑到对应的内核会话（每个页面会话一个
//     内核 Agent，issue #38；首现新建即 #37）；连接只是日志读者，断开不影响
//     后台回合（绑定与注册表见 webpage_session.mbt）。
//
// 线程模型：run_forever 为每个连接跑独立 task；/messages 的处理一直占着这条
// 连接写 SSE，各条目的回合在各自驱动任务里推进，janitor 定期落盘
// （见 webpage_server.mbt / webpage_session.mbt），读者按游标从条目日志里取事件。

///|
/// 一个已上传的附件（页面 Files API 的内存存储；进程重启即失效）。
struct WebFile {
  name : String
  mime : String
  kind : String // "image" | "pdf" | "text"
  data : Bytes
}

///|
/// 附件表：file_id → 文件。
struct FileStore {
  files : @ref.Ref[Map[String, WebFile]]
}

///|
let file_store : FileStore = { files: @ref.Ref({}) }

///|
/// content-type → 附件类别。
fn web_file_kind(mime : String) -> String {
  if mime.has_prefix("image/") {
    return "image"
  }
  if mime == "application/pdf" {
    return "pdf"
  }
  "text"
}

///|
/// Anthropic SSE 一帧：`event: <type>\ndata: <json>\n\n`。
fn bridge_frame(event_type : String, json : String) -> String {
  "event: " + event_type + "\ndata: " + json + "\n\n"
}

///|
/// Anthropic 错误体。
fn bridge_error_body(message : String) -> String {
  "{\"error\":{\"type\":\"api_error\",\"message\":" + bridge_q(message) + "}}"
}

///|
/// 发一条错误响应（非流式错误，页面按 HTTP 状态 + error.message 处理）。
async fn bridge_fail(
  conn : @http.ServerConnection,
  status : Int32,
  reason : String,
  message : String,
) -> Unit raise {
  conn.send_response(status, reason, extra_headers={
    "Content-Type": "application/json",
  })
  conn.write_string(bridge_error_body(message))
  conn.end_response()
}

///|
/// 思考档位全集（内核 CLI --thinking 的取值域；web_thinking_levels 的推导顺序）。
let web_all_thinking_levels : Array[String] = [
  "off", "minimal", "low", "medium", "high", "xhigh", "max",
]

///|
/// 一个模型对外公布的思考档位（GET /models 的 thinking_levels；页面据此显示
/// 二级菜单）。
///
/// reasoning=false → 空列表（内核 apply_thinking 对这类模型整体无效，无档可言）；
/// thinking_level_map 非空 → 只列映射里值非 null 的档位（显式 null = 该档不支持），
/// 顺序按全集过滤；映射为空 → 全档位（内核「无键原样发」的口径）。
fn web_thinking_levels(model : @provider.PiModelInfo) -> Array[String] {
  if !model.reasoning {
    return []
  }
  if model.thinking_level_map.is_empty() {
    return web_all_thinking_levels
  }
  let out : Array[String] = []
  for level in web_all_thinking_levels {
    match model.thinking_level_map.get(level) {
      Some(Some(_)) => out.push(level)
      _ => ()
    }
  }
  out
}

///|
/// (provider, model_id) → 该条目的思考档位；清单里找不到（自定义网关的 synthetic
/// 回落）时按「reasoning + 空映射」处理 → 全档位（与内核清单外原样发的宽容口径一致）。
fn web_thinking_levels_of(
  config : @provider.PiConfig,
  provider_name : String,
  model_id : String,
) -> Array[String] {
  for provider in config.providers {
    if provider.name == provider_name {
      for model in provider.models {
        if model.id == model_id {
          return web_thinking_levels(model)
        }
      }
    }
  }
  web_all_thinking_levels
}

///|
/// GET /models 的 default_thinking：该页面会话绑定的内核会话当前思考档位；
/// 没绑过 → 0 号的（与 web_default_model 同构，见 webpage_session.mbt）。
fn web_default_thinking(shared : WebShared, session_header : String?) -> String {
  match web_session_key(session_header) {
    Some(pid) =>
      match web_registry_find(shared, pid) {
        Some(entry) => entry.agent.state.thinking_level
        None => shared.sessions.val[0].agent.state.thinking_level
      }
    None => shared.sessions.val[0].agent.state.thinking_level
  }
}

///|
/// 字符串数组的 JSON 形式（档位清单用）。
fn web_json_string_array(items : Array[String]) -> String {
  let buf = StringBuilder()
  buf.write_string("[")
  for i, item in items {
    if i > 0 {
      buf.write_string(",")
    }
    buf.write_string(bridge_q(item))
  }
  buf.write_string("]")
  buf.to_string()
}

///|
/// GET /models 的 JSON 体（纯函数，wbtest 直测；bridge_models 负责头与写响应）。
/// default / default_thinking 由调用方按会话头解析（web_default_model /
/// web_default_thinking）。
fn bridge_models_json(
  config : @provider.PiConfig,
  default_model : String,
  default_thinking : String,
) -> String {
  let buf = StringBuilder()
  buf.write_string("{\"object\":\"list\",\"data\":[")
  let mut first = true
  for provider in config.providers {
    for model in provider.models {
      if !first {
        buf.write_string(",")
      }
      first = false
      buf.write_string(
        "{\"id\":" +
        bridge_q(model.id) +
        ",\"object\":\"model\",\"display_name\":" +
        bridge_q(model.name) +
        ",\"owned_by\":" +
        bridge_q(provider.name) +
        ",\"reasoning\":" +
        (if model.reasoning { "true" } else { "false" }) +
        ",\"thinking_levels\":" +
        web_json_string_array(web_thinking_levels(model)) +
        "}",
      )
    }
  }
  // 页面旧版按字面量两档写死；把内核当前模型也放进去兜底（没配 provider 时清单非空）。
  if first {
    buf.write_string(
      "{\"id\":\"deepseek-flash\",\"object\":\"model\",\"display_name\":\"pi-moon default\",\"owned_by\":\"pi-moon\",\"reasoning\":true,\"thinking_levels\":" +
      web_json_string_array(web_all_thinking_levels) +
      "}",
    )
  }
  buf.write_string(
    "],\"default\":" +
    bridge_q(default_model) +
    ",\"default_thinking\":" +
    bridge_q(default_thinking) +
    "}",
  )
  buf.to_string()
}

///|
/// GET /models —— 页面启动校验与模型清单。列出配置里的全部 provider/model
/// （附 reasoning / thinking_levels），附带 default / default_thinking（该页面
/// 会话绑定的内核会话当前模型 / 思考档位；没绑过 → 0 号的）。
async fn bridge_models(
  conn : @http.ServerConnection,
  shared : WebShared,
  config : @provider.PiConfig,
  session_header : String?,
) -> Unit raise {
  let json = bridge_models_json(
    config,
    web_default_model(shared, session_header),
    web_default_thinking(shared, session_header),
  )
  conn.send_response(200, "OK", extra_headers={
    "Content-Type": "application/json",
    "Cache-Control": "no-store",
  })
  conn.write_string(json)
  conn.end_response()
}

///|
/// `x-pi-moon-model` 头的值 → 可下发的 `ModelSpec`；`None` 表示忽略该头、保持当前模型。
///
/// 清单与 GET /models 同源（`config.providers[].models[].id`，全名精确比较）。
/// 内核本身允许清单外的模型（自定义网关的 synthetic 回落），这道门只能在桥上把：
/// 页面恒发的占位 id 一旦放进去，内核会原样发给 provider 换来 404，且到重启才复位
/// （issue #49）。切换后的能力字段取**目标模型**的清单条目（与启动时同一形状）。
/// 同名 id 多个 provider 都有时按优先级取：provider_hint（x-pi-moon-provider 头，
/// 页面对同名 id 消歧）> 当前 provider > 清单里的第一个。
///
/// 早退条件：模型头为空，或「wanted == 当前模型且没有要求换 provider」（hint 未给
/// 或就是当前 provider）——同名 id + 指向另一个 provider 的 hint 是真实切换，
/// 必须继续走清单解析（档位也按新 provider 的条目校验）；hint 给了但未命中同名
/// 清单时维持原语义（wanted == 当前模型 → 不切）。
async fn bridge_model_spec(
  config : @provider.PiConfig,
  current_provider : String,
  current_model : String,
  current_thinking : String,
  requested : String,
  provider_hint : String?,
) -> @action.ModelSpec? {
  let wanted = requested.trim(chars=" \t").to_owned()
  let hint : String? = match provider_hint {
    Some(raw) => {
      let trimmed = raw.trim(chars=" \t").to_owned()
      if trimmed.is_empty() {
        None
      } else {
        Some(trimmed)
      }
    }
    None => None
  }
  if wanted.is_empty() {
    return None
  }
  // 早退：同 id 且没有指向另一个 provider 的 hint = 无变化。
  let hint_switches = match hint {
    Some(name) => name != current_provider
    None => false
  }
  if wanted == current_model && !hint_switches {
    return None
  }
  let mut owner : @provider.PiProviderInfo? = None
  let mut hinted : @provider.PiProviderInfo? = None
  for provider in config.providers {
    for model in provider.models {
      if model.id == wanted {
        if owner is None || provider.name == current_provider {
          owner = Some(provider)
        }
        if hinted is None {
          match hint {
            Some(name) => if provider.name == name {
              hinted = Some(provider)
            }
            None => ()
          }
        }
      }
    }
  }
  let chosen : @provider.PiProviderInfo? = match hinted {
    Some(provider) => Some(provider)
    None => {
      // hint 未命中（未给或没指向清单里的同名 provider）：维持原语义——
      // 同 id = 当前模型不切；异 id 按 当前 provider 优先 > 第一个。
      if wanted == current_model {
        None
      } else {
        owner
      }
    }
  }
  match chosen {
    None => {
      // 同 id 无变化是静默早退；只有清单里根本找不到才打忽略日志。
      if wanted != current_model {
        eprintln(
          "[pi-moon] 忽略 x-pi-moon-model=\{wanted}：不在内核模型清单里，保持 \{current_model}",
        )
      }
      None
    }
    Some(provider) => {
      let resolved = config.resolve(
        provider=provider.name,
        model=wanted,
        thinking=current_thinking,
      ) catch {
        err => {
          eprintln("[pi-moon] 忽略 x-pi-moon-model=\{wanted}：\{err.to_string()}")
          return None
        }
      }
      Some(resolved_model_spec(resolved))
    }
  }
}

///|
/// POST /anthropic/v1/files —— multipart 上传。手动解析 multipart 体（boundary
/// 分段，只认第一个 file 字段）。
async fn bridge_file_upload(
  conn : @http.ServerConnection,
  content_type : String,
  body : Bytes,
) -> Unit raise {
  let boundary = match web_multipart_boundary(content_type) {
    Some(b) => b
    None => {
      bridge_fail(conn, 400, "Bad Request", "upload needs a multipart/form-data body")
      return
    }
  }
  let uploaded = match web_multipart_file(boundary, body) {
    Some(part) => part
    None => {
      bridge_fail(conn, 400, "Bad Request", "the upload has no file: send it as the form's \"file\"")
      return
    }
  }
  let kind = web_file_kind(uploaded.mime)
  if kind == "text" && uploaded.mime == "application/octet-stream" {
    bridge_fail(
      conn,
      415,
      "Unsupported Media Type",
      "请上传图片、PDF 或文本文件。Word 和 PowerPoint 文件请先另存为 PDF，表格请另存为 CSV。",
    )
    return
  }
  let id = "file_" + @session.new_session_id(@sys.now())
  let file : WebFile = {
    name: uploaded.name,
    mime: uploaded.mime,
    kind,
    data: uploaded.data,
  }
  file_store.files.val[id] = file
  let json = "{\"id\":" +
    bridge_q(id) +
    ",\"type\":\"file\",\"size_bytes\":" +
    uploaded.data.length().to_string() +
    ",\"created_at\":\"\",\"filename\":" +
    bridge_q(uploaded.name) +
    ",\"mime_type\":" +
    bridge_q(uploaded.mime) +
    "}"
  conn.send_response(200, "OK", extra_headers={
    "Content-Type": "application/json",
  })
  conn.write_string(json)
  conn.end_response()
}

///|
/// DELETE /anthropic/v1/files/{id}。
async fn bridge_file_delete(conn : @http.ServerConnection, id : String) -> Unit raise {
  file_store.files.val.remove(id)
  conn.send_response(200, "OK", extra_headers={
    "Content-Type": "application/json",
  })
  conn.write_string("{\"id\":" + bridge_q(id) + ",\"type\":\"file_deleted\"}")
  conn.end_response()
}

///|
/// multipart/form-data 解析：取出第一个有 filename 的段。
/// 返回 (filename, content_type, data)。
fn web_multipart_boundary(content_type : String) -> String? {
  // Content-Type: multipart/form-data; boundary=----
  let marker = "boundary="
  let idx = match content_type.find(marker) {
    Some(i) => i
    None => return None
  }
  let rest = content_type[idx + marker.length():].to_owned()
  let end = match rest.find(";") {
    Some(i) => i
    None => rest.length()
  }
  let boundary = rest[:end].to_owned().trim(chars=" \"\r\n").to_owned()
  if boundary.is_empty() {
    None
  } else {
    Some(boundary)
  }
}

///|
struct MultipartFile {
  name : String
  mime : String
  data : Bytes
}

///|
fn web_multipart_file(boundary : String, body : Bytes) -> MultipartFile? {
  // **纯字节扫描**：段体可能是任意二进制（图片），必须不经 String 转换地切
  // 出原字节；只有段头（ASCII）才 decode 成文本。所有搜索针都是 ASCII，
  // 用 @utf8.encode 转 Bytes 后用 Bytes::find 定位。
  let delim = @utf8.encode("--" + boundary)
  loop_parts(body, delim, 0)
}

///|
/// ASCII 针的 Bytes 形式（缓存一层，避免每段重复编码）。
let nl2 : Bytes = @utf8.encode("\n\n")

///|
let nl4 : Bytes = @utf8.encode("\r\n\r\n")

///|
let crlf : Bytes = @utf8.encode("\r\n")

///|
let dashdash : Bytes = @utf8.encode("--")

///|
/// 从 pos 字节起继续找下一段；找到文件段返回，扫完返回 None。
fn loop_parts(body : Bytes, delim : Bytes, pos : Int) -> MultipartFile? {
  let start = match body[pos:].find(delim) {
    Some(i) => pos + i
    None => return None
  }
  // 段头起点跳过 delimiter 与紧随的 \r\n
  let head_start = start + delim.length()
  if body[head_start:head_start + 2].to_owned() == dashdash {
    return None // 结束标记
  }
  let head_end_v = body[head_start:].find(nl4)
  let head_end = match head_end_v {
    Some(i) => i
    None =>
      match body[head_start:].find(nl2) {
        Some(i) => i
        None => return None
      }
  }
  let sep_len = if head_end_v is Some(_) { 4 } else { 2 }
  let headers = @utf8.decode_lossy(body[head_start:head_start + head_end])
  let body_from = head_start + head_end + sep_len
  // 段体到下一个 delimiter 为止（去掉其前的 \r\n）。
  let next = match body[body_from:].find(delim) {
    Some(i) => body_from + i
    None => return None
  }
  let body_end = next - (if body[next - 2:next].to_owned() == crlf { 2 } else { 1 })
  if body_end < body_from {
    return None
  }
  // Content-Disposition 里有 filename 才算文件段。
  let disp_line = headers
    .split("\n")
    .filter(line => line.trim(chars=" \r").has_prefix("Content-Disposition:"))
    .collect()
  if disp_line.length() > 0 && disp_line[0].contains("filename=\"") {
    let name_start = match disp_line[0].find("filename=\"") {
      Some(i) => i + "filename=\"".length()
      None => return None
    }
    let name_rest = disp_line[0][name_start:].to_owned()
    let name_end = match name_rest.find("\"") {
      Some(i) => i
      None => name_rest.length()
    }
    let name = name_rest[:name_end].to_owned()
    let mime = headers
      .split("\n")
      .filter(line => line.trim(chars=" \r").has_prefix("Content-Type:"))
      .collect()
    let mime_text = if mime.length() > 0 {
      // "Content-Type: text/plain" → "text/plain"
      let line = mime[0].trim(chars=" \r")
      let colon = line.find(":").unwrap_or(line.length() - 1)
      line[colon + 1:].to_owned().trim(chars=" ").to_owned()
    } else {
      "application/octet-stream"
    }
    // 段体原字节直接切出（不经 String）；尾部 \r\n 属于 delimiter，去掉。
    let data = body[body_from:body_end].to_owned()
    return Some({
      name,
      mime: mime_text,
      data,
    })
  }
  loop_parts(body, delim, start + delim.length())
}

///|
/// 附件 → 内核内容块。图片走 data URL（内核 OpenAI 兼容层的 image_url），
/// 文本直接拼正文；PDF 以提示文本占位（内核侧后续接 document 支持）。
fn web_file_blocks(file : WebFile) -> (Array[@message.Content], String) {
  match file.kind {
    "image" => {
      let url = "data:" +
        file.mime +
        ";base64," +
        @base64.encode(file.data)
      ([@message.Image(url)], "")
    }
    "pdf" =>
      // 内核的 OpenAI 兼容层暂不收 PDF：放提示文本，别丢内容不报错。
      ([], "[附件 PDF：" + file.name + " —— 暂不支持直接传给模型，请转成文本或图片后重试]")
    _ => {
      let text = @utf8.decode_lossy(file.data)
      ([@message.Text("文件 " + file.name + ":\n\n" + text)], "")
    }
  }
}
