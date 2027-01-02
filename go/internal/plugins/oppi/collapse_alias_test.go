// W4 & W5 unit tests distilled from oppi extension/oppi.ts:
// carriage-return progress bar folding, argument aliasing, and the
// full-table missing-argument error.
package oppi

import (
	"context"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/zt8989/pi-moon/go/internal/message"
	"github.com/zt8989/pi-moon/go/internal/runtime"
)

func TestCollapseCarriageReturnsW4(t *testing.T) {
	// Progress bar: each \r overwrites the line; only the final segment stays.
	input := "downloading 1%\rdownloading 50%\rdownloading 100%\nfinished\n"
	got := CollapseCarriageReturns(input)
	want := "downloading 100%\nfinished\n"
	if got != want {
		t.Fatalf("got %q, want %q", got, want)
	}
	// Plain text without \r passes through unchanged.
	plain := "line one\nline two\n"
	if CollapseCarriageReturns(plain) != plain {
		t.Fatalf("plain altered")
	}
	// CRLF normalizes to LF before folding.
	crlf := "step 1\rstep 2\r\nnext\r\n"
	if got := CollapseCarriageReturns(crlf); got != "step 2\nnext\n" {
		t.Fatalf("crlf = %q", got)
	}
	// Trailing bare \r (empty segment after last \r) keeps the last non-empty.
	trailing := "loading...\r\r"
	if got := CollapseCarriageReturns(trailing); got != "loading..." {
		t.Fatalf("trailing = %q", got)
	}
}

func TestAliasAndRequireArgsW5(t *testing.T) {
	aliases := AliasOrdered(map[string]any{"file_path": "/app/a.py", "start_line": 2}, readAliasOrder)
	if aliases["path"] != "/app/a.py" || aliases["offset"] != 2 {
		t.Fatalf("aliased = %+v", aliases)
	}
	if _, stillOld := aliases["file_path"]; stillOld {
		t.Fatalf("old key kept: %+v", aliases)
	}
	// Canonical key wins when both are supplied.
	both := AliasOrdered(map[string]any{"path": "/real", "file_path": "/alias"}, pathAliasOrder)
	if both["path"] != "/real" {
		t.Fatalf("canonical overwritten: %+v", both)
	}
	// F11: when two aliases for the same canonical key coexist, declaration
	// order decides deterministically (first alias in oppi's table wins).
	multi := AliasOrdered(map[string]any{"old_str": "first", "old_string": "second", "new_string": "n"}, editArgAliasOrder)
	if multi["oldText"] != "second" {
		t.Fatalf("declaration order not honored: got %v, want second", multi["oldText"])
	}
	// Missing required argument fails loudly naming the missing param,
	// unknown params, and the full parameter table.
	err := RequireArgs("read", map[string]any{"pathh": "/app/x"}, []ParamDoc{
		{Name: "path", Type: "string", Required: true},
		{Name: "offset", Type: "first line, 1-based", Required: false},
		{Name: "limit", Type: "number of lines", Required: false},
	})
	if err == nil {
		t.Fatal("expected missing-argument error")
	}
	msg := err.Error()
	for _, needle := range []string{
		`read: missing required argument "path".`,
		`Unknown argument "pathh".`,
		"path (string, required)",
		"offset (first line, 1-based, optional)",
		"limit (number of lines, optional)",
	} {
		if !strings.Contains(msg, needle) {
			t.Fatalf("error missing %q: %q", needle, msg)
		}
	}
	// Valid args return nil.
	if err := RequireArgs("bash", map[string]any{"command": "echo hi"}, []ParamDoc{
		{Name: "command", Type: "string", Required: true},
		{Name: "timeout", Type: "seconds", Required: false},
	}); err != nil {
		t.Fatalf("unexpected error: %v", err)
	}
}

func TestAliasEditsW5(t *testing.T) {
	args := map[string]any{
		"file_path": "a.py",
		"edits": []any{
			map[string]any{"old_string": "x = 1", "new_string": "x = 2"},
		},
	}
	args = AliasOrdered(args, editAliasOrder)
	args = AliasEdits(args, editArgAliasOrder)
	edits, ok := args["edits"].([]any)
	if !ok || len(edits) != 1 {
		t.Fatalf("edits = %+v", args["edits"])
	}
	first := edits[0].(map[string]any)
	if first["oldText"] != "x = 1" || first["newText"] != "x = 2" {
		t.Fatalf("first = %+v", first)
	}
}

// F12: plugin prepare appends top-level legacy {oldText, newText} as trailing
// entry when edits[] is also present (matching pi edit.ts prepareEditArguments).
func TestPluginPrepareEditLegacyAndEditsCoexistF12(t *testing.T) {
	dir := t.TempDir()
	if err := os.WriteFile(filepath.Join(dir, "f.txt"), []byte("one\ntwo\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	p := &Plugin{Cwd: dir}
	var editRun func(context.Context, message.ToolCall, func([]message.Content)) runtime.ToolOutcome
	for _, r := range p.Routes() {
		if r.Owns != nil && r.Owns("edit") {
			editRun = r.Run
		}
	}
	args := `{"file_path":"f.txt","edits":[{"old_string":"one","new_string":"ONE"}],"oldText":"two","newText":"TWO"}`
	out := editRun(t.Context(), message.ToolCall{ID: "1", Name: "edit", Arguments: args}, nil)
	if out.IsError {
		t.Fatalf("plugin combined edit failed: %q", message.ContentsText(out.Content))
	}
	data, _ := os.ReadFile(filepath.Join(dir, "f.txt"))
	if string(data) != "ONE\nTWO\n" {
		t.Fatalf("file content = %q", string(data))
	}
}
