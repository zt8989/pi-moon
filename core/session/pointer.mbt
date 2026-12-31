// JSON Pointer（RFC 6901）解析与树操作 —— session patch 字段级寻址
// （功能②）的路径核心。指针相对锚定的那条**消息**（不是相对 entry）：
// "/content/0/text" 指消息 JSON 里 content 数组第 0 块的 text 字段。
//
// 三语义（规划 §4.4 / §4.5 矩阵）：
//   replace      → pointer_set（目标必须存在；类型检查：旧值 null 视为
//                  可选字段缺省放行任意类型，否则新旧 JSON 类型须一致）
//   delete       → pointer_remove（目标必须存在；不幂等，重复删报错并
//                  提示先 session get 确认）
//   insert_after → 对象：末位新增键（必须不存在）；数组：插到 i+1；
//                  "-" 追加末尾（空数组唯一可用形态）
//
// 附录 B 的解析规则：非空、以 / 开头、按 / 切 token、~0→~ 与 ~1→/ 还原；
// 数组只接受规范十进制（无前导零、非负、≤ 9 位），数字形 token 在对象上
// 是字面键（RFC 6901）。所有错误都在落盘前报出（文件不动）；错误带
// kind / path / message，message 按 §4.5 矩阵的文案生成，line_desc 由
// 调用方注入（如 "line 12"），供「/k 在 line N 的消息里不存在」这类拼接。

///|
/// 指针错误的种类（测试断言与调用方补充语境用）。
/// - NotFound：目标（或父路径中途）不存在；
/// - NotContainer：父路径解析到标量 / null，或容器种类与 token 不符；
/// - BadIndex：目标级寻址对该动作非法（数组下标不规范 / "-" 用错位置 /
///   插入目标已存在）；
/// - OutOfRange：数组下标越界；
/// - TypeMismatch：replace 的新旧值 JSON 类型不同；
/// - Malformed：指针本身不合法（空串、不以 / 开头、~ 转义非法）。
pub(all) enum PointerErrorKind {
  NotFound
  NotContainer
  BadIndex
  OutOfRange
  TypeMismatch
  Malformed
} derive(Eq, Debug)

///|
/// 指针操作的错误。path 是原样路径（转义未还原），message 按 §4.5 矩阵
/// 文案生成（需要处已拼入 line_desc 与元素个数）。
pub(all) struct PointerError {
  kind : PointerErrorKind
  path : String
  message : String
} derive(Eq, Debug)

///|
/// Json 值的种类名（错误文案用：不是对象（是 number））。
fn json_kind_name(json : Json) -> String {
  match json {
    Object(_) => "object"
    Array(_) => "array"
    String(_) => "string"
    Number(_, ..) => "number"
    True | False => "bool"
    Null => "null"
  }
}

///|
/// 单个 token 的 ~ 转义还原：~0→~、~1→/。其它 ~x 与悬垂 ~ 都是 malformed。
fn unescape_token(raw : String) -> String? {
  let chars : Array[Char] = []
  for ch in raw {
    chars.push(ch)
  }
  let sb = StringBuilder()
  let mut index = 0
  let length = chars.length()
  while index < length {
    let ch = chars[index]
    if ch == '~' {
      if index + 1 >= length {
        return None // 悬垂 ~
      }
      let next = chars[index + 1]
      if next == '0' {
        sb.write_char('~')
      } else if next == '1' {
        sb.write_char('/')
      } else {
        return None
      }
      index = index + 2
    } else {
      sb.write_char(ch)
      index = index + 1
    }
  }
  Some(sb.to_string())
}

///|
/// 数组下标 token → Int。只接受规范十进制：非空、纯数字、无前导零、
/// ≤ 9 位（规划附录 B）。""、"01"、"-1"、"+1"、"1.0"、"x" 都是 None。
fn array_index(token : String) -> Int? {
  let length = token.length()
  if length == 0 || length > 9 {
    return None
  }
  if length > 1 && token.has_prefix("0") {
    return None
  }
  let mut value = 0
  for ch in token {
    if ch < '0' || ch > '9' {
      return None
    }
    value = value * 10 + (ch.to_int() - 48)
  }
  Some(value)
}

///|
/// JSON Pointer → 解码后的 token 序列（~0→~、~1→/ 已还原）。
/// 空串明确拒绝（"" 在 RFC 里是整文档；这里等价「不带 path」，为防误操作
/// 整条替换，让调用方省略 path 而不是给空串）。
pub fn parse_pointer(path : String) -> Result[Array[String], PointerError] {
  if path.is_empty() {
    return Err({
      kind: Malformed,
      path,
      message: "path 不能为空串；整条消息操作请省略 path",
    })
  }
  if !path.has_prefix("/") {
    return Err({
      kind: Malformed,
      path,
      message: "path 不是合法 JSON Pointer（必须以 / 开头）",
    })
  }
  let tokens : Array[String] = []
  for raw in path[1:].to_owned().split("/") {
    match unescape_token(raw.to_owned()) {
      Some(decoded) => tokens.push(decoded)
      None =>
        return Err({
          kind: Malformed,
          path,
          message: "path 不是合法 JSON Pointer（~ 转义只认 ~0 与 ~1）",
        })
    }
  }
  Ok(tokens)
}

///|
/// 路径原文的前 `count` 级（如 path="/a/b/c"、count=2 → "/a/b"）。
/// 转义不还原 —— 错误信息里给模型看的是它能复制的原样路径。
fn pointer_prefix(path : String, count : Int) -> String {
  let parts : Array[String] = []
  let mut taken = 0
  for raw in path[1:].to_owned().split("/") {
    if taken >= count {
      break
    }
    parts.push(raw.to_owned())
    taken = taken + 1
  }
  "/" + parts.join("/")
}

///|
/// 容器种类不符的错误（规划 §4.5 C）：键 token 要对象，下标 token 要数组。
/// 标量 / null / 数组上的键 token / 数组落点同口径，只在措辞上区分。
fn kind_mismatch_error(
  path : String,
  walked : String,
  token : String,
  node : Json,
) -> PointerError {
  let message = if token == "-" || array_index(token) is Some(_) {
    "父路径 " + walked + " 不是数组（是 " + json_kind_name(node) + "）"
  } else {
    "父路径 " + walked + " 不是对象（是 " + json_kind_name(node) + "）"
  }
  { kind: NotContainer, path, message }
}

///|
/// 沿 tokens 解析父节点（最后 token 是目标级，不在这里解析）。只读不改树。
/// 报错文案区分键 token 与下标 token（规划 §4.5 C）。
fn resolve_parent(
  root : Json,
  tokens : Array[String],
  path : String,
  line_desc : String,
) -> Result[Json, PointerError] {
  let mut current = root
  let mut depth = 0
  while depth < tokens.length() - 1 {
    let token = tokens[depth]
    let walked = pointer_prefix(path, depth + 1)
    match current {
      Object(map) =>
        match map.get(token) {
          Some(next) => current = next
          None =>
            return Err({
              kind: NotFound,
              path,
              message: "父路径 " + walked + " 在 " + line_desc + " 的消息里不存在",
            })
        }
      Array(items) => {
        if token == "-" {
          // "-" 只给目标级 insert_after 用，不能当父路径的中间级。
          return Err({
            kind: BadIndex,
            path,
            message: "父路径 " + walked + " 不是合法的数组下标（只接受非负整数或 -）",
          })
        }
        let index = match array_index(token) {
          Some(i) => i
          None =>
            // 键 token 落在数组上：容器种类不符（规划 §4.5 C）。
            return Err({
              kind: NotContainer,
              path,
              message: "父路径 " + walked + " 不是对象（是 array）",
            })
        }
        if index >= items.length() {
          return Err({
            kind: OutOfRange,
            path,
            message: "父路径 " + walked + " 越界（共 " + items.length().to_string() + " 个元素）",
          })
        }
        current = items[index]
      }
      other => return Err(kind_mismatch_error(path, walked, token, other))
    }
    depth = depth + 1
  }
  Ok(current)
}

///|
/// replace 的值类型检查（规划 §4.6.2）：旧值 null（可选字段缺省）→ 任意；
/// 否则新旧 JSON 类型（string / number / bool / array / object）须一致。
fn replace_type_ok(old : Json, new_value : Json) -> Bool {
  match old {
    Null => true
    Object(_) => new_value is Object(_)
    Array(_) => new_value is Array(_)
    String(_) => new_value is String(_)
    Number(_, ..) => new_value is Number(_, ..)
    True | False => new_value is True || new_value is False
  }
}

///|
/// replace：目标必须存在。对象覆盖键值（其余键序不变）；数组覆盖元素
/// （右侧不动）。类型检查在寻址之后、严格解码之前（规划 §4.6.2）。
/// 就地改树并返回根（调用方的树是 encode_message 新建的，可安全就地改）。
pub fn pointer_set(
  root : Json,
  path : String,
  tokens : Array[String],
  value : Json,
  line_desc : String,
) -> Result[Json, PointerError] {
  if tokens.length() == 0 {
    return Err({
      kind: Malformed,
      path,
      message: "path 不能为空串；整条消息操作请省略 path",
    })
  }
  let target = match resolve_parent(root, tokens, path, line_desc) {
    Ok(target) => target
    Err(err) => return Err(err)
  }
  let token = tokens[tokens.length() - 1]
  let at = pointer_prefix(path, tokens.length())
  match target {
    Object(map) =>
      match map.get(token) {
        Some(old) => {
          if !replace_type_ok(old, value) {
            return Err({
              kind: TypeMismatch,
              path,
              message: at + " 值类型不符（现值 " + json_kind_name(old) + "，给了 " + json_kind_name(value) + "）",
            })
          }
          map.set(token, value)
          Ok(root)
        }
        None =>
          Err({
            kind: NotFound,
            path,
            message: at + " 在 " + line_desc + " 的消息里不存在",
          })
      }
    Array(items) => {
      if token == "-" {
        return Err({
          kind: BadIndex,
          path,
          message: at + "：- 只用于 insert_after",
        })
      }
      let index = match array_index(token) {
        Some(i) => i
        None =>
          return Err({
            kind: BadIndex,
            path,
            message: at + " 不是合法的数组下标（只接受非负整数或 -）",
          })
      }
      if index >= items.length() {
        return Err({
          kind: OutOfRange,
          path,
          message: at + " 越界（共 " + items.length().to_string() + " 个元素）",
        })
      }
      if !replace_type_ok(items[index], value) {
        return Err({
          kind: TypeMismatch,
          path,
          message: at + " 值类型不符（现值 " + json_kind_name(items[index]) + "，给了 " + json_kind_name(value) + "）",
        })
      }
      items[index] = value
      Ok(root)
    }
    other =>
      Err(kind_mismatch_error(
        path,
        pointer_prefix(path, tokens.length() - 1),
        token,
        other,
      ))
  }
}

///|
/// delete：目标必须存在（不幂等）。对象删键（其余键序不变）；数组删元素
/// （右侧左移）。重复删同一路径报错并提示先 get —— 目标更细，重复删除
/// 大概率是写错路径（规划 §4.5 E）。
pub fn pointer_remove(
  root : Json,
  path : String,
  tokens : Array[String],
  line_desc : String,
) -> Result[Json, PointerError] {
  if tokens.length() == 0 {
    return Err({
      kind: Malformed,
      path,
      message: "path 不能为空串；整条消息操作请省略 path",
    })
  }
  let target = match resolve_parent(root, tokens, path, line_desc) {
    Ok(target) => target
    Err(err) => return Err(err)
  }
  let token = tokens[tokens.length() - 1]
  let at = pointer_prefix(path, tokens.length())
  match target {
    Object(map) =>
      if map.get(token) is Some(_) {
        let _ = map.remove(token)
        Ok(root)
      } else {
        Err({
          kind: NotFound,
          path,
          message: at + " 不存在（若刚执行过同路径删除，可能已生效；先 session get 确认）",
        })
      }
    Array(items) => {
      if token == "-" {
        return Err({
          kind: BadIndex,
          path,
          message: at + "：- 只用于 insert_after",
        })
      }
      let index = match array_index(token) {
        Some(i) => i
        None =>
          return Err({
            kind: BadIndex,
            path,
            message: at + " 不是合法的数组下标（只接受非负整数或 -）",
          })
      }
      if index >= items.length() {
        return Err({
          kind: OutOfRange,
          path,
          message: at + " 越界（共 " + items.length().to_string() + " 个元素）",
        })
      }
      let _ = items.remove(index)
      Ok(root)
    }
    other =>
      Err(kind_mismatch_error(
        path,
        pointer_prefix(path, tokens.length() - 1),
        token,
        other,
      ))
  }
}

///|
/// insert_after：目标必须不存在。对象：末位新增键；数组：新元素落在
/// i+1、右侧右移；"-" 追加末尾（空数组唯一可用形态，规划 §4.5 B）。
pub fn pointer_insert_after(
  root : Json,
  path : String,
  tokens : Array[String],
  value : Json,
  line_desc : String,
) -> Result[Json, PointerError] {
  if tokens.length() == 0 {
    return Err({
      kind: Malformed,
      path,
      message: "path 不能为空串；整条消息操作请省略 path",
    })
  }
  let target = match resolve_parent(root, tokens, path, line_desc) {
    Ok(target) => target
    Err(err) => return Err(err)
  }
  let token = tokens[tokens.length() - 1]
  let at = pointer_prefix(path, tokens.length())
  match target {
    Object(map) =>
      if map.get(token) is Some(_) {
        Err({
          kind: BadIndex,
          path,
          message: "键 " + at + " 已存在；覆盖请用 replace",
        })
      } else {
        // 新键追加在末位（插入序 Map：set 新键 = 末位）。
        map.set(token, value)
        Ok(root)
      }
    Array(items) => {
      if token == "-" {
        items.push(value)
        return Ok(root)
      }
      let index = match array_index(token) {
        Some(i) => i
        None =>
          return Err({
            kind: BadIndex,
            path,
            message: at + " 不是合法的数组下标（只接受非负整数或 -）",
          })
      }
      if index >= items.length() {
        return Err({
          kind: OutOfRange,
          path,
          message: "下标 " + token + " 越界；末尾追加请用 -",
        })
      }
      items.insert(index + 1, value)
      Ok(root)
    }
    other =>
      Err(kind_mismatch_error(
        path,
        pointer_prefix(path, tokens.length() - 1),
        token,
        other,
      ))
  }
}
