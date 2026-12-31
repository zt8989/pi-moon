// JSON Pointer 解析与树操作的单元测试 —— 规划 §4.5 矩阵 A/B/C/D 逐格 +
// 附录 B 解析规则。纯函数，js + native 都跑。

///|
/// 矩阵夹具：一条真实形状的 assistant 消息（encode_message 的产物）。
fn pointer_fixture() -> Json {
  @json.parse(
    "{\"role\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\"hello\"},{\"type\":\"tool_call\",\"id\":\"call-1\",\"name\":\"read\",\"arguments\":\"{}\"},{\"type\":\"thinking\",\"text\":\"hmm\"}],\"stop_reason\":\"stop\",\"error_message\":null,\"usage\":null,\"timestamp\":42}",
  ) catch {
    _ => Json::null()
  }
}

///|
/// 测试用导航：按解码后的 token 序列取值（数组下标复用 array_index 的
/// 规范校验）。
fn jget(json : Json, tokens : Array[String]) -> Json? {
  let mut current = json
  for token in tokens {
    match current {
      Object(map) =>
        match map.get(token) {
          Some(next) => current = next
          None => return None
        }
      Array(items) =>
        match array_index(token) {
          Some(index) =>
            if index < items.length() {
              current = items[index]
            } else {
              return None
            }
          None => return None
        }
      _ => return None
    }
  }
  Some(current)
}

///|
/// 三操作的非 raising 入口：先 parse_pointer 再走对应操作（line 固定
/// "line 12"，错误文案里的 line 拼接可断言）。
fn set_at(
  root : Json,
  path : String,
  value : Json,
) -> Result[Json, PointerError] {
  match parse_pointer(path) {
    Ok(tokens) => pointer_set(root, path, tokens, value, "line 12")
    Err(err) => Err(err)
  }
}

///|
fn remove_at(root : Json, path : String) -> Result[Json, PointerError] {
  match parse_pointer(path) {
    Ok(tokens) => pointer_remove(root, path, tokens, "line 12")
    Err(err) => Err(err)
  }
}

///|
fn insert_at(
  root : Json,
  path : String,
  value : Json,
) -> Result[Json, PointerError] {
  match parse_pointer(path) {
    Ok(tokens) => pointer_insert_after(root, path, tokens, value, "line 12")
    Err(err) => Err(err)
  }
}

///|
test "附录 B：parse_pointer 正例与转义还原" {
  assert_eq(parse_pointer("/content/0/text"), Ok(["content", "0", "text"]))
  assert_eq(parse_pointer("/role"), Ok(["role"]))
  assert_eq(parse_pointer("/a~1b/c~0d"), Ok(["a/b", "c~d"]))
  assert_eq(parse_pointer("/0"), Ok(["0"])) // 数字形 token 是字面键（对象上）
  assert_eq(parse_pointer("/-"), Ok(["-"]))
  assert_eq(parse_pointer("/a/b") is Ok(_), true)
}

///|
test "附录 B：parse_pointer 反例（空串 / 无斜杠开头 / 非法转义 / 悬垂 ~）" {
  let empty = parse_pointer("")
  assert_true(empty is Err(_))
  match empty {
    Err(err) => {
      assert_eq(err.kind, Malformed)
      assert_true(err.message.contains("空串"))
    }
    _ => abort("unreachable")
  }
  match parse_pointer("content/0") {
    Err(err) => assert_true(err.message.contains("JSON Pointer"))
    _ => abort("unreachable")
  }
  match parse_pointer("/a~2b") {
    Err(err) => {
      assert_eq(err.kind, Malformed)
      assert_true(err.message.contains("~"))
    }
    _ => abort("unreachable")
  }
  match parse_pointer("/a~") {
    Err(err) => assert_eq(err.kind, Malformed)
    _ => abort("unreachable")
  }
}

///|
test "矩阵 A：对象 replace —— 存在则覆盖（类型检查），不存在报 NotFound" {
  // 存在：覆盖同类型。
  let root = pointer_fixture()
  assert_true(set_at(root, "/stop_reason", jstr("length")) is Ok(_))
  assert_eq(jget(root, ["stop_reason"]), Some(jstr("length")))
  // 旧值 null（可选字段缺省）：任意类型放行。
  assert_true(
    set_at(root, "/error_message", jstr("boom")) is Ok(_),
  )
  assert_eq(jget(root, ["error_message"]), Some(jstr("boom")))
  assert_true(set_at(root, "/usage", @json.parse("{\"k\":1}") catch { _ => Json::null() }) is Ok(_))
  // 类型不符：精确文案。
  match set_at(root, "/stop_reason", jint(3)) {
    Err(err) => {
      assert_eq(err.kind, TypeMismatch)
      assert_true(err.message.contains("值类型不符（现值 string，给了 number）"))
    }
    _ => abort("unreachable")
  }
  // 不存在：/k 在 line N 的消息里不存在。
  match set_at(root, "/nope", jstr("x")) {
    Err(err) => {
      assert_eq(err.kind, NotFound)
      assert_eq(err.message, "/nope 在 line 12 的消息里不存在")
    }
    _ => abort("unreachable")
  }
  // token 形如数字落在对象上：按字面键处理。
  match set_at(root, "/0", jstr("x")) {
    Err(err) => assert_eq(err.message, "/0 在 line 12 的消息里不存在")
    _ => abort("unreachable")
  }
  let obj_root : Json = @json.parse("{\"a\":1,\"0\":\"zero\"}") catch { _ => Json::null() }
  assert_true(set_at(obj_root, "/0", jstr("changed")) is Ok(_))
  assert_eq(jget(obj_root, ["0"]), Some(jstr("changed")))
}

///|
test "矩阵 A：对象 replace 保持其余键序不变（golden）" {
  let root : Json = @json.parse("{\"a\":1,\"b\":2,\"c\":3}") catch { _ => Json::null() }
  assert_true(set_at(root, "/b", jint(22)) is Ok(_))
  assert_eq(root.stringify(), "{\"a\":1,\"b\":22,\"c\":3}")
}

///|
test "矩阵 A：对象 delete —— 存在删键（键序不变），不存在报错不幂等" {
  let root : Json = @json.parse("{\"a\":1,\"b\":2,\"c\":3}") catch { _ => Json::null() }
  assert_true(remove_at(root, "/b") is Ok(_))
  assert_eq(root.stringify(), "{\"a\":1,\"c\":3}")
  // 不存在：带「可能已生效，先 get 确认」提示。
  match remove_at(root, "/b") {
    Err(err) => {
      assert_eq(err.kind, NotFound)
      assert_eq(
        err.message,
        "/b 不存在（若刚执行过同路径删除，可能已生效；先 session get 确认）",
      )
    }
    _ => abort("unreachable")
  }
  // token 形如数字：字面键。
  let digit : Json = @json.parse("{\"0\":\"zero\"}") catch { _ => Json::null() }
  assert_true(remove_at(digit, "/0") is Ok(_))
  assert_eq(digit.stringify(), "{}")
}

///|
test "矩阵 A：对象 insert_after —— 新键末位追加；已存在报错；\"-\" 是字面键" {
  let root : Json = @json.parse("{\"a\":1,\"b\":2}") catch { _ => Json::null() }
  // 不存在：末位新增。
  assert_true(
    insert_at(root, "/c", jstr("new")) is Ok(_),
  )
  assert_eq(root.stringify(), "{\"a\":1,\"b\":2,\"c\":\"new\"}")
  // 已存在：覆盖请用 replace。
  match insert_at(root, "/c", jint(9)) {
    Err(err) => {
      assert_eq(err.kind, BadIndex)
      assert_eq(err.message, "键 /c 已存在；覆盖请用 replace")
    }
    _ => abort("unreachable")
  }
  // "-" 是字面键，不是数组追加。
  let dash : Json = @json.parse("{\"a\":1}") catch { _ => Json::null() }
  assert_true(insert_at(dash, "/-", jstr("x")) is Ok(_))
  assert_eq(dash.stringify(), "{\"a\":1,\"-\":\"x\"}")
}

///|
test "矩阵 B：数组 replace —— 越界 / \"-\" / 非规范下标全拒，元素类型检查" {
  let root = pointer_fixture()
  // 0 ≤ i < n：覆盖。
  assert_true(set_at(root, "/content/0", @json.parse("{\"type\":\"text\",\"text\":\"替换\"}") catch { _ => Json::null() }) is Ok(_))
  assert_eq(
    jget(root, ["content", "0", "text"]),
    Some(jstr("替换")),
  )
  // i == n：越界（共 n 个元素）。
  match set_at(root, "/content/3", @json.parse("{\"type\":\"text\",\"text\":\"x\"}") catch { _ => Json::null() }) {
    Err(err) => {
      assert_eq(err.kind, OutOfRange)
      assert_eq(err.message, "/content/3 越界（共 3 个元素）")
    }
    _ => abort("unreachable")
  }
  // i > n 同口径。
  match set_at(root, "/content/9", jstr("x")) {
    Err(err) => assert_eq(err.kind, OutOfRange)
    _ => abort("unreachable")
  }
  // "-"：只用于 insert_after。
  match set_at(root, "/content/-", jstr("x")) {
    Err(err) => {
      assert_eq(err.kind, BadIndex)
      assert_true(err.message.contains("- 只用于 insert_after"))
    }
    _ => abort("unreachable")
  }
  // 非规范下标：01 / -1 / x。
  for bad in ["01", "-1", "x"] {
    match set_at(root, "/content/" + bad, jstr("x")) {
      Err(err) => {
        assert_eq(err.kind, BadIndex)
        assert_true(err.message.contains("不是合法的数组下标"))
      }
      _ => abort("unreachable: " + bad)
    }
  }
  // 元素是对象 → 新值须是对象。
  match set_at(root, "/content/0", jstr("标量")) {
    Err(err) => {
      assert_eq(err.kind, TypeMismatch)
      assert_true(err.message.contains("值类型不符（现值 object，给了 string）"))
    }
    _ => abort("unreachable")
  }
}

///|
test "矩阵 B：数组 delete —— 删元素右侧左移；越界 / \"-\" / 非规范全拒" {
  let root : Json = @json.parse("[\"a\",\"b\",\"c\"]") catch { _ => Json::null() }
  assert_true(remove_at(root, "/1") is Ok(_))
  assert_eq(root.stringify(), "[\"a\",\"c\"]")
  // 删完左移后，同路径再删落在越界上（不幂等的表现形态与对象不同）。
  match remove_at(root, "/2") {
    Err(err) => {
      assert_eq(err.kind, OutOfRange)
      assert_true(err.message.contains("越界（共 2 个元素）"))
    }
    _ => abort("unreachable")
  }
  match remove_at(root, "/-") {
    Err(err) => assert_true(err.message.contains("- 只用于 insert_after"))
    _ => abort("unreachable")
  }
  match remove_at(root, "/01") {
    Err(err) => assert_true(err.message.contains("不是合法的数组下标"))
    _ => abort("unreachable")
  }
}

///|
test "矩阵 B：数组 insert_after —— i+1 右移；\"-\" 追加（含空数组）；越界提示用 -" {
  let root : Json = @json.parse("[\"a\",\"b\"]") catch { _ => Json::null() }
  // 中间插入：新元素落 i+1。
  assert_true(insert_at(root, "/0", jstr("x")) is Ok(_))
  assert_eq(root.stringify(), "[\"a\",\"x\",\"b\"]")
  // "-"：追加末尾。
  assert_true(insert_at(root, "/-", jstr("z")) is Ok(_))
  assert_eq(root.stringify(), "[\"a\",\"x\",\"b\",\"z\"]")
  // i == n：报错并提示用 -。
  match insert_at(root, "/4", jstr("y")) {
    Err(err) => {
      assert_eq(err.kind, OutOfRange)
      assert_eq(err.message, "下标 4 越界；末尾追加请用 -")
    }
    _ => abort("unreachable")
  }
  // 非规范下标。
  match insert_at(root, "/1.0", jstr("y")) {
    Err(err) => assert_true(err.message.contains("不是合法的数组下标"))
    _ => abort("unreachable")
  }
  // 空数组：数字下标全越界；"-" 是唯一可用形态。
  let empty_arr : Json = @json.parse("[]") catch { _ => Json::null() }
  match insert_at(empty_arr, "/0", jint(1)) {
    Err(err) => {
      assert_eq(err.kind, OutOfRange)
      assert_eq(err.message, "下标 0 越界；末尾追加请用 -")
    }
    _ => abort("unreachable")
  }
  assert_true(insert_at(empty_arr, "/-", jint(1)) is Ok(_))
  assert_eq(empty_arr.stringify(), "[1]")
}

///|
test "矩阵 C：嵌套路径 —— 父缺失 / 父为标量或 null / 种类不符 / 更深目标" {
  let root = pointer_fixture()
  // 父路径中途缺键：父路径不存在。
  match set_at(root, "/nope/deeper", jstr("x")) {
    Err(err) => {
      assert_eq(err.kind, NotFound)
      assert_eq(err.message, "父路径 /nope 在 line 12 的消息里不存在")
    }
    _ => abort("unreachable")
  }
  // 父路径下标越界。
  match remove_at(root, "/content/9/type") {
    Err(err) => {
      assert_eq(err.kind, OutOfRange)
      assert_true(err.message.contains("父路径 /content/9 越界（共 3 个元素）"))
    }
    _ => abort("unreachable")
  }
  // 父路径解析到标量：键 token → 不是对象。
  match set_at(root, "/stop_reason/deeper", jstr("x")) {
    Err(err) => {
      assert_eq(err.kind, NotContainer)
      assert_eq(
        err.message,
        "父路径 /stop_reason 不是对象（是 string）",
      )
    }
    _ => abort("unreachable")
  }
  // 父路径是 null：键 token 同口径。
  match set_at(root, "/usage/input_tokens", jint(1)) {
    Err(err) => {
      assert_eq(err.kind, NotContainer)
      assert_eq(err.message, "父路径 /usage 不是对象（是 null）")
    }
    _ => abort("unreachable")
  }
  // 键 token 落在数组上（父路径级）：容器种类不符。
  match set_at(root, "/content/name/deeper", jstr("x")) {
    Err(err) => {
      assert_eq(err.kind, NotContainer)
      assert_eq(err.message, "父路径 /content/name 不是对象（是 array）")
    }
    _ => abort("unreachable")
  }
  // 下标风格的 token 落在标量上：不是数组。
  match set_at(root, "/role/0/deeper", jstr("x")) {
    Err(err) => {
      assert_eq(err.kind, NotContainer)
      assert_eq(err.message, "父路径 /role/0 不是数组（是 string）")
    }
    _ => abort("unreachable")
  }
}

///|
test "矩阵 C：嵌套合法 —— /content/0/text 按 A/B 规则作用于最后一级" {
  let root = pointer_fixture()
  assert_true(set_at(root, "/content/0/text", jstr("改过的文本")) is Ok(_))
  assert_eq(jget(root, ["content", "0", "text"]), Some(jstr("改过的文本")))
  // 块是对象：块内字段类型检查（text: string → number 拒）。
  match set_at(root, "/content/1/id", jint(7)) {
    Err(err) => {
      assert_eq(err.kind, TypeMismatch)
      assert_true(err.message.contains("现值 string，给了 number"))
    }
    _ => abort("unreachable")
  }
}

///|
test "目标级键 token 落在数组上：按矩阵 B 非规范下标口径拒" {
  let root = pointer_fixture()
  // /content 是数组，目标 token "name" 不是下标。
  match set_at(root, "/content/name", jstr("x")) {
    Err(err) => {
      assert_eq(err.kind, BadIndex)
      assert_true(err.message.contains("/content/name 不是合法的数组下标"))
    }
    _ => abort("unreachable")
  }
  // 下标风格目标 token 落在 null 上：不是数组（按 token 风格措辞）。
  match insert_at(root, "/usage/0", jint(1)) {
    Err(err) => {
      assert_eq(err.kind, NotContainer)
      assert_eq(err.message, "父路径 /usage 不是数组（是 null）")
    }
    _ => abort("unreachable")
  }
  let obj : Json = @json.parse("{\"a\":{\"b\":1}}") catch { _ => Json::null() }
  match remove_at(obj, "/a/0") {
    Err(err) => {
      assert_eq(err.kind, NotFound)
      assert_eq(
        err.message,
        "/a/0 不存在（若刚执行过同路径删除，可能已生效；先 session get 确认）",
      )
    }
    _ => abort("unreachable")
  }
}

///|
test "空数组上的对象语义：content 空时 /content/0 全部报越界类" {
  let root : Json = @json.parse(
    "{\"role\":\"user\",\"content\":[],\"timestamp\":1,\"compaction_summary\":false,\"tokens_before\":0}",
  ) catch {
    _ => Json::null()
  }
  match set_at(root, "/content/0", jstr("x")) {
    Err(err) => {
      assert_eq(err.kind, OutOfRange)
      assert_eq(err.message, "/content/0 越界（共 0 个元素）")
    }
    _ => abort("unreachable")
  }
  match insert_at(root, "/content/0", jstr("x")) {
    Err(err) => {
      assert_eq(err.kind, OutOfRange)
      assert_eq(err.message, "下标 0 越界；末尾追加请用 -")
    }
    _ => abort("unreachable")
  }
}

///|
test "≤ 9 位规范十进制接受，10 位拒绝；前导零拒绝" {
  let root : Json = @json.parse("[0,1,2,3,4,5,6,7,8]") catch { _ => Json::null() }
  // 8 号下标存在（9 个元素，0..8）。
  assert_true(set_at(root, "/8", jint(88)) is Ok(_))
  assert_eq(jget(root, ["8"]), Some(jint(88)))
  // 9 位数字（999999999）语法合法但越界。
  match set_at(root, "/999999999", jint(1)) {
    Err(err) => assert_eq(err.kind, OutOfRange)
    _ => abort("unreachable")
  }
  // 10 位：语法非法。
  match set_at(root, "/1234567890", jint(1)) {
    Err(err) => {
      assert_eq(err.kind, BadIndex)
      assert_true(err.message.contains("不是合法的数组下标"))
    }
    _ => abort("unreachable")
  }
}
