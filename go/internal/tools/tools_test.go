// The tools executor: read / write / ls / grep / find / bash faces and the
// validation face (MoonBit tools_wbtest's e2e chain + pi's observable
// messages, ported to the default state).
package tools

import (
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/zt8989/pi-moon/go/internal/message"
	"github.com/zt8989/pi-moon/go/internal/sys"
)

func toolCall(name, args string) message.ToolCall {
	return message.ToolCall{ID: "1", Name: name, Arguments: args}
}

func text(t *testing.T, result Result) string {
	t.Helper()
	if len(result.Content) == 0 {
		return ""
	}
	return result.Content[0].Text
}

func TestWriteReadEditChain(t *testing.T) {
	dir := t.TempDir()
	write := Execute(t.Context(), dir, toolCall("write", `{"path":"notes.txt","content":"alpha\nbeta\ngamma\n"}`), Options{})
	if write.IsError || text(t, write) != "Successfully wrote to notes.txt" {
		t.Fatalf("write = %v %v", write.IsError, text(t, write))
	}
	read := Execute(t.Context(), dir, toolCall("read", `{"path":"notes.txt"}`), Options{})
	if read.IsError || text(t, read) != "alpha\nbeta\ngamma\n" {
		t.Fatalf("read = %v %q", read.IsError, text(t, read))
	}
}

func TestReadOffsetLimitAndNotices(t *testing.T) {
	dir := t.TempDir()
	var lines []string
	for i := 1; i <= 100; i++ {
		lines = append(lines, fmt.Sprintf("line-%d", i))
	}
	if err := os.WriteFile(filepath.Join(dir, "big.txt"), []byte(strings.Join(lines, "\n")+"\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	slice := Execute(t.Context(), dir, toolCall("read", `{"path":"big.txt","offset":2,"limit":2}`), Options{})
	if slice.IsError {
		t.Fatalf("slice = %v", text(t, slice))
	}
	body := text(t, slice)
	if !strings.HasPrefix(body, "line-2\nline-3\n") {
		t.Fatalf("slice = %q", body)
	}
	if !strings.Contains(body, "[98 more lines in file. Use offset=4 to continue.]") {
		t.Fatalf("slice = %q", body)
	}
}

func TestReadTruncationNotice(t *testing.T) {
	dir := t.TempDir()
	var lines []string
	for i := 1; i <= 3000; i++ {
		lines = append(lines, fmt.Sprintf("row-%d", i))
	}
	if err := os.WriteFile(filepath.Join(dir, "rows.txt"), []byte(strings.Join(lines, "\n")), 0o644); err != nil {
		t.Fatal(err)
	}
	read := Execute(t.Context(), dir, toolCall("read", `{"path":"rows.txt"}`), Options{})
	if read.IsError {
		t.Fatalf("read = %v", text(t, read))
	}
	body := text(t, read)
	if !strings.HasPrefix(body, "row-1\n") || !strings.Contains(body, "row-2000\n") {
		t.Fatalf("read kept wrong tail: %q...", body[:120])
	}
	if !strings.Contains(body, "[Showing lines 1-2000 of 3000. Use offset=2001 to continue.]") {
		t.Fatalf("notice missing: %q", body[len(body)-200:])
	}
	if read.Truncation == nil {
		t.Fatal("details face must carry the truncation")
	}
}

func TestReadOffsetBeyondEndErrors(t *testing.T) {
	dir := t.TempDir()
	// Trailing \n leaves a 3rd empty element under JS split("\n"), matching
	// pi read.ts ("a\nb\n" → 3 lines total).
	if err := os.WriteFile(filepath.Join(dir, "small.txt"), []byte("a\nb\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	read := Execute(t.Context(), dir, toolCall("read", `{"path":"small.txt","offset":10}`), Options{})
	if !read.IsError || !strings.Contains(text(t, read), "Offset 10 is beyond end of file (3 lines total)") {
		t.Fatalf("read = %v %q", read.IsError, text(t, read))
	}
}

func TestReadImageFace(t *testing.T) {
	dir := t.TempDir()
	// A real 2×2 PNG (scenarios.py's PNG).
	png, err := base64Decode("iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAIAAAD91JpzAAAAFklEQVR4nGP8z8DAwMDAxMDAwMDAAAANHQEDasKb6QAAAABJRU5ErkJggg==")
	if err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, "chart.png"), png, 0o644); err != nil {
		t.Fatal(err)
	}
	read := Execute(t.Context(), dir, toolCall("read", `{"path":"chart.png"}`), Options{})
	if read.IsError || len(read.Content) != 2 {
		t.Fatalf("read = %v %d blocks", read.IsError, len(read.Content))
	}
	note := read.Content[0].Text
	if !strings.Contains(note, "Read image file chart.png [image/png]") {
		t.Fatalf("note = %q", note)
	}
	if read.Content[1].Kind != message.ContentImage || !strings.HasPrefix(read.Content[1].Image, "data:image/png;base64,") {
		t.Fatalf("image block = %+v", read.Content[1])
	}
}

func TestReadImageResizedFace(t *testing.T) {
	dir := t.TempDir()
	// A wide PNG over 2000px triggers the resize face.
	img := makeSolidPNG(t, 2200, 40)
	if err := os.WriteFile(filepath.Join(dir, "wide.png"), img, 0o644); err != nil {
		t.Fatal(err)
	}
	read := Execute(t.Context(), dir, toolCall("read", `{"path":"wide.png"}`), Options{})
	if read.IsError {
		t.Fatalf("read = %v", text(t, read))
	}
	note := read.Content[0].Text
	if !strings.Contains(note, "resized from 2200x40 to 2000x") {
		t.Fatalf("note = %q", note)
	}
}

func TestReadBadImageGivesOmissionNote(t *testing.T) {
	dir := t.TempDir()
	// Valid PNG magic header + corrupt body: sniffed as image/png, decode
	// fails, pi returns the omission note as text (not an error).
	corruptPNG := append([]byte{0x89, 'P', 'N', 'G', '\r', '\n', 0x1a, '\n'}, []byte("corrupt-body")...)
	if err := os.WriteFile(filepath.Join(dir, "fake.png"), corruptPNG, 0o644); err != nil {
		t.Fatal(err)
	}
	read := Execute(t.Context(), dir, toolCall("read", `{"path":"fake.png"}`), Options{})
	if read.IsError || len(read.Content) != 1 || !strings.Contains(read.Content[0].Text, "[Image omitted:") {
		t.Fatalf("read = %v %v", read.IsError, read.Content)
	}
}

func TestValidationFace(t *testing.T) {
	dir := t.TempDir()
	missing := Execute(t.Context(), dir, toolCall("read", `{"pathh":"x"}`), Options{})
	if !missing.IsError || !strings.Contains(text(t, missing), "Validation failed for tool \"read\":") ||
		!strings.Contains(text(t, missing), "  - path: missing") {
		t.Fatalf("missing = %q", text(t, missing))
	}
	badJSON := Execute(t.Context(), dir, toolCall("read", "{not json"), Options{})
	if !badJSON.IsError || !strings.Contains(text(t, badJSON), "Invalid arguments for tool \"read\":") {
		t.Fatalf("badJSON = %q", text(t, badJSON))
	}
	unknown := Execute(t.Context(), dir, toolCall("nope", "{}"), Options{})
	if !unknown.IsError || !strings.Contains(text(t, unknown), "未知工具：nope") {
		t.Fatalf("unknown = %q", text(t, unknown))
	}
}

func TestLsFace(t *testing.T) {
	dir := t.TempDir()
	if err := os.MkdirAll(filepath.Join(dir, "sub"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, ".hidden"), []byte("x"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, "notes.txt"), []byte("x"), 0o644); err != nil {
		t.Fatal(err)
	}
	ls := Execute(t.Context(), dir, toolCall("ls", "{}"), Options{})
	if ls.IsError {
		t.Fatalf("ls = %v", text(t, ls))
	}
	body := text(t, ls)
	if !strings.Contains(body, "notes.txt") || !strings.Contains(body, "sub/") || !strings.Contains(body, ".hidden") {
		t.Fatalf("ls = %q", body)
	}
	empty := t.TempDir()
	lsEmpty := Execute(t.Context(), empty, toolCall("ls", "{}"), Options{})
	if text(t, lsEmpty) != "(empty directory)" {
		t.Fatalf("empty = %q", text(t, lsEmpty))
	}
}

func TestLsLimitNotice(t *testing.T) {
	dir := t.TempDir()
	for i := 0; i < 5; i++ {
		if err := os.WriteFile(filepath.Join(dir, fmt.Sprintf("f%d.txt", i)), []byte("x"), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	ls := Execute(t.Context(), dir, toolCall("ls", `{"limit":2}`), Options{})
	if ls.IsError || !strings.Contains(text(t, ls), "[2 entries limit reached. Use limit=4 for more]") {
		t.Fatalf("ls = %q", text(t, ls))
	}
}

func TestGrepFace(t *testing.T) {
	if _, ok := sys.ExecutableOnPath("rg"); !ok {
		t.Skip("ripgrep not on PATH")
	}
	dir := t.TempDir()
	if err := os.WriteFile(filepath.Join(dir, "code.txt"), []byte("alpha\nBETA\ngamma\nBETA\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	grep := Execute(t.Context(), dir, toolCall("grep", `{"pattern":"BETA","path":"."}`), Options{})
	if grep.IsError {
		t.Fatalf("grep = %v", text(t, grep))
	}
	body := text(t, grep)
	if !strings.Contains(body, "code.txt:2: BETA") || !strings.Contains(body, "code.txt:4: BETA") {
		t.Fatalf("grep = %q", body)
	}
	// context face: matches with ':' and context with '-'.
	withContext := Execute(t.Context(), dir, toolCall("grep", `{"pattern":"BETA","context":1}`), Options{})
	if withContext.IsError || !strings.Contains(text(t, withContext), "code.txt-1- alpha") {
		t.Fatalf("context = %q", text(t, withContext))
	}
	// file target: paths render as basename.
	fileTarget := Execute(t.Context(), dir, toolCall("grep", `{"pattern":"BETA","path":"code.txt"}`), Options{})
	if fileTarget.IsError || !strings.HasPrefix(text(t, fileTarget), "code.txt:2: ") {
		t.Fatalf("file target = %q", text(t, fileTarget))
	}
	none := Execute(t.Context(), dir, toolCall("grep", `{"pattern":"zzz-not-there"}`), Options{})
	if text(t, none) != "No matches found" {
		t.Fatalf("none = %q", text(t, none))
	}
}

func TestGrepMatchLimitNotice(t *testing.T) {
	if _, ok := sys.ExecutableOnPath("rg"); !ok {
		t.Skip("ripgrep not on PATH")
	}
	dir := t.TempDir()
	var lines []string
	for i := 0; i < 30; i++ {
		lines = append(lines, "hit")
	}
	if err := os.WriteFile(filepath.Join(dir, "many.txt"), []byte(strings.Join(lines, "\n")), 0o644); err != nil {
		t.Fatal(err)
	}
	grep := Execute(t.Context(), dir, toolCall("grep", `{"pattern":"hit","limit":5}`), Options{})
	if grep.IsError {
		t.Fatalf("grep = %v", text(t, grep))
	}
	body := text(t, grep)
	if !strings.Contains(body, "5 matches limit reached. Use limit=10 for more, or refine pattern") {
		t.Fatalf("grep = %q", body)
	}
	if !strings.Contains(body, "many.txt:5: hit") {
		t.Fatalf("grep = %q", body)
	}
}

func TestFindFace(t *testing.T) {
	dir := t.TempDir()
	if err := os.MkdirAll(filepath.Join(dir, "src", "deep"), 0o755); err != nil {
		t.Fatal(err)
	}
	for _, path := range []string{"src/a.ts", "src/deep/b.ts", "notes.md"} {
		if err := os.MkdirAll(filepath.Dir(filepath.Join(dir, path)), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(dir, path), []byte("x"), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	find := Execute(t.Context(), dir, toolCall("find", `{"pattern":"*.ts"}`), Options{})
	if find.IsError {
		t.Fatalf("find = %v", text(t, find))
	}
	body := text(t, find)
	if !strings.Contains(body, "src/a.ts") || !strings.Contains(body, "src/deep/b.ts") {
		t.Fatalf("find = %q", body)
	}
	if strings.Contains(body, "notes.md") {
		t.Fatalf("find leaked non-matching: %q", body)
	}
	pathPattern := Execute(t.Context(), dir, toolCall("find", `{"pattern":"src/**/*.ts"}`), Options{})
	if pathPattern.IsError || !strings.Contains(text(t, pathPattern), "src/a.ts") {
		t.Fatalf("path pattern = %q", text(t, pathPattern))
	}
	none := Execute(t.Context(), dir, toolCall("find", `{"pattern":"*.xyz"}`), Options{})
	if text(t, none) != "No files found matching pattern" {
		t.Fatalf("none = %q", text(t, none))
	}
}

func TestFindRespectsGitignoreWithFd(t *testing.T) {
	if _, ok := sys.ExecutableOnPath("fd"); !ok {
		t.Skip("fd not on PATH")
	}
	dir := t.TempDir()
	if err := os.MkdirAll(filepath.Join(dir, ".git"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, ".gitignore"), []byte("ignored.txt\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, "ignored.txt"), []byte("x"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, "kept.txt"), []byte("x"), 0o644); err != nil {
		t.Fatal(err)
	}
	find := Execute(t.Context(), dir, toolCall("find", `{"pattern":"*.txt"}`), Options{})
	if find.IsError {
		t.Fatalf("find = %v", text(t, find))
	}
	body := text(t, find)
	if strings.Contains(body, "ignored.txt") || !strings.Contains(body, "kept.txt") {
		t.Fatalf("gitignore not respected: %q", body)
	}
}

func TestBashFace(t *testing.T) {
	dir := t.TempDir()
	ok := Execute(t.Context(), dir, toolCall("bash", `{"command":"printf tool-ok"}`), Options{})
	if ok.IsError || text(t, ok) != "tool-ok" {
		t.Fatalf("bash = %v %q", ok.IsError, text(t, ok))
	}
	failing := Execute(t.Context(), dir, toolCall("bash", `{"command":"exit 3"}`), Options{})
	if !failing.IsError || !strings.Contains(text(t, failing), "Command exited with code 3") {
		t.Fatalf("failing = %v %q", failing.IsError, text(t, failing))
	}
	empty := Execute(t.Context(), dir, toolCall("bash", `{"command":"true"}`), Options{})
	if empty.IsError || text(t, empty) != "(no output)" {
		t.Fatalf("empty = %v %q", empty.IsError, text(t, empty))
	}
}

func TestBashMergesStdoutAndStderr(t *testing.T) {
	dir := t.TempDir()
	result := Execute(t.Context(), dir, toolCall("bash", `{"command":"printf first; printf E >&2; printf second"}`), Options{})
	if result.IsError || text(t, result) != "firstEsecond" {
		t.Fatalf("bash = %v %q", result.IsError, text(t, result))
	}
}

func TestBashNoDefaultTimeoutButExplicitKills(t *testing.T) {
	dir := t.TempDir()
	// No default timeout face: a fast command just works; the schema says
	// "no default timeout". The kill face is covered by the explicit-timeout
	// test below (a hang without a timeout cannot be asserted safely here).
	// Windows paths and tool output carry a trailing \n or \r\n depending on
	// the shell; strip only the trailing line ending on single-line echoes.
	quick := Execute(t.Context(), dir, toolCall("bash", `{"command":"echo quick"}`), Options{})
	if quick.IsError || strings.TrimSpace(text(t, quick)) != "quick" {
		t.Fatalf("quick = %v %q", quick.IsError, text(t, quick))
	}
}

func TestBashExplicitTimeoutKillsAndReports(t *testing.T) {
	dir := t.TempDir()
	result := Execute(t.Context(), dir, toolCall("bash", `{"command":"echo began; sleep 30","timeout":1}`), Options{})
	if !result.IsError {
		t.Fatal("timeout must be an error result")
	}
	body := text(t, result)
	if !strings.Contains(body, "began") || !strings.Contains(body, "Command timed out after 1 seconds") {
		t.Fatalf("timeout = %q", body)
	}
}

func TestBashTimeoutInvalidValuesFailLoudly(t *testing.T) {
	dir := t.TempDir()
	zero := Execute(t.Context(), dir, toolCall("bash", `{"command":"echo hi","timeout":0}`), Options{})
	if !zero.IsError || !strings.Contains(text(t, zero), "Invalid timeout: must be a finite number of seconds") {
		t.Fatalf("zero = %q", text(t, zero))
	}
	huge := Execute(t.Context(), dir, toolCall("bash", `{"command":"echo hi","timeout":99999999}`), Options{})
	if !huge.IsError || !strings.Contains(text(t, huge), "Invalid timeout: maximum is 2147483 seconds") {
		t.Fatalf("huge = %q", text(t, huge))
	}
}

func TestBashTruncatedOutputNamesTempFile(t *testing.T) {
	dir := t.TempDir()
	var sb strings.Builder
	for i := 1; i <= 3000; i++ {
		sb.WriteString("line-")
		sb.WriteString(fmt.Sprint(i))
		sb.WriteString("\n")
	}
	command := "i=1; while [ $i -le 3000 ]; do echo line-$i; i=$((i+1)); done"
	result := Execute(t.Context(), dir, toolCall("bash", `{"command":"`+command+`"}`), Options{})
	if result.IsError {
		t.Fatalf("bash = %v", text(t, result))
	}
	body := text(t, result)
	// pi tail truncation keeps the LAST 2000 lines (or 50KB) — line-1 is
	// omitted, line-1001..line-3000 survive, and the full file holds all 3000.
	if strings.Contains(body, "line-1\n") {
		t.Fatalf("tail truncation must drop line-1: %q", body[:100])
	}
	if !strings.Contains(body, "line-1001\n") {
		t.Fatalf("tail lost line-1001: %q", body[:100])
	}
	if !strings.Contains(body, "line-3000") {
		t.Fatalf("tail lost line-3000: %q", body[len(body)-100:])
	}
	if !strings.Contains(body, "[Showing lines ") || !strings.Contains(body, "Full output: ") {
		t.Fatalf("marker missing: %q", body[len(body)-250:])
	}
	if result.FullOutputPath == "" {
		t.Fatal("details face missing the full output path")
	}
	data, err := os.ReadFile(result.FullOutputPath)
	if err != nil || len(strings.Split(strings.TrimSpace(string(data)), "\n")) != 3000 {
		t.Fatalf("full output = %v (%d bytes)", err, len(data))
	}
	os.Remove(result.FullOutputPath)
	if sb.Len() == 0 {
		t.Fatal("unreachable")
	}
}

func TestBashProgressUpdatesStream(t *testing.T) {
	dir := t.TempDir()
	var snapshots []string
	result := Execute(t.Context(), dir, toolCall("bash", `{"command":"printf first; sleep 0.5; printf second"}`), Options{
		OnProgress: func(blocks []message.Content) {
			if len(blocks) > 0 {
				snapshots = append(snapshots, blocks[0].Text)
			}
		},
	})
	if result.IsError || text(t, result) != "firstsecond" {
		t.Fatalf("bash = %v %q", result.IsError, text(t, result))
	}
	if len(snapshots) == 0 || !strings.Contains(snapshots[len(snapshots)-1], "first") {
		t.Fatalf("snapshots = %v", snapshots)
	}
}

func TestBashWorkingDirectoryMissing(t *testing.T) {
	result := Execute(t.Context(), filepath.Join(t.TempDir(), "nope"), toolCall("bash", `{"command":"echo hi"}`), Options{})
	if !result.IsError || !strings.Contains(text(t, result), "Working directory does not exist") {
		t.Fatalf("result = %q", text(t, result))
	}
}

func TestBashEnvStripsParentSessionVars(t *testing.T) {
	t.Setenv("PI_MODEL", "parent-model")
	dir := t.TempDir()
	result := Execute(t.Context(), dir, toolCall("bash", `{"command":"printf %s \"$PI_MODEL\""}`), Options{})
	if result.IsError {
		t.Fatalf("bash = %v", text(t, result))
	}
	body := text(t, result)
	if strings.Contains(body, "parent-model") {
		t.Fatalf("parent session leaked into the shell env: %q", body)
	}
}

func TestPathCandidatesRecoverUnicodeSpaces(t *testing.T) {
	dir := t.TempDir()
	// Real name holds a plain space; the model emitted a narrow no-break
	// space (macOS screenshot case): unicodeSpaceFold recovers the plain one.
	if err := os.WriteFile(filepath.Join(dir, "report 2027.txt"), []byte("x"), 0o644); err != nil {
		t.Fatal(err)
	}
	read := Execute(t.Context(), dir, toolCall("read", `{"path":"report\u202F2027.txt"}`), Options{})
	if read.IsError {
		t.Fatalf("read = %v %q", read.IsError, text(t, read))
	}
}

func TestResolveToolSelection(t *testing.T) {
	// pi resolveDefaultTools face: plain names replace the default four,
	// +/- modify, unknown names pass through untouched by this function.
	if got := strings.Join(ResolveToolSelection(nil), ","); got != "read,bash,edit,write" {
		t.Fatalf("default = %q", got)
	}
	if got := strings.Join(ResolveToolSelection([]string{"bash"}), ","); got != "bash" {
		t.Fatalf("plain replace = %q", got)
	}
	if got := strings.Join(ResolveToolSelection([]string{"+grep", "+find"}), ","); got != "read,bash,edit,write,grep,find" {
		t.Fatalf("modifiers = %q", got)
	}
	if got := strings.Join(ResolveToolSelection([]string{"-edit", "-write", "+powershell"}), ","); got != "read,bash,powershell" {
		t.Fatalf("remove/add = %q", got)
	}
}

func TestDefinitionsForOrderAndSchema(t *testing.T) {
	definitions := DefinitionsFor([]string{"write", "read", "bash", "edit", "grep"})
	// Declaration order, not selection order (pi getTools face).
	wantOrder := "read,bash,edit,write,grep"
	var names []string
	for _, definition := range definitions {
		names = append(names, definition.Name)
	}
	if strings.Join(names, ",") != wantOrder {
		t.Fatalf("order = %q", strings.Join(names, ","))
	}
}

func TestBuiltinDefinitionsMatchPiStrings(t *testing.T) {
	read, ok := BuiltinToolDefinition("read")
	if !ok || !strings.HasPrefix(read.Description, "Read the contents of a file.") ||
		!strings.Contains(read.Description, "truncated to 2000 lines or 50KB") {
		t.Fatalf("read = %q", read.Description)
	}
	bash, ok := BuiltinToolDefinition("bash")
	if !ok || !strings.Contains(bash.Description, "truncated to last 2000 lines or 50KB") ||
		!strings.Contains(bash.Description, "Optionally provide a timeout in seconds") {
		t.Fatalf("bash = %q", bash.Description)
	}
	// The timeout schema text carries "no default timeout" (X13 face).
	if !strings.Contains(bash.Parameters, "no default timeout") {
		t.Fatalf("bash schema = %q", bash.Parameters)
	}
	edit, ok := BuiltinToolDefinition("edit")
	if !ok || !strings.Contains(edit.Description, "non-overlapping region") {
		t.Fatalf("edit = %q", edit.Description)
	}
	powershell, ok := BuiltinToolDefinition("powershell")
	if !ok || !strings.Contains(powershell.Description, "PowerShell") {
		t.Fatalf("powershell = %q", powershell.Description)
	}
}

func TestPromptContributions(t *testing.T) {
	if snippet, ok := PromptSnippet("bash"); !ok || snippet != "Execute bash commands (ls, grep, find, etc.)" {
		t.Fatalf("bash snippet = %q", snippet)
	}
	guidelines := PromptGuidelines("edit")
	if len(guidelines) != 2 {
		t.Fatalf("edit guidelines = %v", guidelines)
	}
	if got := PromptGuidelines("grep"); got != nil {
		t.Fatalf("grep guidelines = %v", got)
	}
}

func TestExcludeTools(t *testing.T) {
	got := ExcludeTools([]string{"read", "bash", "grep"}, []string{"bash"})
	if strings.Join(got, ",") != "read,grep" {
		t.Fatalf("exclude = %v", got)
	}
}

func TestPowerShellFace(t *testing.T) {
	dir := t.TempDir()
	result := Execute(t.Context(), dir, toolCall("powershell", `{"command":"Write-Output ps-ok"}`), Options{})
	body := text(t, result)
	if filepath.Separator == '\\' {
		if result.IsError || !strings.Contains(body, "ps-ok") {
			t.Fatalf("powershell = %v %q", result.IsError, body)
		}
	} else {
		if !result.IsError || !strings.Contains(body, "only available on Windows") {
			t.Fatalf("non-windows powershell = %v %q", result.IsError, body)
		}
	}
}
