// JSONPath 子集的单元测试 —— 解析正反例 + 求值矩阵。纯函数，js + native
// 都跑（与 pointer_wbtest 同口径；夹具走 jobj/jarr 构造，不落盘）。

///|
/// 求值夹具：会话 transcript 形状的文档（键都是插入序，stringify 可断言）。
fn jsonpath_fixture() -> Json {
  jobj([
    ("id", jstr("s1")),
    (
      "messages",
      jarr([
        jobj([
          ("role", jstr("user")),
          ("text", jstr("问题")),
          ("tokens", jint(10)),
        ]),
        jobj([
          ("role", jstr("assistant")),
          ("text", jstr("回答")),
          ("tokens", jint(120)),
          (
            "tool_calls",
            jarr([jobj([("id", jstr("c1")), ("name", jstr("read"))])]),
          ),
        ]),
        jobj([
          ("role", jstr("toolResult")),
          ("text", jstr("结果")),
          ("tokens", jint(30)),
          ("is_error", jbool(false)),
        ]),
      ]),
    ),
    (
      "meta",
      jobj([
        ("cwd", jstr(".")),
        ("version", jint(3)),
        ("flags", jarr([jint(1), jint(2), jint(3), jint(4), jint(5)])),
        ("a.b", jstr("点号键")),
        ("it's", jstr("引号键")),
      ]),
    ),
    ("tags", jarr([jstr("x"), jstr("y"), jstr("x")])),
  ])
}

///|
/// 求值结果 → 一行文本（逐节点 stringify 逗号连接，断言用）。
fn jtext(values : Array[Json]) -> String {
  let parts : Array[String] = []
  for value in values {
    parts.push(value.stringify())
  }
  parts.join(",")
}

///|
/// 求值入口：查询串不合法直接 abort（正例专用）。
fn eval_ok(root : Json, query : String) -> Array[Json] {
  match eval_jsonpath(root, query) {
    Ok(values) => values
    Err(err) => abort("查询 " + query + " 应合法，got: " + err.message)
  }
}

///|
/// 解析入口：正例返回段序列，反例返回错误文案（断言用）。
fn parse_outcome(query : String) -> Result[String, String] {
  match parse_jsonpath(query) {
    Ok(_) => Ok("ok")
    Err(err) => Err(err.message)
  }
}

///|
test "解析正例：$ 可省与裸名等价；各段形状正确" {
  assert_eq(parse_outcome("$"), Ok("ok"))
  // $.a ≡ .a ≡ a（裸名只许开头一个）
  match parse_jsonpath("$.a") {
    Ok(segments) =>
      match segments[0] {
        Child(selectors) => assert_eq(selectors, [PName("a")])
        _ => abort("应是 Child")
      }
    Err(err) => abort(err.message)
  }
  assert_true(parse_jsonpath("$.a") == parse_jsonpath(".a"))
  assert_true(parse_jsonpath("$.a") == parse_jsonpath("a"))
  assert_true(parse_jsonpath("a.b") == parse_jsonpath("$.a.b"))
  match parse_jsonpath("$.messages[0].role") {
    Ok(segments) => assert_eq(segments.length(), 3)
    Err(err) => abort(err.message)
  }
  // 切片各形态
  assert_eq(parse_outcome("$[1:3]"), Ok("ok"))
  assert_eq(parse_outcome("$[:2]"), Ok("ok"))
  assert_eq(parse_outcome("$[2:]"), Ok("ok"))
  assert_eq(parse_outcome("$[::2]"), Ok("ok"))
  assert_eq(parse_outcome("$[-2:]"), Ok("ok"))
  assert_eq(parse_outcome("$[::-1]"), Ok("ok"))
  assert_eq(parse_outcome("$[-3:-1]"), Ok("ok"))
  // 并集 / 混合并集 / 通配两种写法 / 引号名字与转义
  assert_eq(parse_outcome("$[0,1]"), Ok("ok"))
  assert_eq(parse_outcome("$[0,'meta']"), Ok("ok"))
  assert_eq(parse_outcome("$['a','b']"), Ok("ok"))
  assert_eq(parse_outcome("$[*]"), Ok("ok"))
  assert_eq(parse_outcome("$.*"), Ok("ok"))
  assert_eq(parse_outcome("$['a.b']"), Ok("ok"))
  assert_eq(parse_outcome("$['it\\'s']"), Ok("ok"))
  assert_eq(parse_outcome("$[\"say \\\"hi\\\"\"]"), Ok("ok"))
  // 括号内空白 / RFC 9535 无括号简写
  assert_eq(parse_outcome("$[ 0 , 1 ]"), Ok("ok"))
  assert_eq(parse_outcome("$[?( @.k == 'v' )]"), Ok("ok"))
  assert_eq(parse_outcome("$[?@.k=='v']"), Ok("ok"))
  assert_eq(parse_outcome("$[?(@.k=='v' && @.j==1 || @.i)]"), Ok("ok"))
  // ! 非：规划附录 A notexpr（可叠、可作用于整个 comparison、可包括号组）；
  // && / || 无空格时不得吞进字段名（name_char 排除 & |）
  assert_eq(parse_outcome("$[?(!@.k)]"), Ok("ok"))
  assert_eq(parse_outcome("$[?(!@.k=='v')]"), Ok("ok"))
  assert_eq(parse_outcome("$[?(!(@.a || @.b))]"), Ok("ok"))
  assert_eq(parse_outcome("$[?(!(!@.a))]"), Ok("ok"))
  assert_eq(parse_outcome("$[?(@.a&&@.b)]"), Ok("ok"))
  assert_eq(parse_outcome("$[?(@.a||@.b)]"), Ok("ok"))
  assert_eq(parse_outcome("$[?(@.k=='v'&&!@.j)]"), Ok("ok"))
  // $ 根路径操作数（附录 A operand := '@' relpath | '$' relpath | literal）
  assert_eq(parse_outcome("$[?(@.id==$.id)]"), Ok("ok"))
  assert_eq(parse_outcome("$.meta.flags[?(@==$.meta.version)]"), Ok("ok"))
}

///|
test "解析反例：递归 / 函数 / 模板 / 规范整数 / 步长 / 截断都拒" {
  assert_eq(parse_outcome(""), Err("查询串不能为空（整份文档用 $）"))
  // .. 递归三种出现位置都拒
  assert_true(parse_outcome("..") is Err(_))
  assert_true(parse_outcome("$..a") is Err(_))
  assert_true(parse_outcome("$.a..b") is Err(_))
  assert_true(parse_outcome("$[?(@.a..b)]") is Err(_))
  // 空名字 / 裸空格
  assert_true(parse_outcome("$.") is Err(_))
  assert_true(parse_outcome("$.a.") is Err(_))
  assert_true(parse_outcome(".a b") is Err(_))
  assert_true(parse_outcome("$.a ") is Err(_))
  // 括号截断 / 空 [] / 缺成员
  assert_true(parse_outcome("$[") is Err(_))
  assert_true(parse_outcome("$[0") is Err(_))
  assert_true(parse_outcome("[]") is Err(_))
  assert_true(parse_outcome("$[a]") is Err(_))
  assert_true(parse_outcome("$[0,]") is Err(_))
  // 规范整数：前导零与 -0
  assert_true(parse_outcome("$[01]") is Err(_))
  assert_true(parse_outcome("$[-0]") is Err(_))
  // 切片：步长 0 / 第二冒号后缺步长
  assert_true(parse_outcome("$[1:2:0]") is Err(_))
  assert_true(parse_outcome("$[::]") is Err(_))
  assert_true(parse_outcome("$[1:2:]") is Err(_))
  // 过滤器截断与坏比较符
  assert_true(parse_outcome("$[?]") is Err(_))
  assert_true(parse_outcome("$[?()]") is Err(_))
  assert_true(parse_outcome("$[?(true)]") is Err(_))
  assert_true(parse_outcome("$[?(@.k=)]") is Err(_))
  assert_true(parse_outcome("$[?(@.k==)]") is Err(_))
  assert_true(parse_outcome("$[?(@.k=='v'") is Err(_))
  assert_true(parse_outcome("$[?(@.k=='a' &&)]") is Err(_))
  // 单个 & / | 落「意外字符」（不吞名字也不含糊当 && / ||）
  assert_true(parse_outcome("$[?(@.a&@.b)]") is Err(_))
  assert_true(parse_outcome("$[?(@.a|@.b)]") is Err(_))
  assert_true(parse_outcome("$[?(@.a&)]") is Err(_))
  // 过滤器路径里的并集 / 嵌套过滤器不支持（! 是正例，见解析正例）
  assert_true(parse_outcome("$[?(@.a[0,1]=='x')]") is Err(_))
  assert_true(parse_outcome("$[?(@[?(@.b)])]") is Err(_))
  // 字符串字面量没闭合
  assert_true(parse_outcome("$['a") is Err(_))
  // 函数调用形状（.count()）落在「意外字符」
  assert_true(parse_outcome("$.count()") is Err(_))
  // 模板花括号是保留字符，不会静默当名字
  assert_true(parse_outcome("$.a{{x}}") is Err(_))
}

///|
test "求值：根 / 名字 / 下标（含负下标回卷）/ 类型不符贡献零节点" {
  let root = jsonpath_fixture()
  // 求值输出恒为数组：整份文档、单值、无命中都是数组
  assert_eq(jtext(eval_ok(root, "$")), jtext([root]))
  assert_eq(jtext(eval_ok(root, ".id")), "\"s1\"")
  assert_eq(jtext(eval_ok(root, "$.id")), "\"s1\"")
  assert_eq(jtext(eval_ok(root, "id")), "\"s1\"")
  // 名字无命中 → 空数组（不是错误）
  assert_eq(eval_ok(root, "$.nope").length(), 0)
  // 名字在数组上 / 下标在对象上：类型不符 → 空数组
  assert_eq(eval_ok(root, ".messages.name").length(), 0)
  assert_eq(eval_ok(root, "$.meta[0]").length(), 0)
  // 下标与负下标
  assert_eq(jtext(eval_ok(root, ".messages[0].role")), "\"user\"")
  assert_eq(jtext(eval_ok(root, ".messages[-1].role")), "\"toolResult\"")
  assert_eq(jtext(eval_ok(root, ".messages[-3].role")), "\"user\"")
  // 越界（正向 / 负向回卷不过来）→ 空
  assert_eq(eval_ok(root, ".messages[3]").length(), 0)
  assert_eq(eval_ok(root, ".messages[-4]").length(), 0)
}

///|
test "求值：通配 / 切片矩阵（正反向、负端点回卷、步长）/ 并集不去重" {
  let root = jsonpath_fixture()
  // 通配：对象取值（插入序）、数组取元素、标量贡献零；通配不递归进数组
  assert_eq(jtext(eval_ok(root, ".messages[*].role")), "\"user\",\"assistant\",\"toolResult\"")
  assert_eq(eval_ok(root, "$.*.role").length(), 0)
  assert_eq(jtext(eval_ok(root, ".tags[*]")), "\"x\",\"y\",\"x\"")
  assert_eq(eval_ok(root, "$.id[*]").length(), 0)
  // 切片
  assert_eq(jtext(eval_ok(root, "$.meta.flags[1:3]")), "2,3")
  assert_eq(jtext(eval_ok(root, "$.meta.flags[:2]")), "1,2")
  assert_eq(jtext(eval_ok(root, "$.meta.flags[3:]")), "4,5")
  assert_eq(jtext(eval_ok(root, "$.meta.flags[::2]")), "1,3,5")
  assert_eq(jtext(eval_ok(root, "$.meta.flags[1:4:2]")), "2,4")
  assert_eq(jtext(eval_ok(root, "$.meta.flags[-2:]")), "4,5")
  assert_eq(jtext(eval_ok(root, "$.meta.flags[-3:-1]")), "3,4")
  assert_eq(jtext(eval_ok(root, "$.meta.flags[::-1]")), "5,4,3,2,1")
  assert_eq(jtext(eval_ok(root, "$.meta.flags[::-2]")), "5,3,1")
  // 越界端点夹取：起止互斥 → 空
  assert_eq(eval_ok(root, "$.meta.flags[10:20]").length(), 0)
  // 切片在对象 / 标量上 → 空
  assert_eq(eval_ok(root, "$.meta[0:1]").length(), 0)
  // 并集：按选择器序各贡献一次，不去重（[0,0] 两次；tags[0] 与 tags[2] 同值）
  assert_eq(jtext(eval_ok(root, "$.tags[0,2]")), "\"x\",\"x\"")
  assert_eq(jtext(eval_ok(root, "$.tags[0,0]")), "\"x\",\"x\"")
  // 混合并集：名字 + 名字各贡献一个节点（对象、字符串都行）
  assert_eq(eval_ok(root, "$['meta','id']").length(), 2)
  assert_eq(jtext(eval_ok(root, "$['tags','id'][1]")), "\"y\"")
  // 引号名字取特殊字符键
  assert_eq(jtext(eval_ok(root, "$['meta']['a.b']")), "\"点号键\"")
  assert_eq(jtext(eval_ok(root, "$['meta']['it\\'s']")), "\"引号键\"")
  // 裸名字取不到特殊键（名字是完整键，不做任何切分）
  assert_eq(eval_ok(root, "$.meta.a").length(), 0)
}

///|
test "求值：过滤器六种比较 / 存在测试 / && || 括号" {
  let root = jsonpath_fixture()
  // == 字符串 / 数字（整数与小数字面量同值）
  assert_eq(jtext(eval_ok(root, "$.messages[?(@.role=='assistant')].role")), "\"assistant\"")
  // 过滤器落在对象上时遍历的是成员值：根层匹配到 meta（meta.version==3）
  assert_eq(eval_ok(root, "$[?(@.version==3)]").length(), 1)
  // 成员值自身的比较用 @ 裸路径
  assert_eq(jtext(eval_ok(root, "$.meta[?(@==3)]")), "3")
  assert_eq(jtext(eval_ok(root, "$.meta[?(@==3.0)]")), "3")
  // != 是 == 的补：缺键（Nothing）vs 字面量也算不等
  assert_eq(eval_ok(root, "$.messages[?(@.tokens!=120)]").length(), 2)
  assert_eq(eval_ok(root, "$.messages[?(@.missing!='x')]").length(), 3)
  // 缺键 vs null 字面量：Nothing 不等于 null → 空
  assert_eq(eval_ok(root, "$.messages[?(@.missing==null)]").length(), 0)
  // 序比较只认 number：string 参与 → false
  assert_eq(jtext(eval_ok(root, "$.messages[?(@.tokens>50)].role")), "\"assistant\"")
  assert_eq(jtext(eval_ok(root, "$.messages[?(@.tokens>=120)].role")), "\"assistant\"")
  assert_eq(jtext(eval_ok(root, "$.messages[?(@.tokens<30)].role")), "\"user\"")
  assert_eq(jtext(eval_ok(root, "$.messages[?(@.tokens<=10)].role")), "\"user\"")
  assert_eq(eval_ok(root, "$.messages[?(@.role>'a')]").length(), 0)
  // 存在测试：键在即为真（值 false 也算存在）
  assert_eq(jtext(eval_ok(root, "$.messages[?(@.is_error)].role")), "\"toolResult\"")
  assert_eq(jtext(eval_ok(root, "$.messages[?(@.tool_calls)].role")), "\"assistant\"")
  // && / || / 括号组合
  assert_eq(
    jtext(eval_ok(root, "$.messages[?(@.role=='assistant' && @.tokens>100)].role")),
    "\"assistant\"",
  )
  assert_eq(
    eval_ok(root, "$.messages[?(@.role=='assistant' || @.tokens>100)]").length(),
    1,
  )
  assert_eq(
    eval_ok(root, "$.messages[?((@.role=='user' || @.role=='toolResult') && @.tokens<50)]").length(),
    2,
  )
  // @ 单独参与比较（元素本身）
  assert_eq(jtext(eval_ok(root, "$.tags[?(@=='x')]")), "\"x\",\"x\"")
  assert_eq(jtext(eval_ok(root, "$.meta.flags[?(@>2)]")), "3,4,5")
  // true / false 字面量
  assert_eq(jtext(eval_ok(root, "$.messages[?(@.is_error==false)].role")), "\"toolResult\"")
  // 过滤器路径带 [*]：存在语义自然给出「数组包含」
  assert_eq(
    jtext(eval_ok(root, "$.messages[?(@.tool_calls[*].id=='c1')].role")),
    "\"assistant\"",
  )
  // 根层过滤器经通配数组命中 meta（flags 含 4）
  assert_eq(eval_ok(root, "$[?(@.flags[*]==4)]").length(), 1)
  // RPath 对 RPath：两边都缺 → == 为真（Nothing == Nothing）
  assert_eq(eval_ok(root, "$.messages[?(@.a==@.b)]").length(), 3)
  // ! 非：存在取反 / 对整个 comparison 取反 / 包括号组（可叠）
  assert_eq(
    jtext(eval_ok(root, "$.messages[?(!@.tool_calls)].role")),
    "\"user\",\"toolResult\"",
  )
  assert_eq(
    jtext(eval_ok(root, "$.messages[?(!@.role=='assistant')].role")),
    "\"user\",\"toolResult\"",
  )
  assert_eq(
    jtext(eval_ok(root, "$.messages[?(!(@.role=='user'))].role")),
    "\"assistant\",\"toolResult\"",
  )
  assert_eq(
    jtext(eval_ok(root, "$.messages[?(!(!@.tokens))].role")),
    "\"user\",\"assistant\",\"toolResult\"",
  )
  // && / || 无空格：不吞字段名
  assert_eq(
    jtext(eval_ok(root, "$.messages[?(@.role&&@.tokens)].role")),
    "\"user\",\"assistant\",\"toolResult\"",
  )
  // $ 根路径操作数：右值相对根文档求值
  assert_eq(jtext(eval_ok(root, "$.meta.flags[?(@==$.meta.version)]")), "3")
  assert_eq(jtext(eval_ok(root, "$.meta.flags[?(@==$.id)]")).length(), 0)
  assert_eq(eval_ok(root, "$[?(@.version==$.meta.version)]").length(), 1)
}

///|
test "求值：链式组合（过滤后取字段 / 通配后过滤 / 过滤落在对象值上）" {
  let root = jsonpath_fixture()
  // 通配后接过滤器：标量与无匹配值贡献零节点，数组元素逐个过滤
  assert_eq(
    jtext(eval_ok(root, "$.*[?(@.role)].role")),
    "\"user\",\"assistant\",\"toolResult\"",
  )
  // 过滤后接下标 / 通配
  assert_eq(
    jtext(eval_ok(root, "$.messages[?(@.role=='assistant')].tool_calls[0].id")),
    "\"c1\"",
  )
  assert_eq(
    jtext(eval_ok(root, "$.messages[?(@.role=='assistant')].tool_calls[*].name")),
    "\"read\"",
  )
  // 切片与过滤叠加：切片选出对象后，过滤器遍历的是它们的成员值
  //（user 的 tokens 10、assistant 的 tokens 120，> 50 只剩 120）
  assert_eq(jtext(eval_ok(root, "$.messages[0:2][?(@>50)]")), "120")
  // 无命中的链式 → 空数组而非错误
  assert_eq(eval_ok(root, "$.messages[?(@.role=='user')].tool_calls[0]").length(), 0)
}
