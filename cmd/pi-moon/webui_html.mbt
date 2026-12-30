// Web UI —— 交互模式的唯一界面（TUI 已移除）。
//
// 形态：pi-moon 起一个本地 HTTP 服务（moonbitlang/async/http），浏览器打开
// `http://127.0.0.1:<port>` 即用。协议只有四样：
//
//   GET  /            内嵌单文件页面（无构建步骤，HTML 里内联 CSS/JS）
//   GET  /events      SSE：先推一份 snapshot，此后推 agent 的 action 流
//   POST /api/*       send / abort / compact / continue / tools / new / sessions
//   GET  /api/state   状态快照（SSE 之外的兜底轮询用）
//
// 对齐 deepseek-harness packages/client 的功能面（ui-chat 对话流、
// ui-primitives 的 markdown/代码/工具渲染、ui-conversation 会话管理、
// ui-sidebar 会话列表、ui-commands 斜杠命令）：
//   - 流式 Markdown / 代码块 / 行内代码 / 工具卡片（执行中 / 成功 / 失败）
//   - 思考过程折叠显示
//   - 对话中断（Esc / 按钮）、steer / followUp 队列
//   - 斜杠命令：/compact /continue /tools /new /skill:<name>
//   - 侧栏会话列表（来自会话目录），支持新建会话
//
// 线程模型：单线程事件循环。HTTP handler 与 agent 的 effect 在同一个循环里
// 交替执行，所以 handler 里直接 `agent.send` 是安全的；agent.observe 的回调
// 是同步的，只往内存事件队列里 append，SSE 连接再慢慢消费。

///|
/// 一条 Web 会话的共享状态（全部 Ref：observer 回调是同步上下文）。
struct WebShared {
  abort : @ref.Ref[Bool]
  /// 换会话窗口（/api/new 从发 AbortRequest 到 reset 归约）：窗口里新到的
  /// UserMessage **不清**中断标志反而保持它 —— 否则泵先归约窗口里的 user、
  /// 再归约 AbortRequest 时，在跑的 effect 读到的 abort 已被清掉，回合跑到
  /// 尾才停，回答丢在旧 state 上被 reset 抹掉（R6-M1 W3）。reset 归约时
  /// （web_on_reset）清掉。
  switching : @ref.Ref[Bool]
  /// SSE 事件队列（已序列化的 JSON 字符串）；`base` 是队首的绝对序号，
  /// 消费方的 cursor 用绝对序号对比，砍前半不影响正确性。
  events : @ref.Ref[Array[String]]
  base : @ref.Ref[Int]
  /// 会话文件需要落盘（TurnEnd / 工具结果之后置真，落盘器消费）。
  dirty : @ref.Ref[Bool]
  /// dirty 的代次：每次置真都推进。persist 开始时记下代次，结束时只当代次没变
  /// 才清 dirty —— persist 途中到达的动作把代次推走了，落盘器下一轮会补 flush，
  /// 不会被无条件的 `dirty=false` 吞掉（R5-M1c）。
  dirty_gen : @ref.Ref[Int]
  /// 当前会话文件的 writer（HTTP handler 与 400ms 落盘器共用的同一个）。
  writer : @ref.Ref[@session.SessionWriter?]
  /// `/api/new` 换会话时待切换的新会话（writer + 路径）：observer 在
  /// **ConversationReset 归约之后**（state 已经是新会话）才把它换上；挂起期间
  /// 落盘器不 flush 任何东西 —— 永远不会出现「新 writer + 旧 state」（旧对话
  /// 泄漏进新文件）或「旧 writer 覆盖刚换上的新 writer」（新会话写进旧文件）
  /// （R4 m-1）。
  ///
  /// 同一时间只有一个挂起的新会话：并发 / 连点的 `/api/new` 在 handler 里
  /// **合并**到它（返回同一个待切换 id），不再各建各的 —— 单槽被后到覆盖时，
  /// 先到的 reset 无 writer 可换，会产生「ok 但没有文件」的响应 id（R5-M1b）。
  pending : @ref.Ref[WebPendingReset?]
  /// 落盘互斥锁：落盘器与 `/api/new` 的收尾 flush 都走它串行化。flush 在文件
  /// IO 上 yield 时另一方拿不到锁，不可能拿同一个未推进的 writer 写两遍
  /// （重复 header / 重复消息）（R5-M1a）。
  persist_lock : @async.Mutex
}

///|
/// `/api/new` 备好、等 `ConversationReset` 归约后换上的新会话。
struct WebPendingReset {
  paths : @session.SessionPaths
  writer : @session.SessionWriter
}

///|
fn web_escape(text : String) -> String {
  let buf = StringBuilder()
  for ch in text {
    match ch {
      '"' => buf.write_string("\\\"")
      '\\' => buf.write_string("\\\\")
      '\n' => buf.write_string("\\n")
      '\t' => buf.write_string("\\t")
      '\r' => ()
      c =>
        if c < '\u{0020}' {
          buf.write_string("\\u{")
          buf.write_string(c.to_int().to_string())
          buf.write_string("}")
        } else {
          buf.write_char(c)
        }
    }
  }
  buf.to_string()
}

///|
fn web_q(text : String) -> String {
  "\"" + web_escape(text) + "\""
}

///|
/// 把一条 action 序列化成 SSE 事件 JSON；不认识的 action 返回 None（不推）。
fn web_event(action : @action.AgentAction, now : Int64) -> String? {
  match action {
    @action.UserMessage(input) =>
      Some("{\"t\":\"user\",\"text\":" + web_q(input.text) + "}")
    @action.LlmStarted => Some("{\"t\":\"status\",\"s\":\"thinking\"}")
    @action.LlmDelta(fragment) =>
      Some("{\"t\":\"delta\",\"text\":" + web_q(fragment) + "}")
    @action.LlmThinking(fragment) =>
      Some("{\"t\":\"think\",\"text\":" + web_q(fragment) + "}")
    @action.LlmDone(data) => {
      let calls = data.message.tool_calls()
      let mut tools = 0
      for _call in calls {
        tools = tools + 1
      }
      Some(
        "{\"t\":\"assistant\",\"text\":" +
        web_q(@message.contents_text(data.message.content)) +
        ",\"tools\":" +
        tools.to_string() +
        "}",
      )
    }
    @action.LlmFailed(data) =>
      Some("{\"t\":\"error\",\"text\":" + web_q(data.error) + "}")
    @action.LlmGiveup(data) =>
      Some("{\"t\":\"error\",\"text\":" + web_q(data.error) + ",\"final\":true}")
    @action.ToolStart(call) =>
      Some(
        "{\"t\":\"tool\",\"id\":" +
        web_q(call.id) +
        ",\"name\":" +
        web_q(call.name) +
        ",\"args\":" +
        web_q(call.arguments) +
        "}",
      )
    @action.ToolProgress(data) =>
      Some(
        "{\"t\":\"toolprog\",\"id\":" +
        web_q(data.tool_call_id) +
        ",\"text\":" +
        web_q(@message.contents_text(data.content)) +
        "}",
      )
    @action.ToolResult(result) =>
      Some(
        "{\"t\":\"toolres\",\"id\":" +
        web_q(result.tool_call_id) +
        ",\"ok\":" +
        (if result.is_error { "false" } else { "true" }) +
        ",\"text\":" +
        web_q(@message.contents_text(result.content)) +
        "}",
      )
    @action.TurnStart => Some("{\"t\":\"turn\",\"s\":\"start\"}")
    @action.TurnEnd => Some("{\"t\":\"turn\",\"s\":\"end\"}")
    @action.QueueInput(input) =>
      Some(
        "{\"t\":\"queue\",\"kind\":" +
        web_q(input.kind.name()) +
        ",\"text\":" +
        web_q(input.text) +
        "}",
      )
    @action.QueueDelivered(input) =>
      Some(
        "{\"t\":\"queue\",\"kind\":" +
        web_q(input.kind.name()) +
        ",\"delivered\":true,\"text\":" +
        web_q(input.text) +
        "}",
      )
    @action.AbortRequest => Some("{\"t\":\"abort\"}")
    @action.CompactDone(data) =>
      Some(
        "{\"t\":\"compact\",\"summarized\":" +
        data.summarized_count.to_string() +
        ",\"kept\":" +
        data.kept_count.to_string() +
        "}",
      )
    @action.CompactFailed(_) => Some("{\"t\":\"compactfailed\"}")
    @action.ToolsChanged(definitions) => {
      let names : Array[String] = []
      for definition in definitions {
        names.push(definition.name)
      }
      Some("{\"t\":\"tools\",\"names\":" + web_q(names.join(",")) + "}")
    }
    @action.ConversationReset(_) =>
      Some("{\"t\":\"reset\",\"at\":" + now.to_string() + "}")
    _ => None
  }
}

///|
/// 状态快照：SSE 连接建立时先推一份，页面刷新也能立刻恢复画面。
fn web_snapshot(state : @state.AgentState) -> String {
  let mut messages = "["
  let mut first = true
  for message in state.messages {
    if !first {
      messages = messages + ","
    }
    first = false
    match message {
      @message.UserMsg(part) =>
        messages = messages + "{\"role\":\"user\",\"text\":" +
        web_q(@message.contents_text(part.content)) +
        "}"
      @message.AssistantMsg(part) => {
        let mut calls = "["
        let mut cfirst = true
        for block in part.content {
          match block {
            @message.ToolCallBlock(call) => {
              if !cfirst {
                calls = calls + ","
              }
              cfirst = false
              calls = calls + "{\"id\":" +
              web_q(call.id) +
              ",\"name\":" +
              web_q(call.name) +
              ",\"args\":" +
              web_q(call.arguments) +
              "}"
            }
            _ => ()
          }
        }
        calls = calls + "]"
        messages = messages + "{\"role\":\"assistant\",\"text\":" +
        web_q(@message.contents_text(part.content)) +
        ",\"calls\":" +
        calls +
        "}"
      }
      @message.ToolResultMsg(result) =>
        messages = messages + "{\"role\":\"tool\",\"id\":" +
        web_q(result.tool_call_id) +
        ",\"ok\":" +
        (if result.is_error { "false" } else { "true" }) +
        ",\"text\":" +
        web_q(@message.contents_text(result.content)) +
        "}"
      @message.SystemMsg(_) => ()
    }
  }
  messages = messages + "]"
  "{\"t\":\"snapshot\",\"phase\":" +
  web_q(state.phase.name()) +
  ",\"provider\":" +
  web_q(state.provider_name) +
  ",\"model\":" +
  web_q(state.model_id) +
  ",\"thinking\":" +
  web_q(state.thinking_level) +
  ",\"session\":" +
  web_q(state.session_id) +
  ",\"cwd\":" +
  web_q(state.cwd) +
  ",\"steer\":" +
  state.steer_queue.length().to_string() +
  ",\"followup\":" +
  state.follow_up_queue.length().to_string() +
  ",\"messages\":" +
  messages +
  "}"
}

///|
/// 会话目录里的会话清单（侧栏用）：id + 修改时间，新的在前。
async fn web_session_list(session_dir : String) -> String {
  let entries = @sys.readdir(session_dir) catch { _ => [] }
  let items : Array[(String, String)] = []
  for name in entries {
    if !name.has_suffix(".jsonl") {
      continue
    }
    let id = @session.session_id_from_path(name)
    if id.is_empty() {
      continue
    }
    let mtime = @sys.mtime(session_dir + "/" + name) catch { _ => 0L }
    items.push((id, @session.file_timestamp(mtime)))
  }
  // 新的在前：按修改时间倒序（插入排序，清单很小）。
  for i in 1..<items.length() {
    let key = items[i]
    let mut j = i - 1
    while j >= 0 && items[j].1 < key.1 {
      items[j + 1] = items[j]
      j = j - 1
    }
    items[j + 1] = key
  }
  let mut out = "["
  let mut first = true
  for item in items {
    if !first {
      out = out + ","
    }
    first = false
    out = out + "{\"id\":" + web_q(item.0) + ",\"time\":" + web_q(item.1) + "}"
  }
  out + "]"
}

///|
fn web_html() -> String {
  // 单文件页面：内联 CSS / JS，无构建步骤。渲染约定与 SSE 事件一一对应
  // （见 web_event）。
  (
    #|<!DOCTYPE html>
    #|<html lang="zh"><head><meta charset="utf-8">
    #|<meta name="viewport" content="width=device-width, initial-scale=1">
    #|<title>pi-moon</title>
    #|<style>
    #|:root{--bg:#1b1b1f;--panel:#232329;--line:#33333c;--fg:#e6e6ea;--dim:#8b8b96;--acc:#6ea8fe;--ok:#7dc47f;--err:#e07a7a}
    #|*{box-sizing:border-box}body{margin:0;background:var(--bg);color:var(--fg);font:14px/1.6 system-ui,-apple-system,"Segoe UI",sans-serif;display:flex;height:100vh}
    #|#side{width:230px;background:var(--panel);border-right:1px solid var(--line);display:flex;flex-direction:column;padding:10px}
    #|#side h1{font-size:15px;margin:2px 0 10px}#side .meta{color:var(--dim);font-size:12px;margin-bottom:10px;word-break:break-all}
    #|#new{background:var(--acc);color:#111;border:0;border-radius:6px;padding:7px;font-weight:600;cursor:pointer;margin-bottom:12px}
    #|#sessions{flex:1;overflow:auto}.sess{padding:6px 8px;border-radius:6px;cursor:pointer;color:var(--dim);font-size:12px;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
    #|.sess:hover{background:var(--line)}
    #|#main{flex:1;display:flex;flex-direction:column;min-width:0}
    #|#chat{flex:1;overflow:auto;padding:18px 22px}
    #|.msg{margin:10px 0}.msg.user{color:var(--acc)}.msg.user::before{content:"你 › ";font-weight:600}
    #|.msg.assistant{white-space:pre-wrap}.msg.assistant::before{content:"moon › ";font-weight:600;color:var(--dim)}
    #|.msg.think{color:var(--dim);font-size:12.5px;border-left:2px solid var(--line);padding-left:10px;white-space:pre-wrap}
    #|.msg.error{color:var(--err)}
    #|.tool{border:1px solid var(--line);border-radius:8px;margin:8px 0;background:var(--panel)}
    #|.tool .head{padding:6px 10px;cursor:pointer;display:flex;gap:8px;align-items:center}
    #|.tool .name{font-weight:600}.tool .st{margin-left:auto;font-size:12px;color:var(--dim)}
    #|.tool.run .st{color:var(--acc)}.tool.ok .st{color:var(--ok)}.tool.err .st{color:var(--err)}
    #|.tool .out{display:none;padding:4px 12px 10px;border-top:1px solid var(--line);white-space:pre-wrap;font:12px/1.5 ui-monospace,monospace;color:var(--dim);max-height:320px;overflow:auto}
    #|.tool.open .out{display:block}
    #|.tool .args{color:var(--dim);font:12px ui-monospace,monospace;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
    #|pre.code{background:var(--panel);border:1px solid var(--line);border-radius:8px;padding:10px;overflow:auto;font:12.5px/1.5 ui-monospace,monospace;position:relative}
    #|pre.code .cp{position:absolute;top:6px;right:8px;font-size:11px;color:var(--dim);cursor:pointer;border:1px solid var(--line);border-radius:4px;padding:1px 6px}
    #|code{background:var(--panel);border-radius:4px;padding:1px 5px;font:13px ui-monospace,monospace}
    #|#comp{border-top:1px solid var(--line);padding:10px 14px;background:var(--panel)}
    #|#status{color:var(--dim);font-size:12px;margin-bottom:6px;min-height:16px}
    #|#row{display:flex;gap:8px}
    #|#input{flex:1;background:var(--bg);color:var(--fg);border:1px solid var(--line);border-radius:8px;padding:9px 12px;font:inherit;resize:none;min-height:42px;max-height:180px}
    #|#send,#stop{border:0;border-radius:8px;padding:0 18px;font-weight:600;cursor:pointer}
    #|#send{background:var(--acc);color:#111}#stop{background:var(--err);color:#fff;display:none}
    #|</style></head><body>
    #|<div id="side"><h1>pi-moon</h1><div class="meta" id="meta"></div>
    #|<button id="new">＋ 新会话</button><div id="sessions"></div></div>
    #|<div id="main"><div id="chat"></div>
    #|<div id="comp"><div id="status"></div>
    #|<div id="row"><textarea id="input" placeholder="发消息（Enter 发送 / Shift+Enter 换行 / Alt+Enter 排队 / / 命令）"></textarea>
    #|<button id="send">发送</button><button id="stop">■ 中断</button></div></div></div>
    #|<script>
    #|const chat=document.getElementById('chat'),input=document.getElementById('input'),
    #|send=document.getElementById('send'),stop=document.getElementById('stop'),status=document.getElementById('status');
    #|const tools={};let busy=false,streamEl=null,thinkEl=null;
    #|function el(t,c){const e=document.createElement(t);if(c)e.className=c;return e}
    #|function md(t){const d=el('div');const parts=t.split(/```/);parts.forEach((p,i)=>{if(i%2){const pre=el('pre','code');const nl=p.indexOf('\\n');const lang=nl>0?p.slice(0,nl).trim():'';const body=nl>0?p.slice(nl+1):p;pre.textContent=body;const cp=el('span','cp');cp.textContent='复制';cp.onclick=()=>navigator.clipboard.writeText(body);pre.prepend(cp);d.append(pre)}else{d.append(mdInline(p))}});return d}
    #|function mdInline(t){const d=el('div');for(const raw of t.split('\\n')){const line=raw;const e=el('div');e.textContent=line;d.append(e)}return d}
    #|function scroll(){chat.scrollTop=chat.scrollHeight}
    #|function setStatus(s){status.textContent=s||'';stop.style.display=busy?'block':'none';send.style.display=busy?'none':'block'}
    #|function toolCard(id,name,args){const c=el('div','tool run');c.dataset.id=id;c.innerHTML='<div class="head"><span class="name"></span><span class="args"></span><span class="st">运行中…</span></div><div class="out"></div>';c.querySelector('.name').textContent=name;c.querySelector('.args').textContent=args;c.querySelector('.head').onclick=()=>c.classList.toggle('open');chat.append(c);tools[id]=c;scroll();return c}
    #|function toolDone(id,ok,text){const c=tools[id];if(!c)return;c.className='tool '+(ok?'ok':'err');c.classList.remove('run');c.querySelector('.st').textContent=ok?'完成':'失败';c.querySelector('.out').textContent=text||'(无输出)'}
    #|function toolProg(id,text){const c=tools[id];if(!c)return;c.querySelector('.out').textContent=text;c.classList.add('open')}
    #|function onEvent(m){switch(m.t){
    #| case 'snapshot':chat.innerHTML='';for(const k in tools)delete tools[k];streamEl=null;thinkEl=null;
    #|  for(const msg of m.messages){if(msg.role==='user')addMsg('user',msg.text);else if(msg.role==='assistant'){addMsg('assistant',msg.text);for(const c of (msg.calls||[]))toolCard(c.id,c.name,c.args)}else if(msg.role==='tool')toolDone(msg.id,msg.ok,msg.text)}
    #|  busy=m.phase!=='idle';setStatus(busy?'生成中…':'');meta(m);break;
    #| case 'user':addMsg('user',m.text);busy=true;setStatus('生成中…');break;
    #| case 'status':busy=true;setStatus('生成中…');break;
    #| case 'delta':ensureStream();streamEl.textContent+=m.text;scroll();break;
    #| case 'think':ensureThink();thinkEl.textContent+=m.text;scroll();break;
    #| case 'assistant':if(streamEl)streamEl.remove();addMsg('assistant',m.text);streamEl=null;thinkEl=null;break;
    #| case 'error':streamEl=null;thinkEl=null;addMsg('error','✗ '+m.text);break;
    #| case 'tool':toolCard(m.id,m.name,m.args);break;
    #| case 'toolprog':toolProg(m.id,m.text);break;
    #| case 'toolres':toolDone(m.id,m.ok,m.text);break;
    #| case 'turn':if(m.s==='end'){streamEl=null;thinkEl=null;busy=false;setStatus('')}break;
    #| case 'queue':setStatus('已排队（'+m.kind+'）：'+m.text);break;
    #| case 'abort':busy=false;setStatus('已中断');break;
    #| case 'compact':addMsg('error','↻ 压缩完成：'+m.summarized+' 条 → '+m.kept+' 条');break;
    #| case 'compactfailed':addMsg('error','↻ 压缩失败');break;
    #| case 'tools':setStatus('工具集：'+m.names);break;
    #| case 'reset':chat.innerHTML='';for(const k in tools)delete tools[k];streamEl=null;thinkEl=null;busy=false;setStatus('新会话');break;
    #|}}
    #|function meta(m){document.getElementById('meta').textContent=m.provider+'/'+m.model+' · '+m.session.slice(0,8)+' · '+m.cwd}
    #|function addMsg(cls,text){const e=el('div','msg '+cls);if(cls==='assistant'){e.append(md(text))}else{e.textContent=text}chat.append(e);scroll();return e}
    #|function ensureStream(){if(!streamEl){streamEl=el('div','msg assistant');chat.append(streamEl)}return streamEl}
    #|function ensureThink(){if(!thinkEl){thinkEl=el('div','msg think');chat.append(thinkEl)}return thinkEl}
    #|async function post(path,body){const r=await fetch(path,{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify(body||{})});return r.json()}
    #|async function doSend(kind){const text=input.value.trim();if(!text)return;
    #| if(text==='/compact'){input.value='';return post('/api/compact')}
    #| if(text==='/continue'){input.value='';return post('/api/continue')}
    #| if(text==='/new'){input.value='';return newSession()}
    #| if(text.startsWith('/tools ')){input.value='';return post('/api/tools',{tools:text.slice(7)})}
    #| input.value='';await post('/api/send',{text,kind:kind||'auto'})}
    #|send.onclick=()=>doSend('auto');
    #|stop.onclick=()=>post('/api/abort');
    #|input.addEventListener('keydown',e=>{if(e.key==='Escape'){post('/api/abort');return}
    #| if(e.key==='Enter'&&!e.shiftKey){e.preventDefault();doSend(e.altLevel?'followup':(e.altKey?'followup':'auto'))}});
    #|document.getElementById('new').onclick=newSession;
    #|async function newSession(){await post('/api/new');loadSessions()}
    #|async function loadSessions(){const r=await(await fetch('/api/sessions')).json();const box=document.getElementById('sessions');box.innerHTML='';for(const s of r){const e=el('div','sess');e.textContent=s.time+'  '+s.id.slice(0,12);box.append(e)}}
    #|const es=new EventSource('/events');
    #|es.onmessage=e=>{try{onEvent(JSON.parse(e.data))}catch(_){}};
    #|loadSessions();
    #|</script></body></html>
  )
  .to_string()
}
