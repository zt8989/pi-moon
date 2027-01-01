// js 后端的 Web UI stub：moonbitlang/async 的 http server 只有 native 实现。
// 真正的 Web UI 见 webpage_server.mbt（native）。js 构建请用 -p / 管道的 headless 模式。
async fn run_web_server(
  agent : @runtime.Agent,
  config : @provider.PiConfig,
  abort : @ref.Ref[Bool],
  unattended : @ref.Ref[Bool],
  factory : WebAgentFactory,
  writer0 : @session.SessionWriter?,
  paths : @session.SessionPaths?,
  cwd : String,
  active_tool_names : Array[String],
  system_prompt : String,
  skills : Array[@context.Skill],
  tool_lookup : (Array[String]) -> Array[@action.PromptToolDefinition],
  ext_tools : Array[@action.PromptToolDefinition],
) -> Unit {
  let _ = agent
  let _ = config
  let _ = abort
  let _ = unattended
  let _ = factory
  let _ = writer0
  let _ = paths
  let _ = cwd
  let _ = active_tool_names
  let _ = system_prompt
  let _ = skills
  let _ = tool_lookup
  let _ = ext_tools
  eprintln("Web UI 仅支持 native 后端；js 构建请用 -p / 管道输入的 headless 模式。")
}
