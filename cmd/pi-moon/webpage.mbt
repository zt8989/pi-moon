// chat-demo 页面的静态文件服务。
//
// 产物来自 web/chat-demo/dist（构建 + 嵌入流程见 web/chat-demo/PI_MOON_PATCHES.md
// 与 scripts/embed-chatpage.mjs），webpage_data.mbt 是生成物。
//
// 服务形态（对齐 issue #36 的验收标准）：
//   GET /chat            → 302 /chat/
//   GET /chat/           → index.html（no-cache）
//   GET /chat/<file>     → 产物文件；static/ 下 immutable 缓存
//   严格 CSP；任何路径不含 "magpie"。

///|
/// 页面路径前缀。
pub fn webpage_prefix() -> String {
  "/chat"
}

///|
/// 文本产物：文件名 → 行内容。来自 webpage_data.mbt（生成物）。
let webpage_text_data : Array[(String, Array[String])] = webpage_text

///|
/// 二进制产物：文件名 → base64。
let webpage_binary_data : Array[(String, String)] = webpage_binary

///|
/// 还原一份产物文件的内容（字节）；查不到返回 None。
fn webpage_file(name : String) -> Bytes? {
  // 文本：行用 \n 连回正文（生成时去掉了末尾换行，这里补回一个）。
  for entry in webpage_text_data {
    if entry.0 == name {
      let buf = StringBuilder()
      let mut first = true
      for line in entry.1 {
        if !first {
          buf.write_char('\n')
        }
        first = false
        buf.write_string(line)
      }
      buf.write_char('\n')
      return Some(@utf8.encode(buf.to_string()))
    }
  }
  // 二进制：base64。
  for entry in webpage_binary_data {
    if entry.0 == name {
      return Some(@base64.decode(entry.1) catch { _ => b"" })
    }
  }
  None
}

///|
/// 产物文件名清单（同步测试用：校验嵌入物与 dist 一致）。
pub fn webpage_file_names() -> Array[String] {
  let names : Array[String] = []
  for entry in webpage_text_data {
    names.push(entry.0)
  }
  for entry in webpage_binary_data {
    names.push(entry.0)
  }
  names.sort()
  names
}

///|
/// 内容类型（按扩展名；产物就这几类）。
fn webpage_content_type(name : String) -> String {
  if name.has_suffix(".html") {
    return "text/html; charset=utf-8"
  }
  if name.has_suffix(".js") {
    return "text/javascript; charset=utf-8"
  }
  if name.has_suffix(".css") {
    return "text/css; charset=utf-8"
  }
  if name.has_suffix(".woff2") {
    return "font/woff2"
  }
  if name.has_suffix(".woff") {
    return "font/woff"
  }
  if name.has_suffix(".ttf") {
    return "font/ttf"
  }
  if name.has_suffix(".svg") {
    return "image/svg+xml"
  }
  if name.has_suffix(".json") {
    return "application/json"
  }
  "application/octet-stream"
}

///|
/// 严格 CSP：页面只能拉自己的文件与同源接口，不能被嵌进别的页面。
fn webpage_csp() -> String {
  "default-src 'self'; script-src 'self'; style-src 'self' 'unsafe-inline'; img-src 'self' data: blob:; font-src 'self' data:; media-src 'self' blob:; worker-src 'self' blob:; connect-src 'self'; object-src 'none'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'"
}

///|
/// 是不是页面静态文件请求：GET/HEAD + /chat/ 前缀；命中返回产物文件名。
fn webpage_route(method : String, path : String) -> String? {
  if method != "GET" && method != "HEAD" {
    return None
  }
  if !(path.has_prefix(webpage_prefix() + "/")) {
    return None
  }
  let rest = path[webpage_prefix().length():].to_string()
  let name = if rest == "/" {
    "index.html"
  } else {
    rest[1:].to_string()
  }
  // 路径清洗：不接受 . / .. 与目录穿越。
  if name.contains("..") || name.has_prefix("/") || name.contains("//") {
    return None
  }
  if webpage_file(name) is Some(_) {
    Some(name)
  } else {
    None
  }
}

///|
/// 服务页面静态文件。命中返回 true；未命中（非页面路径）返回 false 交给下一层路由。
async fn webpage_serve(
  conn : @http.ServerConnection,
  method : String,
  path : String,
) -> Bool raise {
  match webpage_route(method, path) {
    None => {
      // /chat 与 /chat/ 未带斜杠的归一化：/chat → 302 /chat/
      if method == "GET" && path == webpage_prefix() {
        conn.send_response(302, "Found", extra_headers={
          "Location": webpage_prefix() + "/",
        })
        conn.end_response()
        return true
      }
      // 页面前缀下查不到的文件：404（而不是落到其他路由）。
      if path == webpage_prefix() || path.has_prefix(webpage_prefix() + "/") {
        conn.send_response(404, "Not Found", extra_headers={
          "Content-Type": "text/plain; charset=utf-8",
        })
        conn.write_string("not found")
        conn.end_response()
        return true
      }
      false
    }
    Some(name) => {
      let headers : Map[@http.CaseInsensitiveString, String] = {
        "Content-Type": webpage_content_type(name),
        "Content-Security-Policy": webpage_csp(),
        "X-Frame-Options": "DENY",
        "X-Content-Type-Options": "nosniff",
        "Referrer-Policy": "no-referrer",
        "Cache-Control": if name.has_prefix("static/") {
          "public, max-age=31536000, immutable"
        } else {
          "no-cache"
        },
      }
      let data = webpage_file(name).unwrap()
      conn.send_response(
        200,
        "OK",
        extra_headers=headers,
      )
      if method != "HEAD" {
        conn.write(data)
      }
      conn.end_response()
      true
    }
  }
}
