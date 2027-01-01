// system prompt 的固定开销与内容口径（js + native 都跑，纯函数不摸文件系统）。
//
// 「每次调用固定开销」= system prompt 字符数 + 每个声明工具的
// name + description + parameters 字符数（对账口径见 glm54-plan-oppi
// docs/plans/oppi-p1-p4.md §3.3；ceil(chars/4) 折 token）。
// 会话自改的细节用法在 `session` 技能全文里（首启物化），prompt 只留指引。

///|
/// bash-only、无上下文、无技能场景的 system prompt（固定开销的场景基线）。
fn bare_bash_prompt() -> String {
  build_system_prompt("/work", ["bash"], [], [], [])
}

///|
/// 场景基线 + session 技能（物化后清单里多出的那一项）。
fn bash_prompt_with_session_skill() -> String {
  build_system_prompt(
    "/work",
    ["bash"],
    [],
    [],
    [
      {
        name: "session",
        description: "Inspect or edit this conversation's own pi-moon session file with session get / session patch.",
        file_path: "/agent/skills/session/SKILL.md",
        base_dir: "/agent/skills/session",
        disable_model_invocation: false,
        scope: "user",
      },
    ],
  )
}

///|
test "T19：prompt 不含旧口号、不含 per-turn note（note 只在请求尾部）" {
  let bare = bare_bash_prompt()
  assert_false(bare.contains("In addition to the tools above"))
  assert_false(bare.contains("No one will answer"))
  assert_false(bare.contains("running unattended"))
  assert_false(bare.contains("insert_after"))
  // headless 与 Web 的种子 prompt 逐字相同：同一函数、同一输入，mode 不进
  // prompt（per-turn 差异只在请求尾部的 note）。
  assert_eq(bare_bash_prompt(), build_system_prompt("/work", ["bash"], [], [], []))
  // 含 session 技能时清单里有它。
  let with_skill = bash_prompt_with_session_skill()
  assert_true(with_skill.contains("<available_skills>"))
  assert_true(with_skill.contains("<name>session</name>"))
  assert_true(with_skill.contains("<location>/agent/skills/session/SKILL.md</location>"))
}

///|
test "prompt budget：bash-only 固定开销（数字随实现对账，防止悄悄膨胀）" {
  let prompt = bash_prompt_with_session_skill()
  let definitions = @tools.definitions_for(["bash"])
  let mut tool_chars = 0
  for definition in definitions {
    tool_chars = tool_chars +
    definition.name.length() +
    definition.description.length() +
    definition.parameters.length()
  }
  let prompt_chars = prompt.length()
  let total = prompt_chars + tool_chars
  println("PROMPT_BUDGET prompt_chars=\{prompt_chars} tool_chars=\{tool_chars} total=\{total} tokens_ceil=\{(total + 3) / 4}")
  // 预算 = 实测 × 1.1（1954 × 1.1 ≈ 2150）。改措辞时同步更新这里的数字并把
  // 前后对照贴进 PR（固定开销对账）。
  assert_true(total <= 2150)
}
