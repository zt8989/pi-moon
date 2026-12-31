// JSONPath 子集解析与求值 —— `session get --jsonpath` 过滤的路径核心
// （规划附录 A 是唯一权威文法摘要）：
//
//   `$` 可省；`.name`；`[n]` / 负下标；`[start:end:step]` 切片；
//   `[*]` / `.*` 通配；`[a,b]` / `['a','b']` 并集；`[?(@.k==v)]` 过滤器
//   （支持 ! 非）。不支持：`..` 递归、函数、正则、脚本、模板 —— 一律
//   解析报错，不静默。
//
// 摘要未覆盖的细节取主流 JSONPath（RFC 9535）语义（选择逐条记录在
// worker_done 报告里供评审校对）：并集不去重（每个选择器按序各自贡献，
// [0,0] 出现两次）；数字 token 不落对象字面键（那是 JSON Pointer/6901
// 的已定案口径，JSONPath 按主流：对象上的数字键要用 ['1']）；切片按
// RFC 9535 §2.4.4 归一化（步长 0 是解析错误）；过滤器支持
// ==/!=/</<=/>/>= 六种比较、! 非与 &&/||/括号组合，右值可字面量 / @ 路径
// / $ 根路径，序比较只认 number；
// 路径无产出（Nothing）参与比较按 RFC 口径（两边都 Nothing 才算相等）。
//
// 求值输出恒为数组（nodelist）：无命中是空数组不是错误；类型不符
// （对象上取下标、标量上取键）也贡献零节点，同样不是错误。错误只来自
// 查询串本身不合法 —— 全部在解析期报出，求值期不失败。

///|
/// JSONPath 解析错误。path 是原样查询串，at 是出错处的字符下标
/// （0-based，定位提示用）。
pub(all) struct JsonPathError {
  path : String
  at : Int
  message : String
} derive(Eq, Debug)

///|
/// 并集成员：带引号的名字或数组下标。
pub(all) enum ChildSelector {
  PName(String)
  PIndex(Int)
} derive(Eq, Debug)

///|
/// 求值段（查询串按 `.` / `[` 切出的每一步）。
pub(all) enum Segment {
  /// 并集（含单项）：`[0]`、`['a']`、`[0,'a']`。
  Child(Array[ChildSelector])
  /// 通配：`[*]` / `.*`。
  Wildcard
  /// 切片 `[start:end:step]`；start / end 可缺省，step 已验非零。
  Slice(Int?, Int?, Int)
  /// 过滤器 `[?(…)]`。
  Filter(FilterExpr)
} derive(Eq)

///|
/// 过滤器里的相对路径选择器（@ 之后的子集；不支持嵌套过滤器与并集）。
pub(all) enum FilterSel {
  FName(String)
  FIndex(Int)
  FWildcard
} derive(Eq, Debug)

///|
pub(all) struct FilterPath {
  selectors : Array[FilterSel]
} derive(Eq, Debug)

///|
/// 过滤器表达式：存在测试（单边 @ 路径）、二元比较、! 非、&& / || 组合。
pub(all) enum FilterExpr {
  Exists(FilterPath)
  Compare(FilterPath, FilterOp, FilterOperand)
  Not(FilterExpr)
  And(FilterExpr, FilterExpr)
  Or(FilterExpr, FilterExpr)
} derive(Eq)

///|
pub(all) enum FilterOp {
  OpEq
  OpNe
  OpLt
  OpLe
  OpGt
  OpGe
} derive(Eq, Debug)

///|
/// 比较右值：字面量（字符串 / 数字 / true / false / null）、@ 相对路径
/// （相对当前元素）或 $ 根路径（规划附录 A：operand := '@' relpath |
/// '$' relpath | literal）。
pub(all) enum FilterOperand {
  Lit(Json)
  RPath(FilterPath)
  RootPath(FilterPath)
} derive(Eq)

///|
fn is_digit(ch : Char) -> Bool {
  ch >= '0' && ch <= '9'
}

///|
/// 名字字符：排除结构性 / 运算符字符。名字停在第一个保留字符上 ——
/// 函数调用的 `(`、模板的 `{` 之类都会落到「意外字符」报错，不静默吞掉。
fn name_char(ch : Char) -> Bool {
  match ch {
    '.' | '[' | ']' | '(' | ')' | '@' | '$' | '*' | '?' | ',' | ':' | '='
    | '<' | '>' | '!' | '\'' | '"' | '\\' | '{' | '}' | '&' | '|' | ' '
    | '\t' | '\n' | '\r' => false
    _ => true
  }
}

///|
struct Parser {
  chars : Array[Char]
  mut pos : Int
  path : String
}

///|
fn Parser::error(self : Parser, at : Int, message : String) -> JsonPathError {
  { path: self.path, at, message }
}

///|
fn Parser::error_here(self : Parser, message : String) -> JsonPathError {
  self.error(self.pos, message)
}

///|
fn Parser::eof(self : Parser) -> Bool {
  self.pos >= self.chars.length()
}

///|
/// 往后看 offset 处是不是数字（越界 = 否）。
fn Parser::digit_at(self : Parser, offset : Int) -> Bool {
  match self.peek_at(offset) {
    Some(ch) => is_digit(ch)
    None => false
  }
}

///|
fn Parser::peek(self : Parser) -> Char? {
  if self.eof() {
    None
  } else {
    Some(self.chars[self.pos])
  }
}

///|
fn Parser::peek_at(self : Parser, offset : Int) -> Char? {
  if self.pos + offset < self.chars.length() {
    Some(self.chars[self.pos + offset])
  } else {
    None
  }
}

///|
/// 括号内 / 过滤器内的空白（RFC 9535 只允许空格与制表符）。
fn Parser::skip_ws(self : Parser) -> Unit {
  let mut running = true
  while running {
    match self.peek() {
      Some(' ') | Some('\t') => self.pos = self.pos + 1
      _ => running = false
    }
  }
}

///|
fn Parser::expect_char(
  self : Parser,
  ch : Char,
) -> Result[Unit, JsonPathError] {
  match self.peek() {
    Some(got) if got == ch => {
      self.pos = self.pos + 1
      Ok(())
    }
    _ => Err(self.error_here("缺 " + ch.to_string() + "（查询串在这里截断了）"))
  }
}

///|
/// 吃掉连续数字，返回个数（不校验语法，语法由调用方负责）。
fn Parser::take_digits(self : Parser) -> Int {
  let mut count = 0
  let mut running = true
  while running {
    match self.peek() {
      Some(ch) if is_digit(ch) => {
        self.pos = self.pos + 1
        count = count + 1
      }
      _ => running = false
    }
  }
  count
}

///|
/// 规范十进制整数（下标 / 切片端点 / 步长共用）：`0` 或 `-?` 非零首位
/// + 数字（RFC 9535 int；-0 / 前导零 / +1 / 1.0 都拒绝）。≤ 9 位防溢出，
/// 与 pointer.mbt 的 array_index 同一口径。
fn Parser::parse_canonical_int(self : Parser) -> Result[Int, JsonPathError] {
  let start = self.pos
  let mut negative = false
  if self.peek() == Some('-') {
    negative = true
    self.pos = self.pos + 1
  }
  if self.eof() || !is_digit(self.chars[self.pos]) {
    return Err(
      self.error_here("这里要是十进制整数（RFC 9535 规范形式：无前导零，-0 不合法）"),
    )
  }
  let first_digit = self.pos
  let digits = self.take_digits()
  if digits > 1 && self.chars[first_digit] == '0' {
    return Err(self.error(start, "整数有前导零（RFC 9535 规范形式）"))
  }
  if digits > 9 {
    return Err(self.error(start, "整数超过 9 位（防溢出上限，与 JSON Pointer 同口径）"))
  }
  let mut value = 0
  for index in first_digit..<self.pos {
    value = value * 10 + (self.chars[index].to_int() - 48)
  }
  if negative && value == 0 {
    return Err(self.error(start, "-0 不合法（RFC 9535：负号只接非零首位）"))
  }
  if negative {
    value = -value
  }
  Ok(value)
}

///|
/// 过滤器里的字符串字面量：'…' 或 "…"，反斜杠转义下一字符（RFC 9535：
/// 必须可转义的只有引号与反斜杠，其余转义按字面取字符，不解释 \n）。
/// 裸换行不允许。
fn Parser::parse_string_literal(self : Parser) -> Result[String, JsonPathError] {
  let quote = match self.peek() {
    Some('\'') => '\''
    Some('"') => '"'
    _ => return Err(self.error_here("这里要是带引号的字符串（'…' 或 \"…\"）"))
  }
  self.pos = self.pos + 1
  let sb = StringBuilder()
  while self.pos < self.chars.length() {
    let ch = self.chars[self.pos]
    if ch == quote {
      self.pos = self.pos + 1
      return Ok(sb.to_string())
    }
    if ch == '\\' {
      if self.pos + 1 >= self.chars.length() {
        return Err(self.error_here("反斜杠后面没字符了"))
      }
      sb.write_char(self.chars[self.pos + 1])
      self.pos = self.pos + 2
      continue
    }
    if ch == '\n' || ch == '\r' {
      return Err(self.error_here("字符串里不允许裸换行"))
    }
    sb.write_char(ch)
    self.pos = self.pos + 1
  }
  Err(self.error_here("字符串没闭合（缺 " + quote.to_string() + "）"))
}

///|
/// 过滤器里的数字字面量：JSON 数字语法（-? 数字 [. 数字] [e 指数]）。
/// 收集后交给 @json.parse 复检并取 Double。
fn Parser::parse_number_literal(self : Parser) -> Result[Double, JsonPathError] {
  let start = self.pos
  if self.peek() == Some('-') {
    self.pos = self.pos + 1
  }
  if self.eof() || !is_digit(self.chars[self.pos]) {
    return Err(self.error_here("这里要是数字字面量"))
  }
  let first_digit = self.pos
  if self.chars[first_digit] == '0' && self.digit_at(1) {
    return Err(self.error(start, "数字有前导零（JSON 数字语法不允许）"))
  }
  let _ = self.take_digits()
  if self.peek() == Some('.') {
    self.pos = self.pos + 1
    if self.take_digits() == 0 {
      return Err(self.error(start, "小数点后要有数字"))
    }
  }
  if self.peek() is Some('e') || self.peek() is Some('E') {
    self.pos = self.pos + 1
    if self.peek() is Some('+') || self.peek() is Some('-') {
      self.pos = self.pos + 1
    }
    if self.take_digits() == 0 {
      return Err(self.error(start, "指数后要有数字"))
    }
  }
  let text = self.path[start:self.pos].to_owned()
  let parsed : Json = (@json.parse(text) catch { _ => Json::null() })
  match parsed {
    Number(value, ..) => Ok(value)
    _ => Err(self.error(start, "数字字面量解析失败：" + text))
  }
}

///|
/// 过滤器里的 true / false / null 字面量（要求完整单词）。
fn Parser::parse_word_literal(self : Parser) -> Result[Json, JsonPathError] {
  let start = self.pos
  let sb = StringBuilder()
  let mut running = true
  while running {
    match self.peek() {
      Some(ch) if (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') => {
        sb.write_char(ch)
        self.pos = self.pos + 1
      }
      _ => running = false
    }
  }
  match sb.to_string() {
    "true" => Ok(Json::boolean(true))
    "false" => Ok(Json::boolean(false))
    "null" => Ok(Json::null())
    other =>
      Err(self.error(start, "字面量只认 true / false / null（got: " + other + "）"))
  }
}

///|
/// 过滤器里的 @ 相对路径：`.name` / `.*` / `['name']` / `["name"]` / `[n]`
/// / `[*]` 的任意序列；空序列 = @ 本身（拿整个元素参与比较）。
fn Parser::parse_filter_path(self : Parser) -> Result[FilterPath, JsonPathError] {
  let selectors : Array[FilterSel] = []
  let mut running = true
  while running {
    match self.peek() {
      Some('.') => {
        self.pos = self.pos + 1
        if self.peek() == Some('.') {
          return Err(self.error_here("过滤器路径里不支持递归 .."))
        }
        match self.peek() {
          Some('*') => {
            self.pos = self.pos + 1
            selectors.push(FWildcard)
          }
          Some(ch) if name_char(ch) =>
            match self.parse_name_run() {
              Ok(name) => selectors.push(FName(name))
              Err(err) => return Err(err)
            }
          _ => return Err(self.error_here(". 后要跟字段名或 *"))
        }
      }
      Some('[') => {
        self.pos = self.pos + 1
        self.skip_ws()
        let sel : FilterSel = match self.peek() {
          Some('*') => {
            self.pos = self.pos + 1
            FWildcard
          }
          Some('\'') | Some('"') =>
            match self.parse_string_literal() {
              Ok(name) => FName(name)
              Err(err) => return Err(err)
            }
          Some(ch) if ch == '-' || is_digit(ch) =>
            match self.parse_canonical_int() {
              Ok(index) => FIndex(index)
              Err(err) => return Err(err)
            }
          _ =>
            return Err(
              self.error_here("过滤器路径的 [] 里只支持下标 / 带引号名字 / *（不支持并集与过滤器）"),
            )
        }
        self.skip_ws()
        match self.expect_char(']') {
          Ok(_) => selectors.push(sel)
          Err(err) => return Err(err)
        }
      }
      _ => running = false
    }
  }
  Ok({ selectors })
}

///|
/// 从当前位置吃一个裸名字（连续的 name_char）。
fn Parser::parse_name_run(self : Parser) -> Result[String, JsonPathError] {
  let start = self.pos
  let sb = StringBuilder()
  let mut running = true
  while running {
    match self.peek() {
      Some(ch) if name_char(ch) => {
        sb.write_char(ch)
        self.pos = self.pos + 1
      }
      _ => running = false
    }
  }
  let name = sb.to_string()
  if name.is_empty() {
    Err(self.error(start, "字段名不能为空"))
  } else {
    Ok(name)
  }
}

///|
/// 过滤器比较符：== / != / < / <= / > / >=。
fn Parser::parse_filter_op(self : Parser) -> Result[FilterOp, JsonPathError] {
  let first = match self.peek() {
    Some(ch) => ch
    None => return Err(self.error_here("比较符缺失"))
  }
  let second = self.peek_at(1)
  match (first, second) {
    ('=', Some('=')) => {
      self.pos = self.pos + 2
      Ok(OpEq)
    }
    ('!', Some('=')) => {
      self.pos = self.pos + 2
      Ok(OpNe)
    }
    ('<', Some('=')) => {
      self.pos = self.pos + 2
      Ok(OpLe)
    }
    ('>', Some('=')) => {
      self.pos = self.pos + 2
      Ok(OpGe)
    }
    ('=', _) => Err(self.error_here("相等比较要写 ==（单个 = 不行）"))
    ('<', _) => {
      self.pos = self.pos + 1
      Ok(OpLt)
    }
    ('>', _) => {
      self.pos = self.pos + 1
      Ok(OpGt)
    }
    _ => Err(self.error_here("比较符只支持 == != < <= > >="))
  }
}

///|
/// 比较右值：字面量、@ 相对路径或 $ 根路径。
fn Parser::parse_filter_operand(
  self : Parser,
) -> Result[FilterOperand, JsonPathError] {
  self.skip_ws()
  match self.peek() {
    Some('@') => {
      self.pos = self.pos + 1
      match self.parse_filter_path() {
        Ok(path) => Ok(RPath(path))
        Err(err) => Err(err)
      }
    }
    Some('$') => {
      self.pos = self.pos + 1
      match self.parse_filter_path() {
        Ok(path) => Ok(RootPath(path))
        Err(err) => Err(err)
      }
    }
    Some('\'') | Some('"') =>
      match self.parse_string_literal() {
        Ok(text) => Ok(Lit(jstr(text)))
        Err(err) => Err(err)
      }
    Some(ch) if ch == '-' || is_digit(ch) =>
      match self.parse_number_literal() {
        Ok(value) => Ok(Lit(Json::number(value)))
        Err(err) => Err(err)
      }
    Some('t') | Some('f') | Some('n') =>
      match self.parse_word_literal() {
        Ok(value) => Ok(Lit(value))
        Err(err) => Err(err)
      }
    _ =>
      Err(
        self.error_here("比较右侧要是字面量（字符串 / 数字 / true / false / null）或 @ 路径"),
      )
  }
}

///|
/// 过滤器原子：括号组、! 非（可叠：!(!@.a && @.b)、!!@.a）、@ 路径
/// （带比较符 → 比较，! 作用于整个 comparison；不带 → 存在测试）。
fn Parser::parse_filter_atom(self : Parser) -> Result[FilterExpr, JsonPathError] {
  self.skip_ws()
  match self.peek() {
    Some('(') => {
      self.pos = self.pos + 1
      let inner = match self.parse_filter_or() {
        Ok(inner) => inner
        Err(err) => return Err(err)
      }
      self.skip_ws()
      match self.expect_char(')') {
        Ok(_) => Ok(inner)
        Err(err) => Err(err)
      }
    }
    Some('!') => {
      self.pos = self.pos + 1
      match self.parse_filter_atom() {
        Ok(inner) => Ok(Not(inner))
        Err(err) => Err(err)
      }
    }
    Some('@') => {
      self.pos = self.pos + 1
      let path = match self.parse_filter_path() {
        Ok(path) => path
        Err(err) => return Err(err)
      }
      self.skip_ws()
      match self.peek() {
        Some('=') | Some('!') | Some('<') | Some('>') => {
          let op = match self.parse_filter_op() {
            Ok(op) => op
            Err(err) => return Err(err)
          }
          let operand = match self.parse_filter_operand() {
            Ok(operand) => operand
            Err(err) => return Err(err)
          }
          Ok(Compare(path, op, operand))
        }
        _ => Ok(Exists(path))
      }
    }
    _ =>
      Err(self.error_here("过滤器条件要以 @ 开头（形如 @.k==v）或用括号分组"))
  }
}

///|
/// && 结合（优先级高于 ||）。
fn Parser::parse_filter_and(self : Parser) -> Result[FilterExpr, JsonPathError] {
  let mut left = match self.parse_filter_atom() {
    Ok(left) => left
    Err(err) => return Err(err)
  }
  let mut running = true
  while running {
    self.skip_ws()
    if self.peek() == Some('&') && self.peek_at(1) == Some('&') {
      self.pos = self.pos + 2
      let right = match self.parse_filter_atom() {
        Ok(right) => right
        Err(err) => return Err(err)
      }
      left = And(left, right)
    } else {
      running = false
    }
  }
  Ok(left)
}

///|
/// || 结合（优先级最低）。
fn Parser::parse_filter_or(self : Parser) -> Result[FilterExpr, JsonPathError] {
  let mut left = match self.parse_filter_and() {
    Ok(left) => left
    Err(err) => return Err(err)
  }
  let mut running = true
  while running {
    self.skip_ws()
    if self.peek() == Some('|') && self.peek_at(1) == Some('|') {
      self.pos = self.pos + 2
      let right = match self.parse_filter_and() {
        Ok(right) => right
        Err(err) => return Err(err)
      }
      left = Or(left, right)
    } else {
      running = false
    }
  }
  Ok(left)
}

///|
/// `[` 之后到 `]` 的内容：通配 / 过滤器 / 切片 / 并集（含单项）。
/// 调用时 pos 已越过 `[`；返回时 pos 越过 `]`。
fn Parser::parse_bracket(self : Parser) -> Result[Segment, JsonPathError] {
  self.skip_ws()
  match self.peek() {
    Some('*') => {
      self.pos = self.pos + 1
      self.skip_ws()
      match self.expect_char(']') {
        Ok(_) => Ok(Wildcard)
        Err(err) => Err(err)
      }
    }
    Some('?') => {
      self.pos = self.pos + 1
      self.skip_ws()
      let parenthesized = self.peek() == Some('(')
      if parenthesized {
        self.pos = self.pos + 1
      }
      let expr = match self.parse_filter_or() {
        Ok(expr) => expr
        Err(err) => return Err(err)
      }
      self.skip_ws()
      if parenthesized {
        match self.expect_char(')') {
          Ok(_) => ()
          Err(err) => return Err(err)
        }
        self.skip_ws()
      }
      match self.expect_char(']') {
        Ok(_) => Ok(Filter(expr))
        Err(err) => Err(err)
      }
    }
    _ => self.parse_bracket_union_or_slice()
  }
}

///|
/// `[` 里的下标 / 切片 / 并集：先吃一个可选整数，看后面跟的是 `:`（切片）
/// 还是 `,` / `]`（并集成员）。
fn Parser::parse_bracket_union_or_slice(
  self : Parser,
) -> Result[Segment, JsonPathError] {
  let first : Int? = match self.peek() {
    Some(ch) if ch == '-' || is_digit(ch) => {
      let value = match self.parse_canonical_int() {
        Ok(value) => value
        Err(err) => return Err(err)
      }
      self.skip_ws()
      Some(value)
    }
    _ => None
  }
  if self.peek() == Some(':') {
    return self.parse_bracket_slice(first)
  }
  let items : Array[ChildSelector] = []
  match first {
    Some(index) => items.push(PIndex(index))
    None =>
      // 首成员不是整数：要么是带引号名字，要么就不合法。
      match self.peek() {
        Some('\'') | Some('"') => {
          let name = match self.parse_string_literal() {
            Ok(name) => name
            Err(err) => return Err(err)
          }
          items.push(PName(name))
          self.skip_ws()
        }
        _ =>
          return Err(
            self.error_here("[] 里要给下标 / 带引号名字 / 切片 / 过滤器（空 [] 不合法）"),
          )
      }
  }
  let mut running = true
  while running {
    if self.peek() == Some(',') {
      self.pos = self.pos + 1
      self.skip_ws()
      match self.peek() {
        Some('\'') | Some('"') =>
          match self.parse_string_literal() {
            Ok(name) => items.push(PName(name))
            Err(err) => return Err(err)
          }
        Some(ch) if ch == '-' || is_digit(ch) =>
          match self.parse_canonical_int() {
            Ok(index) => {
              items.push(PIndex(index))
              self.skip_ws()
            }
            Err(err) => return Err(err)
          }
        _ => return Err(self.error_here("并集成员要是下标或带引号的名字（缺成员）"))
      }
    } else {
      running = false
    }
  }
  match self.expect_char(']') {
    Ok(_) => Ok(Child(items))
    Err(err) => Err(err)
  }
}

///|
/// 切片 `[start:end:step]`：start / end 可缺省（first 已吃掉的可选整数是
/// start）；第二个冒号后步长必填（RFC 9535 文法），且不能为 0。
fn Parser::parse_bracket_slice(
  self : Parser,
  first : Int?,
) -> Result[Segment, JsonPathError] {
  self.pos = self.pos + 1 // ':'
  self.skip_ws()
  let second : Int? = match self.peek() {
    Some(ch) if ch == '-' || is_digit(ch) => {
      let value = match self.parse_canonical_int() {
        Ok(value) => value
        Err(err) => return Err(err)
      }
      self.skip_ws()
      Some(value)
    }
    _ => None
  }
  let mut step = 1
  if self.peek() == Some(':') {
    self.pos = self.pos + 1
    self.skip_ws()
    match self.peek() {
      Some(ch) if ch == '-' || is_digit(ch) => {
        let value = match self.parse_canonical_int() {
          Ok(value) => value
          Err(err) => return Err(err)
        }
        self.skip_ws()
        if value == 0 {
          return Err(self.error_here("切片步长不能为 0"))
        }
        step = value
      }
      _ =>
        return Err(self.error_here("第二个冒号后要给步长（写不开就省略整段 :step）"))
    }
  }
  match self.expect_char(']') {
    Ok(_) => Ok(Slice(first, second, step))
    Err(err) => Err(err)
  }
}

///|
/// 查询串 → 求值段序列。`$` 可省；开头允许一个裸名字（`$.a` ≡ `.a` ≡
/// `a`，主流实现普遍接受）；之后每段必须以 `.` 或 `[` 引导。
pub fn parse_jsonpath(query : String) -> Result[Array[Segment], JsonPathError] {
  if query.is_empty() {
    return Err({ path: query, at: 0, message: "查询串不能为空（整份文档用 $）" })
  }
  let chars : Array[Char] = []
  for ch in query {
    chars.push(ch)
  }
  let parser : Parser = { chars, pos: 0, path: query }
  let segments : Array[Segment] = []
  if parser.peek() == Some('$') {
    parser.pos = parser.pos + 1
  }
  if !parser.eof() {
    let ch = parser.chars[parser.pos]
    if ch != '.' && ch != '[' {
      if !name_char(ch) {
        return Err(
          parser.error_here("查询要以 $ / . / [ 开头（意外字符 " + ch.to_string() + "）"),
        )
      }
      let name = match parser.parse_name_run() {
        Ok(name) => name
        Err(err) => return Err(err)
      }
      segments.push(Child([PName(name)]))
    }
  }
  while !parser.eof() {
    let ch = parser.chars[parser.pos]
    if ch == '.' {
      parser.pos = parser.pos + 1
      if parser.peek() == Some('.') {
        return Err(parser.error_here("递归 .. 不支持（本子集不含 descendant 扫描）"))
      }
      match parser.peek() {
        Some('*') => {
          parser.pos = parser.pos + 1
          segments.push(Wildcard)
        }
        Some(c) if name_char(c) =>
          match parser.parse_name_run() {
            Ok(name) => segments.push(Child([PName(name)]))
            Err(err) => return Err(err)
          }
        _ => return Err(parser.error_here(". 后要跟字段名或 *（不接受空名字）"))
      }
    } else if ch == '[' {
      parser.pos = parser.pos + 1
      match parser.parse_bracket() {
        Ok(seg) => segments.push(seg)
        Err(err) => return Err(err)
      }
    } else {
      return Err(
        parser.error_here(
          "意外字符 " +
          ch.to_string() +
          "（本子集只支持 .name / [n] / 切片 / [*] / 并集 / [?(…)]；..、函数、正则、脚本、模板都不支持）",
        ),
      )
    }
  }
  Ok(segments)
}

///|
/// 求值：对 nodelist 逐段应用，输出恒为数组。
pub fn eval_jsonpath(
  root : Json,
  query : String,
) -> Result[Array[Json], JsonPathError] {
  match parse_jsonpath(query) {
    Ok(segments) => Ok(eval_segments(root, segments))
    Err(err) => Err(err)
  }
}

///|
fn eval_segments(root : Json, segments : Array[Segment]) -> Array[Json] {
  let mut current : Array[Json] = [root]
  for seg in segments {
    current = eval_segment(seg, current, root)
  }
  current
}

///|
fn eval_segment(
  seg : Segment,
  nodes : Array[Json],
  root : Json,
) -> Array[Json] {
  let out : Array[Json] = []
  for node in nodes {
    match seg {
      Child(selectors) =>
        for selector in selectors {
          apply_child(selector, node, out)
        }
      Wildcard => apply_wildcard(node, out)
      Slice(start, end, step) => apply_slice(node, start, end, step, out)
      Filter(expr) =>
        match node {
          Array(items) =>
            for item in items {
              if filter_matches(expr, item, root) {
                out.push(item)
              }
            }
          Object(map) =>
            for _, value in map {
              if filter_matches(expr, value, root) {
                out.push(value)
              }
            }
          _ => ()
        }
    }
  }
  out
}

///|
/// 单个并集成员的应用：名字要对象、下标要数组；负下标回卷；越界 /
/// 类型不符贡献零节点（不是错误）。
fn apply_child(selector : ChildSelector, node : Json, out : Array[Json]) -> Unit {
  match selector {
    PName(name) =>
      match node {
        Object(map) =>
          match map.get(name) {
            Some(value) => out.push(value)
            None => ()
          }
        _ => ()
      }
    PIndex(index) =>
      match node {
        Array(items) => {
          let length = items.length()
          let resolved = if index >= 0 { index } else { length + index }
          if resolved >= 0 && resolved < length {
            out.push(items[resolved])
          }
        }
        _ => ()
      }
  }
}

///|
fn apply_wildcard(node : Json, out : Array[Json]) -> Unit {
  match node {
    Object(map) =>
      for _, value in map {
        out.push(value)
      }
    Array(items) =>
      for value in items {
        out.push(value)
      }
    _ => ()
  }
}

///|
/// 切片端点归一化（RFC 9535 §2.4.4）：负值回卷（len+v），再夹到
/// [lower, upper]。step>0 时 lower=0 / upper=len，缺省 start=0 / end=len；
/// step<0 时 lower=-1 / upper=len-1，缺省 start=len-1 / end=-1（反向扫）。
fn slice_norm(
  value : Int?,
  default : Int,
  len : Int,
  lower : Int,
  upper : Int,
) -> Int {
  let raw = match value {
    Some(x) => x
    None => return default
  }
  let resolved = if raw >= 0 { raw } else { len + raw }
  if resolved < lower {
    lower
  } else if resolved > upper {
    upper
  } else {
    resolved
  }
}

///|
fn apply_slice(
  node : Json,
  start : Int?,
  end : Int?,
  step : Int,
  out : Array[Json],
) -> Unit {
  match node {
    Array(items) => {
      let len = items.length()
      if step > 0 {
        let from = slice_norm(start, 0, len, 0, len)
        let to = slice_norm(end, len, len, 0, len)
        let mut index = from
        while index < to {
          out.push(items[index])
          index = index + step
        }
      } else {
        let from = slice_norm(start, len - 1, len, -1, len - 1)
        let to = slice_norm(end, -1, len, -1, len - 1)
        let mut index = from
        while index > to {
          out.push(items[index])
          index = index + step
        }
      }
    }
    _ => ()
  }
}

///|
/// 过滤器路径求值：选择器逐段应用（与顶层并集成员同语义）。
fn eval_fpath(path : FilterPath, node : Json) -> Array[Json] {
  let mut current : Array[Json] = [node]
  for selector in path.selectors {
    let out : Array[Json] = []
    for node in current {
      match selector {
        FName(name) => apply_child(PName(name), node, out)
        FIndex(index) => apply_child(PIndex(index), node, out)
        FWildcard => apply_wildcard(node, out)
      }
    }
    current = out
  }
  current
}

///|
/// == 的 nodelist 语义（RFC 9535）：两边都空（都是 Nothing）→ true；
/// 一边空一边有值 → false；都有值 → 任一对相等即 true（存在语义）。
fn json_nodes_equal(left : Array[Json], right : Array[Json]) -> Bool {
  if left.is_empty() && right.is_empty() {
    return true
  }
  if left.is_empty() || right.is_empty() {
    return false
  }
  for l in left {
    for r in right {
      if l == r {
        return true
      }
    }
  }
  false
}

///|
/// 序比较（< <= > >=）：任一节点对都是 number 才比，否则 false
/// （RFC 9535：序只定义在 number 上；Nothing 参与 → 无可比对 → false）。
fn any_ordered(
  left : Array[Json],
  right : Array[Json],
  cmp : (Double, Double) -> Bool,
) -> Bool {
  for l in left {
    for r in right {
      match (l, r) {
        (Number(a, ..), Number(b, ..)) =>
          if cmp(a, b) {
            return true
          }
        _ => ()
      }
    }
  }
  false
}

///|
fn filter_matches(expr : FilterExpr, node : Json, root : Json) -> Bool {
  match expr {
    Exists(path) => !eval_fpath(path, node).is_empty()
    Not(inner) => !filter_matches(inner, node, root)
    And(left, right) =>
      filter_matches(left, node, root) && filter_matches(right, node, root)
    Or(left, right) =>
      filter_matches(left, node, root) || filter_matches(right, node, root)
    Compare(path, op, operand) => {
      let left = eval_fpath(path, node)
      let right : Array[Json] = match operand {
        Lit(json) => [json]
        RPath(other) => eval_fpath(other, node)
        // $ 根路径：相对根文档求值（规划附录 A / §3.3「$ 指根」）。
        RootPath(other) => eval_fpath(other, root)
      }
      match op {
        OpEq => json_nodes_equal(left, right)
        // != 是 == 的逻辑补（RFC 9535）：Nothing vs 字面量也算「不等」。
        OpNe => !json_nodes_equal(left, right)
        OpLt => any_ordered(left, right, fn(a, b) { a < b })
        OpLe => any_ordered(left, right, fn(a, b) { a <= b })
        OpGt => any_ordered(left, right, fn(a, b) { a > b })
        OpGe => any_ordered(left, right, fn(a, b) { a >= b })
      }
    }
  }
}
