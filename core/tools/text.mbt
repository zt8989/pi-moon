// 输出截断与文本工具 —— 与 pi 的 `truncate.ts` 同口径。
//
// 两个独立上限，谁先撞上谁生效：行数（默认 2000）与字节数（默认 50KB）。
// 截断**不返回半个行**（bash 的末尾截断有一个例外：最后一行本身超限时取行尾）。

///|
pub let default_max_lines : Int32 = 2000

///|
pub let default_max_bytes : Int32 = 50 * 1024

///|
pub let grep_max_line_length : Int32 = 500

///|
pub(all) struct TruncatedText {
  content : String
  truncated : Bool
  /// "lines" / "bytes" / ""（没截断）。
  truncated_by : String
  total_lines : Int32
  output_lines : Int32
  total_bytes : Int32
  output_bytes : Int32
  last_line_partial : Bool
  first_line_exceeds_limit : Bool
} derive(Debug)

///|
pub fn byte_length(text : String) -> Int32 {
  @utf8.encode(text).length()
}

///|
/// 按 JS 的 `split("\n")` 数行：末尾换行会产生一个空行，但
/// `splitLinesForCounting` 会把它去掉（空内容算 0 行）。
pub fn split_lines(text : String) -> Array[String] {
  let out : Array[String] = []
  if text.is_empty() {
    return out
  }
  let mut start = 0
  let mut index = 0
  while index < text.length() {
    if text.get_char(index) == Some('\n') {
      out.push(text[start:index].to_owned())
      start = index + 1
    }
    index = index + 1
  }
  out.push(text[start:].to_owned())
  if text.has_suffix("\n") {
    let _ = out.pop()
  }
  out
}

///|
/// 从头部截断（read 用：看开头）。
pub fn truncate_head(
  content : String,
  max_lines~ : Int32 = default_max_lines,
  max_bytes~ : Int32 = default_max_bytes,
) -> TruncatedText {
  let lines = split_lines(content)
  let total_lines = lines.length()
  let total_bytes = byte_length(content)
  if total_lines <= max_lines && total_bytes <= max_bytes {
    return {
      content,
      truncated: false,
      truncated_by: "",
      total_lines,
      output_lines: total_lines,
      total_bytes,
      output_bytes: total_bytes,
      last_line_partial: false,
      first_line_exceeds_limit: false,
    }
  }
  if total_lines > 0 && byte_length(lines[0]) > max_bytes {
    return {
      content: "",
      truncated: true,
      truncated_by: "bytes",
      total_lines,
      output_lines: 0,
      total_bytes,
      output_bytes: 0,
      last_line_partial: false,
      first_line_exceeds_limit: true,
    }
  }
  let kept : Array[String] = []
  let mut output_bytes = 0
  let mut truncated_by = "lines"
  let mut index = 0
  while index < lines.length() && index < max_lines {
    let line = lines[index]
    let line_bytes = byte_length(line) + (if index > 0 { 1 } else { 0 })
    if output_bytes + line_bytes > max_bytes {
      truncated_by = "bytes"
      break
    }
    kept.push(line)
    output_bytes = output_bytes + line_bytes
    index = index + 1
  }
  if kept.length() >= max_lines && output_bytes <= max_bytes {
    truncated_by = "lines"
  }
  let output = kept.join("\n")
  {
    content: output,
    truncated: true,
    truncated_by,
    total_lines,
    output_lines: kept.length(),
    total_bytes,
    output_bytes: byte_length(output),
    last_line_partial: false,
    first_line_exceeds_limit: false,
  }
}

///|
/// 从尾部截断（bash 用：看最后的结果 / 报错）。
pub fn truncate_tail(
  content : String,
  max_lines~ : Int32 = default_max_lines,
  max_bytes~ : Int32 = default_max_bytes,
) -> TruncatedText {
  let lines = split_lines(content)
  let total_lines = lines.length()
  let total_bytes = byte_length(content)
  if total_lines <= max_lines && total_bytes <= max_bytes {
    return {
      content,
      truncated: false,
      truncated_by: "",
      total_lines,
      output_lines: total_lines,
      total_bytes,
      output_bytes: total_bytes,
      last_line_partial: false,
      first_line_exceeds_limit: false,
    }
  }
  let kept : Array[String] = []
  let mut output_bytes = 0
  let mut truncated_by = "lines"
  let mut last_line_partial = false
  let mut index = lines.length() - 1
  while index >= 0 && kept.length() < max_lines {
    let line = lines[index]
    let line_bytes = byte_length(line) + (if kept.is_empty() { 0 } else { 1 })
    if output_bytes + line_bytes > max_bytes {
      truncated_by = "bytes"
      if kept.is_empty() {
        // 最后一行本身就超限：取行尾，避免「什么也没留下」。
        let partial = truncate_to_bytes_from_end(line, max_bytes)
        kept.push(partial)
        output_bytes = byte_length(partial)
        last_line_partial = true
      }
      break
    }
    kept.push(line)
    output_bytes = output_bytes + line_bytes
    index = index - 1
  }
  if kept.length() >= max_lines && output_bytes <= max_bytes {
    truncated_by = "lines"
  }
  kept.rev_in_place()
  let output = kept.join("\n")
  {
    content: output,
    truncated: true,
    truncated_by,
    total_lines,
    output_lines: kept.length(),
    total_bytes,
    output_bytes: byte_length(output),
    last_line_partial,
    first_line_exceeds_limit: false,
  }
}

///|
/// 头尾截断的结果：`content` 是「头 + 标记 + 尾」，`marker` 单独给出（Web 卡片
/// 在尾部摘录裁掉标记时要补回最前面，需要能单独拿到它）。
pub(all) struct TruncatedMiddle {
  content : String
  marker : String
  truncated : Bool
  /// "lines" / "bytes" / ""（没截断）。
  truncated_by : String
  total_lines : Int32
  total_bytes : Int32
  /// 被省略的行区间（1-indexed，含两端）；行内切 / 末行部分保留时若同时有
  /// 整行省略，这里也给区间；没有整行省略时两条都为 0。
  omitted_first_line : Int32
  omitted_last_line : Int32
  omitted_bytes : Int32
  /// 第 1 行单独超头预算 → 头是它的前缀（行内切）。
  in_line_cut : Bool
  /// 末行单独超尾预算 → 尾是它的后缀（与 truncate_tail 同口径，不是整行）。
  last_line_partial : Bool
} derive(Debug)

///|
/// 头尾截断（shell 工具用：开头的启动信息与最后的报错都有用，中间的重复行
/// 没什么用）。行数与字节两个独立上限，谁先撞上谁生效；预算按 1/3 : 2/3 分给
/// 头和尾。截断位置插一行 `[... ]` 标记：省略了多少、完整输出在哪个临时文件、
/// 以及现成的 grep / sed 命令 —— 标记格式只在这一处定义。
///
/// `full_output_path~` 非空时标记里给出完整输出文件；`tail_note~` 非空时（8MB
/// 留存上限被打满）追加一句实话：这时「尾」是留存前缀的尾，不是真尾。
pub fn truncate_middle(
  content : String,
  max_lines~ : Int32 = default_max_lines,
  max_bytes~ : Int32 = default_max_bytes,
  full_output_path~ : String = "",
  tail_note~ : String = "",
) -> TruncatedMiddle {
  let lines = split_lines(content)
  let total_lines = lines.length()
  let total_bytes = byte_length(content)
  if total_lines <= max_lines && total_bytes <= max_bytes {
    return {
      content,
      marker: "",
      truncated: false,
      truncated_by: "",
      total_lines,
      total_bytes,
      omitted_first_line: 0,
      omitted_last_line: 0,
      omitted_bytes: 0,
      in_line_cut: false,
      last_line_partial: false,
    }
  }
  let truncated_by = if total_lines > max_lines { "lines" } else { "bytes" }
  let head_lines = if max_lines / 3 < 1 { 1 } else { max_lines / 3 }
  let tail_lines = if max_lines - head_lines < 1 { 1 } else { max_lines - head_lines }
  let head_bytes = if max_bytes / 3 < 1 { 1 } else { max_bytes / 3 }
  let tail_bytes = if max_bytes - head_bytes < 1 { 1 } else { max_bytes - head_bytes }
  // 头：整行累加；第 1 行单独就超预算 → 行内切（UTF-8 边界上取前缀）。
  let head_parts : Array[String] = []
  let mut head_used = 0
  let mut head_count = 0
  let mut in_line_cut = false
  let mut head_text = ""
  for index in 0..<lines.length() {
    if head_count >= head_lines {
      break
    }
    let line = lines[index]
    let line_bytes = byte_length(line) + (if head_count > 0 { 1 } else { 0 })
    if head_count == 0 && line_bytes > head_bytes {
      // 首行单独超预算：头只留它的前缀。
      head_text = truncate_to_bytes(line, head_bytes)
      head_used = byte_length(head_text)
      head_count = 1
      in_line_cut = true
      break
    }
    if head_used + line_bytes > head_bytes {
      break
    }
    head_parts.push(line)
    head_used = head_used + line_bytes
    head_count = head_count + 1
  }
  if !in_line_cut {
    head_text = head_parts.join("\n")
  }
  // 尾：从最后一行起整行累加；末行单独超预算 → 只取它的后缀（与 truncate_tail
  // 同一口径）。partial 单独保存、不计入整行数 tail_count —— 缩尾只动整行，
  // 永不丢掉这个 partial（它就是对旧 truncate_tail「末行超长留行尾」的兼容）。
  let mut tail_parts : Array[String] = []
  let mut tail_used = 0
  let mut tail_count = 0
  let mut tail_text = ""
  let mut last_line_partial = false
  let mut last_partial_line = 0
  let mut index = lines.length() - 1
  while index >= 0 && tail_count < tail_lines {
    let line = lines[index]
    let line_bytes = byte_length(line) + (if tail_count > 0 { 1 } else { 0 })
    if tail_count == 0 && line_bytes > tail_bytes {
      let partial = truncate_to_bytes_from_end(line, tail_bytes)
      tail_text = partial
      tail_used = byte_length(partial)
      last_line_partial = true
      last_partial_line = index + 1
      index = index - 1
      break
    }
    if tail_used + line_bytes > tail_bytes {
      break
    }
    tail_parts.push(line)
    tail_used = tail_used + line_bytes
    tail_count = tail_count + 1
    index = index - 1
  }
  if !last_line_partial {
    tail_parts.rev_in_place()
    tail_text = tail_parts.join("\n")
  }
  // 至少留一行给省略区间：头尾把行盖满时（纯字节触发 + 行都装得下）缩尾。
  // 只动整行 tail；行内切 / 末行 partial 不参与，不会被冲掉。
  if !in_line_cut && !last_line_partial && head_count + tail_count >= total_lines {
    let shrink = head_count + tail_count - (total_lines - 1)
    tail_count = tail_count - shrink
    let kept : Array[String] = []
    let mut i = lines.length() - tail_count
    while i < lines.length() {
      kept.push(lines[i])
      i = i + 1
    }
    tail_parts = kept
    tail_text = kept.join("\n")
    tail_used = byte_length(tail_text)
  }
  // 整行省略区间：头之后第一条整行省略行，到尾侧第一条未保留整行之前
  // （末行 partial 时它不算整行保留，区间到 total_lines - 1 为止）。
  let range_first = head_count + 1
  let range_last = total_lines - tail_count - (if last_line_partial { 1 } else { 0 })
  let has_range = range_first <= range_last
  let omitted_bytes = total_bytes - head_used - tail_used
  let omitted = if omitted_bytes < 0 { 0 } else { omitted_bytes }
  let path_head = if full_output_path.is_empty() {
    ""
  } else {
    "; full output (up to the moment the command exited; later background output may follow): " + full_output_path
  }
  let path_search = if full_output_path.is_empty() {
    ""
  } else {
    "; search: grep -n '<pattern>' " + full_output_path
  }
  let marker = if !in_line_cut && !last_line_partial {
    let mut text = "[... " + (range_last - range_first + 1).to_string() + " lines omitted (" + format_size(omitted) + "), lines " + range_first.to_string() + "-" + range_last.to_string() + " of " + total_lines.to_string()
    text = text + path_head
    if !full_output_path.is_empty() {
      text = text + "; search: grep -n '<pattern>' " + full_output_path
      text = text + "; view: sed -n '" + range_first.to_string() + "," + range_last.to_string() + "p' " + full_output_path
    }
    text = text + tail_note + "]"
    text
  } else if in_line_cut && !has_range {
    // 纯首行行内切（没有整行同时被省略）：维持原措辞，补 grep 入口。
    let mut text = "[... " + omitted.to_string() + " bytes omitted inside line 1 of " + total_lines.to_string()
    text = text + path_head + path_search + tail_note + "]"
    text
  } else if last_line_partial && !has_range && !in_line_cut {
    // 纯末行后缀切：省的是末行的开头。
    let mut text = "[... " + omitted.to_string() + " bytes omitted inside line " + total_lines.to_string() + " of " + total_lines.to_string()
    text = text + path_head + path_search
    if !full_output_path.is_empty() {
      text = text + "; view: sed -n '" + total_lines.to_string() + "p' " + full_output_path
    }
    text = text + tail_note + "]"
    text
  } else {
    // 行内切 / 末行 partial 与整行省略并存：两种省略都说实话，sed 取整行区间。
    let mut text = if in_line_cut {
      "[... " + omitted.to_string() + " bytes omitted inside line 1"
    } else {
      "[... " + omitted.to_string() + " bytes omitted"
    }
    if has_range {
      text = text + ", lines " + range_first.to_string() + "-" + range_last.to_string() + " of " + total_lines.to_string()
      if last_line_partial {
        text = text + " and the start of line " + total_lines.to_string()
      }
      text = text + " omitted"
    } else if last_line_partial {
      text = text + " and the start of line " + total_lines.to_string() + " omitted"
    }
    text = text + ";" + (if path_head.is_empty() { "" } else { path_head[1:].to_owned() })
    if !full_output_path.is_empty() && has_range {
      text = text + "; search: grep -n '<pattern>' " + full_output_path
      text = text + "; view: sed -n '" + range_first.to_string() + "," + range_last.to_string() + "p' " + full_output_path
    }
    text = text + tail_note + "]"
    text
  }
  {
    content: head_text + "\n" + marker + "\n" + tail_text,
    marker,
    truncated: true,
    truncated_by,
    total_lines,
    total_bytes,
    omitted_first_line: if has_range { range_first } else { 0 },
    omitted_last_line: if has_range { range_last } else { 0 },
    omitted_bytes: omitted,
    in_line_cut,
    last_line_partial,
  }
}

///|
/// 找文本里的截断标记：第一行以 `[... ` 开头且含 " omitted" 的行；没有 → None。
/// shell 结果与 Web 卡片用它判断「这段文本里有没有省略」。
pub fn find_truncation_marker(text : String) -> String? {
  for line in split_lines(text) {
    if line.has_prefix("[... ") && line.contains(" omitted") {
      return Some(line)
    }
  }
  None
}

///|
/// 取一行的前 `max_bytes` 字节（落在 UTF-8 字符边界上）。
fn truncate_to_bytes(text : String, max_bytes : Int32) -> String {
  let bytes = @utf8.encode(text)
  if bytes.length() <= max_bytes {
    return text
  }
  let mut end = max_bytes
  // 别把 UTF-8 字符切一半：回退到续字节（0b10xxxxxx）之前。
  while end > 0 && (bytes[end].to_int() & 0xC0) == 0x80 {
    end = end - 1
  }
  @utf8.decode_lossy(bytes[:end])
}

///|
/// 取一行的末尾 `max_bytes` 字节（落在 UTF-8 字符边界上）。
fn truncate_to_bytes_from_end(text : String, max_bytes : Int32) -> String {
  let bytes = @utf8.encode(text)
  let total = bytes.length()
  if total <= max_bytes {
    return text
  }
  let mut start = total - max_bytes
  // 0b10xxxxxx 是 UTF-8 的续字节：跳过它们，别把字符切一半。
  while start < total && (bytes[start].to_int() & 0xC0) == 0x80 {
    start = start + 1
  }
  @utf8.decode_lossy(bytes[start:])
}

///|
pub fn format_size(bytes : Int32) -> String {
  if bytes < 1024 {
    bytes.to_string() + "B"
  } else if bytes < 1024 * 1024 {
    one_decimal(bytes.to_double() / 1024.0) + "KB"
  } else {
    one_decimal(bytes.to_double() / (1024.0 * 1024.0)) + "MB"
  }
}

///|
/// 一位小数（pi 的 `toFixed(1)`）。
fn one_decimal(value : Double) -> String {
  let scaled = (value * 10.0).round().to_int()
  let whole = scaled / 10
  let fraction = scaled % 10
  whole.to_string() + "." + fraction.to_string()
}

///|
/// 单行截断（grep 用）：超长补一个明确的标记。
pub fn truncate_line(
  line : String,
  max_chars~ : Int32 = grep_max_line_length,
) -> (String, Bool) {
  if line.length() <= max_chars {
    (line, false)
  } else {
    (line[:max_chars].to_owned() + "... [truncated]", true)
  }
}
