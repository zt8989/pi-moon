// The tool table: names, default exposure, definitions, prompt
// contributions. Default exposure = pi DEFAULT_TOOL_NAMES (read / bash /
// edit / write; X13 locked); powershell / grep / find / ls have built-in
// implementations and join via defaultTools / -t but are not default.
package tools

import (
	"strings"
)

// BuiltinToolNames is the implemented registry (pi BUILTIN_TOOL_NAMES face:
// the eight tools, declaration order = prompt order).
var BuiltinToolNames = []string{"read", "bash", "edit", "write", "powershell", "grep", "find", "ls"}

// DefaultToolNames is the default exposure (pi DEFAULT_TOOL_NAMES, X13).
var DefaultToolNames = []string{"read", "bash", "edit", "write"}

// IsBuiltinTool reports whether the name has a built-in implementation.
func IsBuiltinTool(name string) bool {
	for _, candidate := range BuiltinToolNames {
		if candidate == name {
			return true
		}
	}
	return false
}

// ResolveToolSelection resolves a defaultTools list the way pi
// resolveDefaultTools does: empty/nil returns DEFAULT_TOOL_NAMES; plain names
// replace DEFAULT_TOOL_NAMES; only +name/-name entries modify the default
// list, in order. Unknown names are neither an error nor dropped by this
// function (pi's behavior); the CLI -t escape hatch bypasses it entirely.
func ResolveToolSelection(entries []string) []string {
	if len(entries) == 0 {
		return append([]string(nil), DefaultToolNames...)
	}
	var plain []string
	for _, entry := range entries {
		if !isToolModifier(entry) {
			plain = append(plain, entry)
		}
	}
	base := plain
	if len(plain) == 0 {
		base = append([]string(nil), DefaultToolNames...)
	}
	tools := append([]string(nil), base...)
	for _, entry := range entries {
		if !isToolModifier(entry) {
			continue
		}
		name := entry[1:]
		index := indexOfName(tools, name)
		if index >= 0 {
			if strings.HasPrefix(entry, "-") {
				tools = append(tools[:index], tools[index+1:]...)
			}
			continue
		}
		if strings.HasPrefix(entry, "+") && name != "" {
			tools = append(tools, name)
		}
	}
	return tools
}

func isToolModifier(entry string) bool {
	return strings.HasPrefix(entry, "+") || strings.HasPrefix(entry, "-")
}

func indexOfName(names []string, name string) int {
	for i, candidate := range names {
		if candidate == name {
			return i
		}
	}
	return -1
}

// ExcludeTools removes names from a selection (the CLI --exclude-tools face).
func ExcludeTools(names []string, excluded []string) []string {
	var out []string
	for _, name := range names {
		if indexOfName(excluded, name) < 0 {
			out = append(out, name)
		}
	}
	return out
}

// DefinitionsFor turns a name list into tool definitions, ordered by
// BuiltinToolNames declaration order (pi getTools: iterate the builtin table
// and filter, so the order does not follow the selection's spelling).
func DefinitionsFor(names []string) []ToolDefinition {
	var out []ToolDefinition
	for _, name := range BuiltinToolNames {
		if indexOfName(names, name) >= 0 {
			if definition, ok := BuiltinToolDefinition(name); ok {
				out = append(out, definition)
			}
		}
	}
	return out
}

// ToolDefinition is one tool's model-facing definition (name / description /
// JSON schema text; the schema goes verbatim into the request's
// function.parameters).
type ToolDefinition struct {
	Name        string
	Description string
	Parameters  string
}

// BuiltinToolDefinition returns the pi-shaped definition for one tool.
func BuiltinToolDefinition(name string) (ToolDefinition, bool) {
	switch name {
	case "read":
		return ToolDefinition{
			Name:        "read",
			Description: "Read the contents of a file. Supports text files and images (jpg, png, gif, webp, bmp). Images are sent as attachments. For text files, output is truncated to 2000 lines or 50KB (whichever is hit first). Use offset/limit for large files. When you need the full file, continue with offset until complete.",
			Parameters:  ReadParameters,
		}, true
	case "bash":
		return ToolDefinition{
			Name:        "bash",
			Description: "Execute a bash command in the current working directory. Returns stdout and stderr. Output is truncated to last 2000 lines or 50KB (whichever is hit first). If truncated, full output is saved to a temp file. Optionally provide a timeout in seconds.",
			Parameters:  ShellParameters,
		}, true
	case "edit":
		return ToolDefinition{
			Name:        "edit",
			Description: "Edit a single file using exact text replacement. Every edits[].oldText must match a unique, non-overlapping region of the original file. If two changes affect the same block or nearby lines, merge them into one edit instead of emitting overlapping edits. Do not include large unchanged regions just to connect distant changes.",
			Parameters:  EditParameters,
		}, true
	case "write":
		return ToolDefinition{
			Name:        "write",
			Description: "Write content to a file. Creates the file if it doesn't exist, overwrites if it does. Automatically creates parent directories.",
			Parameters:  WriteParameters,
		}, true
	case "powershell":
		return ToolDefinition{
			Name:        "powershell",
			Description: "Execute a PowerShell command in the current working directory. Returns stdout and stderr. Output is truncated to last 2000 lines or 50KB (whichever is hit first). If truncated, full output is saved to a temp file. Optionally provide a timeout in seconds.",
			Parameters:  ShellParameters,
		}, true
	case "grep":
		return ToolDefinition{
			Name:        "grep",
			Description: "Search file contents for a pattern. Returns matching lines with file paths and line numbers. Respects .gitignore. Output is truncated to 100 matches or 50KB (whichever is hit first). Long lines are truncated to 500 chars.",
			Parameters:  GrepParameters,
		}, true
	case "find":
		return ToolDefinition{
			Name:        "find",
			Description: "Search for files by glob pattern. Returns matching file paths relative to the search directory. Respects .gitignore. Output is truncated to 1000 results or 50KB (whichever is hit first).",
			Parameters:  FindParameters,
		}, true
	case "ls":
		return ToolDefinition{
			Name:        "ls",
			Description: "List directory contents. Returns entries sorted alphabetically, with '/' suffix for directories. Includes dotfiles. Output is truncated to 500 entries or 50KB (whichever is hit first).",
			Parameters:  LsParameters,
		}, true
	default:
		return ToolDefinition{}, false
	}
}

// PromptSnippet is the system prompt one-liner (pi promptSnippet).
func PromptSnippet(name string) (string, bool) {
	switch name {
	case "read":
		return "Read file contents", true
	case "write":
		return "Create or overwrite files", true
	case "edit":
		return "Make precise file edits with exact text replacement, including multiple disjoint edits in one call", true
	case "bash":
		return "Execute bash commands (ls, grep, find, etc.)", true
	case "powershell":
		return "Execute PowerShell commands", true
	case "grep":
		return "Search file contents for patterns (respects .gitignore)", true
	case "find":
		return "Find files by glob pattern (respects .gitignore)", true
	case "ls":
		return "List directory contents", true
	default:
		return "", false
	}
}

// PromptGuidelines are the per-tool usage lines (pi promptGuidelines).
func PromptGuidelines(name string) []string {
	switch name {
	case "read":
		return []string{"Use read to examine files instead of cat or sed."}
	case "write":
		return []string{"Use write only for new files or complete rewrites."}
	case "edit":
		return []string{
			"Use edit for targeted changes. Batch changes to one file in a single call.",
			"Each edits[].oldText must exactly and uniquely match the original file. Keep matches short and non-overlapping; merge nearby changes without including large unchanged regions.",
		}
	case "bash", "powershell":
		return []string{"You can inspect PI_* environment variables for current model and session details."}
	default:
		return nil
	}
}

// Schemas: byte-for-byte the JSON pi sends in function.parameters (typebox
// output spelled out; ordering = pi's declaration order).
// ReadParameters
const ReadParameters = `{"type":"object","properties":{"path":{"type":"string","description":"Path to the file to read (relative or absolute)"},"offset":{"type":"number","description":"Line number to start reading from (1-indexed)"},"limit":{"type":"number","description":"Maximum number of lines to read"}},"required":["path"]}`

// WriteParameters
const WriteParameters = `{"type":"object","properties":{"path":{"type":"string","description":"Path to the file to write (relative or absolute)"},"content":{"type":"string","description":"Content to write to the file"}},"required":["path","content"]}`

// EditParameters
const EditParameters = `{"type":"object","properties":{"path":{"type":"string","description":"Path to the file to edit (relative or absolute)"},"edits":{"type":"array","description":"One or more targeted replacements. Each edit is matched against the original file, not incrementally. Do not include overlapping or nested edits. If two changes touch the same block or nearby lines, merge them into one edit instead.","items":{"type":"object","properties":{"oldText":{"type":"string","description":"Exact text for one targeted replacement. It must be unique in the original file and must not overlap with any other edits[].oldText in the same call."},"newText":{"type":"string","description":"Replacement text for this targeted edit."}},"required":["oldText","newText"]}}},"required":["path","edits"]}`

// ShellParameters
const ShellParameters = `{"type":"object","properties":{"command":{"type":"string","description":"Shell command to execute"},"timeout":{"type":"number","description":"Timeout in seconds (optional, no default timeout)"}},"required":["command"]}`

// GrepParameters
const GrepParameters = `{"type":"object","properties":{"pattern":{"type":"string","description":"Search pattern (regex or literal string)"},"path":{"type":"string","description":"Directory or file to search (default: current directory)"},"glob":{"type":"string","description":"Filter files by glob pattern relative to path, e.g. 'src/**/*.ts'. Without '/', e.g. '*.ts', it matches file names at any depth"},"ignoreCase":{"type":"boolean","description":"Case-insensitive search (default: false)"},"literal":{"type":"boolean","description":"Treat pattern as literal string instead of regex (default: false)"},"context":{"type":"number","description":"Number of lines to show before and after each match (default: 0)"},"limit":{"type":"number","description":"Maximum number of matches to return (default: 100)"}},"required":["pattern"]}`

// FindParameters
const FindParameters = `{"type":"object","properties":{"pattern":{"type":"string","description":"Glob pattern relative to the search directory, e.g. 'src/**/*.ts'. Without '/', e.g. '*.ts', it matches file names at any depth"},"path":{"type":"string","description":"Directory to search in (default: current directory)"},"limit":{"type":"number","description":"Maximum number of results (default: 1000)"}},"required":["pattern"]}`

// LsParameters
const LsParameters = `{"type":"object","properties":{"path":{"type":"string","description":"Directory to list (default: current directory)"},"limit":{"type":"number","description":"Maximum number of entries to return (default: 500)"}}}`
