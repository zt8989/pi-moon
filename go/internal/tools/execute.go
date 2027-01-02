// The executor: one dispatch (read / write / edit / bash / powershell /
// grep / find / ls), the pi-shaped argument validation face, and the Result
// the kernel folds into a toolResult. Failures are values: every call ends
// with a result, never a panic (a missing toolResult would make the next
// request an illegal message sequence).
package tools

import (
	"context"
	"encoding/json"
	"strings"
	"time"

	"github.com/zt8989/pi-moon/go/internal/message"
	"github.com/zt8989/pi-moon/go/internal/sys"
)

// Options tune one execution (host wiring injects env / shell path; tests
// inject Now and OnProgress).
type Options struct {
	// Env is the shell environment; nil = sys.ShellEnv (parent env minus
	// parent-session PI_* variables).
	Env func() []string
	// ShellPath is an explicit bash path (settings shell.path).
	ShellPath string
	// ShellOverride bypasses GetShellConfig for bash when non-nil (used by tests
	// that exercise alternate transports such as bash -s stdin).
	ShellOverride *sys.ShellConfig
	// Now stamps wall time; nil = time.Now.
	Now func() time.Time
	// OnProgress receives bash streaming output updates, throttled to one
	// per 100ms (pi onUpdate / BASH_UPDATE_THROTTLE_MS). The kernel turns
	// them into tool.progress actions.
	OnProgress func([]message.Content)
}

// Result is one tool execution: the model-facing content plus the details
// face (UI / plugin only — the kernel's default fold drops everything but
// Content and IsError, which is exactly pi's model-visible shape).
type Result struct {
	Content []message.Content
	IsError bool

	// Details face.
	Diff             string // edit: display diff
	Patch            string // edit: unified patch
	FirstChangedLine int    // edit: first changed line in the new file (1-based; 0 none)
	Truncation       *TruncationResult
	FullOutputPath   string
	FullOutputError  string
	ExitCode         int
	WallTimeSeconds  float64
}

// Outcome is the kernel face of a Result (runtime.ToolOutcome shape).
type Outcome struct {
	Content []message.Content
	IsError bool
}

// Outcome folds the details face away (the default model-visible shape).
func (r Result) Outcome() Outcome { return Outcome{Content: r.Content, IsError: r.IsError} }

func nowOf(opts Options) time.Time {
	if opts.Now != nil {
		return opts.Now()
	}
	return time.Now()
}

func envOf(opts Options) []string {
	if opts.Env != nil {
		return opts.Env()
	}
	return sys.ShellEnv()
}

// Execute dispatches one tool call (pi runToolCall + execute face: unknown
// tool, bad arguments, and file errors all fold into error results).
func Execute(ctx context.Context, cwd string, call message.ToolCall, opts Options) Result {
	args, result := parseArguments(call)
	if result != nil {
		return *result
	}
	var (
		out Result
		err error
	)
	switch call.Name {
	case "read":
		out, err = executeRead(ctx, cwd, args, opts)
	case "write":
		out, err = executeWrite(ctx, cwd, args, opts)
	case "edit":
		out, err = executeEdit(ctx, cwd, args, opts)
	case "bash", "powershell":
		out, err = executeShell(ctx, cwd, call.Name, args, opts)
	case "grep":
		out, err = executeGrep(ctx, cwd, args, opts)
	case "find":
		out, err = executeFind(ctx, cwd, args, opts)
	case "ls":
		out, err = executeLs(ctx, cwd, args, opts)
	default:
		out, err = Result{}, errText("未知工具："+call.Name)
	}
	if err != nil {
		return Result{
			Content: []message.Content{message.TextContent(errorResultText(err))},
			IsError: true,
		}
	}
	return out
}

// parseArguments decodes the call's JSON arguments and runs the required /
// known-parameter face of pi's validator: missing required arguments get the
// pi-schema message shape (names the expected parameter), unknown arguments
// are ignored (pi's schemas are open; aliases are silently dropped).
func parseArguments(call message.ToolCall) (map[string]any, *Result) {
	trimmed := strings.TrimSpace(call.Arguments)
	var raw map[string]any
	if trimmed != "" {
		if err := json.Unmarshal([]byte(trimmed), &raw); err != nil {
			result := Result{
				Content: []message.Content{message.TextContent(
					"Invalid arguments for tool \"" + call.Name + "\": " + err.Error(),
				)},
				IsError: true,
			}
			return nil, &result
		}
	}
	if raw == nil {
		raw = map[string]any{}
	}
	// pi's prepareArguments: fold a legacy single oldText/newText face into
	// edits[] before schema validation.
	if call.Name == "edit" {
		var invalid *Result
		raw, invalid = prepareEditArguments(raw, call.Name)
		if invalid != nil {
			return nil, invalid
		}
	}
	spec := parameterSpecOf(call.Name)
	var missing []string
	for _, param := range spec {
		value, ok := raw[param.Name]
		if !ok || value == nil {
			missing = append(missing, param.Name)
			continue
		}
		if param.Kind == "number" {
			if _, ok := toNumber(value); !ok {
				result := Result{
					Content: []message.Content{message.TextContent(
						"Validation failed for tool \"" + call.Name + "\":\n  - " +
							param.Name + ": expected a number\n\nReceived arguments:\n" + trimmed,
					)},
					IsError: true,
				}
				return nil, &result
			}
		}
	}
	if len(missing) > 0 {
		lines := make([]string, len(missing))
		for i, name := range missing {
			lines[i] = "  - " + name + ": missing"
		}
		result := Result{
			Content: []message.Content{message.TextContent(
				"Validation failed for tool \"" + call.Name + "\":\n" +
					strings.Join(lines, "\n") + "\n\nReceived arguments:\n" + trimmed,
			)},
			IsError: true,
		}
		return nil, &result
	}
	return raw, nil
}

type parameterSpec struct {
	Name string
	Kind string // "string" / "number" / "boolean"
}

func parameterSpecOf(name string) []parameterSpec {
	switch name {
	case "read":
		return []parameterSpec{{"path", "string"}}
	case "write":
		return []parameterSpec{{"path", "string"}, {"content", "string"}}
	case "edit":
		return []parameterSpec{{"path", "string"}, {"edits", "array"}}
	case "bash", "powershell":
		return []parameterSpec{{"command", "string"}}
	case "grep":
		return []parameterSpec{{"pattern", "string"}}
	case "find":
		return []parameterSpec{{"pattern", "string"}}
	case "ls":
		return nil
	default:
		return nil
	}
}

// toNumber accepts numbers and numeric strings (pi-schema's coerce face:
// models often send "42" for a number).
func toNumber(value any) (float64, bool) {
	switch v := value.(type) {
	case float64:
		return v, true
	case float32:
		return float64(v), true
	case int:
		return float64(v), true
	case int64:
		return float64(v), true
	case string:
		trimmed := strings.TrimSpace(v)
		var number float64
		if err := json.Unmarshal([]byte(trimmed), &number); err == nil {
			return number, true
		}
	}
	return 0, false
}

func argString(args map[string]any, key string) (string, bool) {
	value, ok := args[key]
	if !ok {
		return "", false
	}
	text, ok := value.(string)
	return text, ok
}

func argNumber(args map[string]any, key string) (float64, bool) {
	value, ok := args[key]
	if !ok {
		return 0, false
	}
	return toNumber(value)
}

func argBool(args map[string]any, key string) (bool, bool) {
	value, ok := args[key]
	if !ok {
		return false, false
	}
	b, ok := value.(bool)
	return b, ok
}

// argEdits reads edits[]; a single {oldText, newText} object or a JSON
// string encoding one folds into a one-element list (pi prepareEditArguments:
// some models send an edits JSON string or a single edit object).
func argEdits(args map[string]any, callName string) ([]Edit, *Result) {
	value, ok := args["edits"]
	if !ok {
		return nil, nil
	}
	switch v := value.(type) {
	case string:
		var parsed any
		if err := json.Unmarshal([]byte(v), &parsed); err != nil {
			return nil, invalidEdits(callName, "edits is not valid JSON")
		}
		return foldEdits(parsed)
	case []any:
		return foldEdits(v)
	case map[string]any:
		edit, ok := singleEdit(v)
		if !ok {
			return nil, invalidEdits(callName, "edits must contain at least one replacement")
		}
		return []Edit{*edit}, nil
	default:
		return nil, invalidEdits(callName, "edits must contain at least one replacement")
	}
}

func foldEdits(value any) ([]Edit, *Result) {
	switch v := value.(type) {
	case []any:
		var edits []Edit
		for _, item := range v {
			object, ok := item.(map[string]any)
			if !ok {
				return nil, invalidEdits("edit", "edits[] must be objects")
			}
			edit, ok := singleEdit(object)
			if !ok {
				return nil, invalidEdits("edit", "edits[].oldText and edits[].newText must be strings")
			}
			edits = append(edits, *edit)
		}
		return edits, nil
	case map[string]any:
		edit, ok := singleEdit(v)
		if !ok {
			return nil, invalidEdits("edit", "edits must contain at least one replacement")
		}
		return []Edit{*edit}, nil
	default:
		return nil, invalidEdits("edit", "edits must contain at least one replacement")
	}
}

func singleEdit(object map[string]any) (*Edit, bool) {
	oldText, oldOk := object["oldText"].(string)
	newText, newOk := object["newText"].(string)
	if !oldOk || !newOk {
		return nil, false
	}
	return &Edit{OldText: oldText, NewText: newText}, true
}

func invalidEdits(name, detail string) *Result {
	return &Result{
		Content: []message.Content{message.TextContent(
			"Validation failed for tool \"" + name + "\":\n  - edits: " + detail,
		)},
		IsError: true,
	}
}

// prepareEditArguments folds the legacy single oldText/newText face into
// edits[] (pi edit.ts prepareEditArguments: when both edits[] and legacy
// oldText/newText are supplied, legacy is appended as the trailing entry).
func prepareEditArguments(raw map[string]any, callName string) (map[string]any, *Result) {
	oldText, oldOk := raw["oldText"].(string)
	newText, newOk := raw["newText"].(string)
	hasLegacy := oldOk && newOk
	if _, hasEdits := raw["edits"]; !hasEdits {
		if hasLegacy {
			raw["edits"] = []any{map[string]any{"oldText": oldText, "newText": newText}}
			delete(raw, "oldText")
			delete(raw, "newText")
		}
		return raw, nil
	}
	edits, invalid := argEdits(raw, callName)
	if invalid != nil {
		return nil, invalid
	}
	list := make([]any, 0, len(edits)+1)
	for _, edit := range edits {
		list = append(list, map[string]any{"oldText": edit.OldText, "newText": edit.NewText})
	}
	if hasLegacy {
		list = append(list, map[string]any{"oldText": oldText, "newText": newText})
		delete(raw, "oldText")
		delete(raw, "newText")
	}
	raw["edits"] = list
	return raw, nil
}
