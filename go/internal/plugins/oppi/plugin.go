// The oppi plugin — the D11 face: P1–P4 plus W4–W6 as an overlay over the
// pi-shaped core tools. Registered through the phase-2 seam it replaces the
// four default tools (bash / read / edit / write) and rewrites the
// tool-related system prompt (P4); unregistered, the core stays byte-identical
// to the pi default. Behavior norm = the MoonBit P1–P4 implementation (r8);
// oppi.ts is the origin and the cross-check, never copied verbatim.
package oppi

import (
	"context"
	"encoding/json"
	"strings"

	"github.com/zt8989/pi-moon/go/internal/action"
	"github.com/zt8989/pi-moon/go/internal/message"
	"github.com/zt8989/pi-moon/go/internal/provider"
	"github.com/zt8989/pi-moon/go/internal/runtime"
	"github.com/zt8989/pi-moon/go/internal/state"
	"github.com/zt8989/pi-moon/go/internal/tools"
)

// Plugin is the built-in oppi plugin (enabled via --plugin oppi / settings
// plugins: ["oppi"]).
type Plugin struct {
	// Cwd the tools resolve relative paths against.
	Cwd string
	// Config is the P1 shell face (default timeout, notice threshold).
	Config ShellConfig
	// Skills are the <available_skills> entries the P4 prompt lists
	// (name / description / location).
	Skills []SkillEntry
	// ContextFiles are the project context files the P4 prompt includes
	// (AGENTS.md 一族: path + content).
	ContextFiles []ContextFile
}

// SkillEntry is one <skill> line of the P4 prompt (MoonBit render_skills_prompt).
type SkillEntry struct {
	Name        string
	Description string
	Location    string
}

// ContextFile is one project context file (MoonBit ContextFile).
type ContextFile struct {
	Path    string
	Content string
}

// ExposedToolNames is the plugin's exposure face (P4: exactly four tools —
// oppi registers bash / read / edit / write and nothing else).
func (p *Plugin) ExposedToolNames() []string {
	return []string{"bash", "read", "edit", "write"}
}

// Definitions is the plugin's declaration face (P1: the timeout value is
// written into the bash description; the schema carries it too).
func (p *Plugin) Definitions() []action.PromptToolDefinition {
	timeout, _ := p.Config.EffectiveTimeout()
	return []action.PromptToolDefinition{
		{
			Name: "bash",
			Description: "Execute a bash command in the current working directory. Returns stdout and stderr. Output over 50KB or 2000 lines is truncated to its first and last lines; the full output is saved to a temp file. " +
				timeoutSentence(timeout) +
				" Background jobs started with & keep running after the call returns and their output keeps going to the same output file (use nohup or setsid if they must survive the terminal closing).",
			Parameters: shellParametersWithTimeout(timeout),
		},
		{
			Name:        "read",
			Description: "Read the contents of a file. Supports text files and images (jpg, png, gif, webp, bmp). Images are sent as attachments. For text files, output is truncated to 2000 lines or 50KB (whichever is hit first). Use offset/limit for large files. When you need the full file, continue with offset until complete.",
			Parameters:  tools.ReadParameters,
		},
		{
			Name:        "edit",
			Description: "Edit a single file using exact text replacement. Every edits[].oldText must match a unique, non-overlapping region of the original file. If two changes affect the same block or nearby lines, merge them into one edit instead of emitting overlapping edits. Do not include large unchanged regions just to connect distant changes.",
			Parameters:  tools.EditParameters,
		},
		{
			Name:        "write",
			Description: "Write content to a file. Creates the file if it doesn't exist, overwrites if it does. Automatically creates parent directories.",
			Parameters:  tools.WriteParameters,
		},
	}
}

// timeoutSentence is MoonBit defs.mbt timeout_sentence: 0 (explicitly off)
// must not say "time out after 0s".
func timeoutSentence(seconds int) string {
	if seconds > 0 {
		return "Commands time out after " + itoa(seconds) +
			"s by default (settings.json shell.defaultTimeoutSeconds); pass timeout to change it per call."
	}
	return "Commands have no default timeout (settings.json shell.defaultTimeoutSeconds is 0); pass timeout to limit a call."
}

// shellParametersWithTimeout is MoonBit shell_parameters with the live value.
func shellParametersWithTimeout(seconds int) string {
	timeoutDescription := "Timeout in seconds (default " + itoa(seconds) + "; omit to use the default)"
	if seconds <= 0 {
		timeoutDescription = "Timeout in seconds (no default limit; the call runs without one if omitted)"
	}
	return `{"type":"object","properties":{"command":{"type":"string","description":"Shell command to execute"},"timeout":{"type":"number","description":"` +
		timeoutDescription + `"}},"required":["command"]}`
}

// Routes is the registration face: one runtime.ToolRoute per covered tool,
// in registration order (the first owner of a name executes it).
func (p *Plugin) Routes() []runtime.ToolRoute {
	return []runtime.ToolRoute{
		{Owns: ownsName("bash"), Run: p.runBash},
		{Owns: ownsName("read"), Run: p.runRead},
		{Owns: ownsName("edit"), Run: p.runEdit},
		{Owns: ownsName("write"), Run: p.runWrite},
	}
}

func ownsName(name string) func(string) bool {
	return func(candidate string) bool { return candidate == name }
}

// --- bash: P1 + P2 + W4 + W5 ---

var bashAliasOrder = []AliasPair{
	{From: "cmd", To: "command"},
	{From: "script", To: "command"},
	{From: "timeout_seconds", To: "timeout"},
	{From: "timeoutSeconds", To: "timeout"},
	{From: "timeout_sec", To: "timeout"},
}

func (p *Plugin) runBash(ctx context.Context, call message.ToolCall, progress func([]message.Content)) runtime.ToolOutcome {
	args, failure := p.prepare("bash", call.Arguments, bashAliasOrder, nil, []ParamDoc{
		{Name: "command", Type: "string", Required: true},
		{Name: "timeout", Type: "seconds", Required: false},
	})
	if failure != nil {
		return *failure
	}
	if value, present := args["timeout"]; present {
		if text, isText := value.(string); isText {
			if number, ok := toNumberValue(text); ok {
				args["timeout"] = number
			}
		}
	}
	result, err := RunShell(ctx, p.Config, args, p.Cwd, ctxAborted(ctx), progress, nil)
	if err != nil {
		return errorOutcome(err.Error())
	}
	if result.Diagnostic != "" {
		// P1's 记诊断 face: the fallback note rides at the end of the result.
		result.Content = appendStatusContent(result.Content, "["+result.Diagnostic+"]")
	}
	return runtime.ToolOutcome{Content: result.Content, IsError: result.IsError}
}

// appendStatusContent appends a line to the content's first text block.
func appendStatusContent(content []message.Content, status string) []message.Content {
	if len(content) == 0 {
		return []message.Content{message.TextContent(status)}
	}
	out := make([]message.Content, len(content))
	copy(out, content)
	out[0] = message.TextContent(appendText(out[0].Text, status))
	return out
}

// --- read: pi semantics + W5 + W6 (image text names the file) ---

var pathAliasOrder = []AliasPair{
	{From: "file_path", To: "path"},
	{From: "filePath", To: "path"},
	{From: "filename", To: "path"},
	{From: "file", To: "path"},
	{From: "absolute_path", To: "path"},
}

var readAliasOrder = concatAliases(pathAliasOrder, []AliasPair{
	{From: "start_line", To: "offset"},
	{From: "line", To: "offset"},
	{From: "lines", To: "limit"},
	{From: "max_lines", To: "limit"},
})

func concatAliases(base, extra []AliasPair) []AliasPair {
	merged := make([]AliasPair, 0, len(base)+len(extra))
	merged = append(merged, base...)
	merged = append(merged, extra...)
	return merged
}

func (p *Plugin) runRead(ctx context.Context, call message.ToolCall, _ func([]message.Content)) runtime.ToolOutcome {
	args, failure := p.prepare("read", call.Arguments, readAliasOrder, nil, []ParamDoc{
		{Name: "path", Type: "string", Required: true},
		{Name: "offset", Type: "first line, 1-based", Required: false},
		{Name: "limit", Type: "number of lines", Required: false},
	})
	if failure != nil {
		return *failure
	}
	result := tools.Execute(ctx, p.Cwd, message.ToolCall{
		ID: call.ID, Name: "read", Arguments: encodeArgs(args),
	}, tools.Options{})
	outcome := runtime.ToolOutcome{Content: result.Content, IsError: result.IsError}
	// W6: an image result names its file — the model cannot tell several
	// images apart otherwise (oppi: `Image <path> [mime]`).
	rawPath, _ := args["path"].(string)
	for i, block := range outcome.Content {
		if block.Kind == message.ContentText && strings.HasPrefix(block.Text, "Read image file ") {
			rest := strings.TrimPrefix(block.Text, "Read image file ")
			bracket := strings.Index(rest, "[")
			if bracket >= 0 {
				outcome.Content[i] = message.TextContent("Image " + rawPath + " " + rest[bracket:])
			}
		}
	}
	return outcome
}

// --- edit: pi matching + W5 + W6 (diff echo) ---

var editArgAliasOrder = []AliasPair{
	{From: "old_string", To: "oldText"},
	{From: "new_string", To: "newText"},
	{From: "old_str", To: "oldText"},
	{From: "new_str", To: "newText"},
	{From: "old", To: "oldText"},
	{From: "new", To: "newText"},
}

var editAliasOrder = concatAliases(pathAliasOrder, editArgAliasOrder)

func (p *Plugin) runEdit(ctx context.Context, call message.ToolCall, _ func([]message.Content)) runtime.ToolOutcome {
	args, failure := p.prepare("edit", call.Arguments, editAliasOrder, editArgAliasOrder, []ParamDoc{
		{Name: "path", Type: "string", Required: true},
		{Name: "edits", Type: "list of {oldText, newText}", Required: true},
	})
	if failure != nil {
		return *failure
	}
	editsCount := 0
	if list, ok := args["edits"].([]any); ok {
		editsCount = len(list)
	} else if _, single := args["edits"].(map[string]any); single {
		editsCount = 1
	}
	result := tools.Execute(ctx, p.Cwd, message.ToolCall{
		ID: call.ID, Name: "edit", Arguments: encodeArgs(args),
	}, tools.Options{})
	if result.IsError {
		return runtime.ToolOutcome{Content: result.Content, IsError: true}
	}
	// W6: the result shows the changed lines, not a bare success (oppi:
	// EDIT_SNIPPET_CHARS caps the echo).
	snippet := tools.EditSnippetForModel(result.Diff, 3000)
	if snippet != "" {
		snippet = "\n" + snippet
	}
	noun := "replacement"
	if editsCount != 1 {
		noun = "replacements"
	}
	text := "Edited " + stringArg(args, "path") + " (" + itoa(editsCount) + " " + noun + "). Changed lines (- old, + new):" + snippet
	return runtime.ToolOutcome{Content: []message.Content{message.TextContent(text)}}
}

// --- write: pi semantics + W5 + W6 (what was written) ---

var writeAliasOrder = concatAliases(pathAliasOrder, []AliasPair{
	{From: "contents", To: "content"},
	{From: "text", To: "content"},
	{From: "data", To: "content"},
})

func (p *Plugin) runWrite(ctx context.Context, call message.ToolCall, _ func([]message.Content)) runtime.ToolOutcome {
	args, failure := p.prepare("write", call.Arguments, writeAliasOrder, nil, []ParamDoc{
		{Name: "path", Type: "string", Required: true},
		{Name: "content", Type: "string", Required: true},
	})
	if failure != nil {
		return *failure
	}
	result := tools.Execute(ctx, p.Cwd, message.ToolCall{
		ID: call.ID, Name: "write", Arguments: encodeArgs(args),
	}, tools.Options{})
	if result.IsError {
		return runtime.ToolOutcome{Content: result.Content, IsError: true}
	}
	// W6: the result says what was written (lines + bytes, oppi writeTool).
	content := stringArg(args, "content")
	lines := countWrittenLines(content)
	unit := "line"
	if lines != 1 {
		unit = "lines"
	}
	text := "Wrote " + stringArg(args, "path") + " (" + itoa(lines) + " " + unit + ", " + itoa(len(content)) + " bytes)."
	return runtime.ToolOutcome{Content: []message.Content{message.TextContent(text)}}
}

// countWrittenLines counts lines the way oppi countLines does: split on "\n"
// with the trailing empty line dropped; empty content = 0 lines.
func countWrittenLines(content string) int {
	if content == "" {
		return 0
	}
	return len(splitLines(content))
}

// prepare is the W5 face shared by all four tools: ordered alias, edit-item
// alias + legacy/edit fold (F12), then the full-table requirement check.
func (p *Plugin) prepare(toolName, arguments string, aliases, editAliases []AliasPair, params []ParamDoc) (map[string]any, *runtime.ToolOutcome) {
	var args map[string]any
	if strings.TrimSpace(arguments) != "" {
		if err := json.Unmarshal([]byte(arguments), &args); err != nil {
			return nil, outcomePtr(errorOutcome("Invalid arguments for tool \"" + toolName + "\": " + err.Error()))
		}
	}
	if args == nil {
		args = map[string]any{}
	}
	args = AliasOrdered(args, aliases)
	if editAliases != nil {
		args = AliasEdits(args, editAliases)
		// Mirror oppi / pi prepareEditArguments: normalize edits[] and fold a
		// top-level {oldText, newText} as trailing entry when both coexist.
		oldText, oldOk := args["oldText"].(string)
		newText, newOk := args["newText"].(string)
		hasLegacy := oldOk && newOk
		if _, hasEdits := args["edits"]; !hasEdits {
			if hasLegacy {
				args["edits"] = []any{map[string]any{"oldText": oldText, "newText": newText}}
				delete(args, "oldText")
				delete(args, "newText")
			}
		} else {
			var list []any
			switch v := args["edits"].(type) {
			case []any:
				list = append(list, v...)
			case map[string]any:
				list = []any{v}
			case string:
				var parsed any
				if err := json.Unmarshal([]byte(v), &parsed); err == nil {
					switch p := parsed.(type) {
					case []any:
						list = append(list, p...)
					case map[string]any:
						list = []any{p}
					}
				}
			}
			if hasLegacy {
				list = append(list, map[string]any{"oldText": oldText, "newText": newText})
				delete(args, "oldText")
				delete(args, "newText")
			}
			args["edits"] = list
		}
	}
	if err := RequireArgs(toolName, args, params); err != nil {
		return nil, outcomePtr(errorOutcome(err.Error()))
	}
	return args, nil
}

// outcomePtr lifts a failure outcome so the callers can nil-check it.
func outcomePtr(outcome runtime.ToolOutcome) *runtime.ToolOutcome {
	copy := outcome
	return &copy
}

func stringArg(args map[string]any, key string) string {
	value, _ := args[key].(string)
	return value
}

func encodeArgs(args map[string]any) string {
	encoded, err := json.Marshal(args)
	if err != nil {
		return "{}"
	}
	return string(encoded)
}

func errorOutcome(text string) runtime.ToolOutcome {
	return runtime.ToolOutcome{
		Content: []message.Content{message.TextContent(text)},
		IsError: true,
	}
}

// ctxAborted reads the caller's cancellation as the plugin's should_abort
// (the kernel owns the abort semantics around the runner).
func ctxAborted(ctx context.Context) func() bool {
	return func() bool { return ctx.Err() != nil }
}

// AssembleRequest is the P4 request-assembly face: the tool-related prompt
// sections are replaced by the slim composition (the head and the whole
// history stay byte-stable; the per-turn unattended note rides in the
// provider's hooks.Unattended, request tail, never stored).
func (p *Plugin) AssembleRequest(_ state.AgentState, req *provider.ChatRequest) {
	req.System = p.SystemPrompt()
}
