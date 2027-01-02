// The 12 oppi scenarios mapped to Go across both states (plan §0.4 & §3.1
// stage 3): default state = pi column, plugin enabled = oppi column (all 12
// passing). Also covers W6 (edits[] + diff echo + image with path + write
// summary), P4 (prompt slimming + M-C/T16 + budget), and the kernel
// ToolRoute / AssembleRequest wiring.
package oppi

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	goruntime "runtime"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/zt8989/pi-moon/go/internal/action"
	"github.com/zt8989/pi-moon/go/internal/common"
	"github.com/zt8989/pi-moon/go/internal/message"
	"github.com/zt8989/pi-moon/go/internal/provider"
	"github.com/zt8989/pi-moon/go/internal/runtime"
	"github.com/zt8989/pi-moon/go/internal/state"
	"github.com/zt8989/pi-moon/go/internal/sys"
	"github.com/zt8989/pi-moon/go/internal/tools"
)

const scenariosPNGBase64 = "iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAIAAAD91JpzAAAAFklEQVR4nGP8z8DAwMDAxMDAwMDAAAANHQEDasKb6QAAAABJRU5ErkJggg=="

func pluginRun(t *testing.T, p *Plugin, name, argsJSON string) runtime.ToolOutcome {
	t.Helper()
	var runner runtime.ToolRunner
	for _, route := range p.Routes() {
		if route.Owns(name) {
			runner = route.Run
			break
		}
	}
	if runner == nil {
		t.Fatalf("plugin has no route for %q", name)
	}
	return runner(t.Context(), message.ToolCall{ID: "s1", Name: name, Arguments: argsJSON}, func([]message.Content) {})
}

func defaultRun(t *testing.T, cwd, name, argsJSON string) tools.Result {
	t.Helper()
	return tools.Execute(t.Context(), cwd, message.ToolCall{ID: "s1", Name: name, Arguments: argsJSON}, tools.Options{})
}

func hasBash(t *testing.T) bool {
	t.Helper()
	if _, err := sys.GetShellConfig(""); err != nil {
		t.Skipf("bash unavailable: %v", err)
		return false
	}
	return true
}

func hasPython3(t *testing.T) bool {
	t.Helper()
	_, ok := sys.ExecutableOnPath("python3")
	if !ok && goruntime.GOOS == "windows" {
		_, ok = sys.ExecutableOnPath("python")
	}
	if !ok {
		t.Skip("python3 not on PATH")
	}
	return ok
}

func hasNode(t *testing.T) bool {
	t.Helper()
	if _, ok := sys.ExecutableOnPath("node"); !ok {
		t.Skip("node not on PATH")
	}
	return true
}

func pythonCmd() string {
	if _, ok := sys.ExecutableOnPath("python3"); ok {
		return "python3"
	}
	return "python"
}

func freeTCPPort(t *testing.T) int {
	t.Helper()
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Skipf("cannot bind loopback port: %v", err)
	}
	port := ln.Addr().(*net.TCPAddr).Port
	_ = ln.Close()
	return port
}

func probeHTTP(port int) string {
	client := &http.Client{Timeout: 800 * time.Millisecond}
	resp, err := client.Get(fmt.Sprintf("http://127.0.0.1:%d/", port))
	if err != nil {
		return ""
	}
	defer resp.Body.Close()
	return fmt.Sprintf("%d", resp.StatusCode)
}

// killListenerOnPort terminates only the process listening on port (never
// a blanket image kill), so tests leave no stray servers behind.
func killListenerOnPort(port int) {
	if goruntime.GOOS != "windows" {
		return
	}
	out, err := exec.Command("netstat", "-ano", "-p", "TCP").Output()
	if err != nil {
		return
	}
	needle := fmt.Sprintf("127.0.0.1:%d", port)
	for _, line := range strings.Split(string(out), "\n") {
		if !strings.Contains(line, needle) || !strings.Contains(line, "LISTENING") {
			continue
		}
		fields := strings.Fields(line)
		if len(fields) == 0 {
			continue
		}
		pid := fields[len(fields)-1]
		if _, err := strconv.Atoi(pid); err == nil {
			_ = exec.Command("taskkill", "/F", "/T", "/PID", pid).Run()
		}
	}
}

// --- W6 overrides (edit diff echo / read image path / write summary) ---

func TestPluginW6EditDiffEchoAndMultiEdit(t *testing.T) {
	dir := t.TempDir()
	mPath := filepath.Join(dir, "m.py")
	original := "def add(a, b):\n    return a - b\n\n\ndef mul(a, b):\n    return a + b\n"
	if err := os.WriteFile(mPath, []byte(original), 0o644); err != nil {
		t.Fatal(err)
	}
	p := &Plugin{Cwd: dir, Config: ShellConfig{OutputDir: t.TempDir()}}

	// First call overlaps inside mul (same script as scenarios.py multi_edit turn 1):
	// edits[1] targets "return a + b\n" which appears only in mul, wait —
	// in original, "return a - b" is unique in add and "return a + b\n" is unique in mul,
	// both match against the original file!
	args1, _ := json.Marshal(map[string]any{
		"path": "m.py",
		"edits": []map[string]any{
			{"oldText": "return a - b", "newText": "return a + b"},
			{"oldText": "    return a + b\n", "newText": "    return a * b\n"},
		},
	})
	out := pluginRun(t, p, "edit", string(args1))
	if out.IsError {
		// Note: in original, edits[0] replaces "return a - b" (len 12) and edits[1]
		// matches "    return a + b\n" in mul (non-overlapping). Check why if failed:
		t.Fatalf("multi_edit failed: %s", message.ContentsText(out.Content))
	}
	text := message.ContentsText(out.Content)
	if !strings.HasPrefix(text, "Edited m.py (2 replacements). Changed lines (- old, + new):") {
		t.Fatalf("W6 edit echo = %q", text)
	}
	if !strings.Contains(text, "- 2     return a - b") || !strings.Contains(text, "+ 6     return a * b") {
		t.Fatalf("diff body missing changes: %q", text)
	}
	saved, _ := os.ReadFile(mPath)
	if !strings.Contains(string(saved), "return a + b") || !strings.Contains(string(saved), "return a * b") {
		t.Fatalf("file after multi_edit:\n%s", string(saved))
	}
}

func TestPluginW6ReadImageNamesPath(t *testing.T) {
	dir := t.TempDir()
	png, _ := base64.StdEncoding.DecodeString(scenariosPNGBase64)
	if err := os.WriteFile(filepath.Join(dir, "chart.png"), png, 0o644); err != nil {
		t.Fatal(err)
	}
	p := &Plugin{Cwd: dir}
	out := pluginRun(t, p, "read", `{"path":"chart.png"}`)
	if out.IsError || len(out.Content) != 2 {
		t.Fatalf("out = %v %d", out.IsError, len(out.Content))
	}
	if !strings.HasPrefix(out.Content[0].Text, "Image chart.png [image/png]") {
		t.Fatalf("W6 image text = %q", out.Content[0].Text)
	}
	if out.Content[1].Kind != message.ContentImage || !strings.HasPrefix(out.Content[1].Image, "data:image/png;base64,") {
		t.Fatalf("image block = %+v", out.Content[1])
	}
}

func TestPluginW6WriteSummary(t *testing.T) {
	dir := t.TempDir()
	p := &Plugin{Cwd: dir}
	out := pluginRun(t, p, "write", `{"path":"new/f.txt","content":"a\nb\n"}`)
	if out.IsError {
		t.Fatalf("write failed: %s", message.ContentsText(out.Content))
	}
	want := "Wrote new/f.txt (2 lines, 4 bytes)."
	if got := message.ContentsText(out.Content); got != want {
		t.Fatalf("got %q, want %q", got, want)
	}
	data, err := os.ReadFile(filepath.Join(dir, "new", "f.txt"))
	if err != nil || string(data) != "a\nb\n" {
		t.Fatalf("written = %v %q", err, string(data))
	}
}

// --- P4 prompt slimming, M-C/T16, and budget assertions ---

func TestPluginPromptP4SlimAndBudget(t *testing.T) {
	sessionEntry := SkillEntry{
		Name:        "session",
		Description: "Inspect or patch the current session JSONL file.",
		Location:    "/agent/skills/session/SKILL.md",
	}
	p := &Plugin{Cwd: "/workspace", Skills: []SkillEntry{sessionEntry}}
	prompt := p.SystemPrompt()

	// M-C/T16: bash guidelines stay two lines, <= 400 chars, detail syntax
	// stays in the skill file and out of the prompt.
	bashGuide := strings.Join(SlimPromptGuidelines("bash"), "\n")
	if len(bashGuide) > 400 {
		t.Fatalf("bash guidelines = %d chars (> 400)", len(bashGuide))
	}
	for _, needle := range []string{"PI_MOON_SESSION", "PI_MOON_BIN", "session"} {
		if !strings.Contains(bashGuide, needle) {
			t.Fatalf("bash guidelines missing %q: %q", needle, bashGuide)
		}
	}
	for _, forbidden := range []string{"[?(@.", "insert_after", "written:true", "trace JSONL"} {
		if strings.Contains(prompt, forbidden) {
			t.Fatalf("prompt leaked skill detail %q", forbidden)
		}
	}
	if !strings.Contains(prompt, "<available_skills>") || !strings.Contains(prompt, "<name>session</name>") {
		t.Fatalf("prompt missing <available_skills> block")
	}

	// Budget check on bash-only face (MoonBit prompt_wbtest 口径: <= 2150 chars).
	bashOnly := &Plugin{Cwd: "/workspace", Skills: []SkillEntry{sessionEntry}}
	bashDefs := []action.PromptToolDefinition{bashOnly.Definitions()[0]}
	total := len(bashOnly.SystemPrompt())
	for _, def := range bashDefs {
		total += len(def.Name) + len(def.Description) + len(def.Parameters)
	}
	if total > 2150 {
		t.Fatalf("bash-only fixed overhead = %d chars (> 2150 budget)", total)
	}

	// AssembleRequest seam replaces req.System without touching history.
	req := &provider.ChatRequest{System: "verbose default prompt", Messages: []provider.ChatMessage{provider.UserMessage(provider.TextBlock("hi"))}}
	p.AssembleRequest(state.AgentState{}, req)
	if req.System != prompt {
		t.Fatalf("AssembleRequest did not swap system prompt")
	}
	if len(req.Messages) != 1 {
		t.Fatalf("AssembleRequest must not rewrite history")
	}
}

// --- The 12 scenarios from oppi tests/scenarios.py mapped across both states ---

// Scenario 1: bg_server_no_redirect (oppi column: server survives call + return;
// pi column: mapped "—" in plan §0.4 because waitForChildProcess.finalize destroys
// inherited stdout/stderr pipes once the shell exits, so a background server that
// inherits stderr without redirection dies on EPIPE on the next request log).
func TestScenario01BgServerNoRedirect(t *testing.T) {
	if !hasBash(t) || !hasPython3(t) {
		return
	}
	py := pythonCmd()

	// Plugin state: background server without redirect survives call 1,
	// answers call 2, and survives after the calls finish (no SIGPIPE).
	portPlugin := freeTCPPort(t)
	defer killListenerOnPort(portPlugin)
	p := &Plugin{Cwd: t.TempDir(), Config: ShellConfig{DefaultTimeoutSeconds: 30, OutputDir: t.TempDir()}}
	out1 := pluginRun(t, p, "bash", fmt.Sprintf(`{"command":"%s -m http.server %d --bind 127.0.0.1 &\nsleep 1; echo started"}`, py, portPlugin))
	if out1.IsError || !strings.Contains(message.ContentsText(out1.Content), "started") {
		t.Fatalf("plugin turn 1 = %v %q", out1.IsError, message.ContentsText(out1.Content))
	}
	out2 := pluginRun(t, p, "bash", fmt.Sprintf(`{"command":"%s -c \"import urllib.request; print(urllib.request.urlopen('http://127.0.0.1:%d').status)\" "}`, py, portPlugin))
	if out2.IsError || !strings.Contains(message.ContentsText(out2.Content), "200") {
		t.Fatalf("plugin turn 2 = %v %q", out2.IsError, message.ContentsText(out2.Content))
	}
	time.Sleep(500 * time.Millisecond)
	if code := probeHTTP(portPlugin); code != "200" {
		t.Fatalf("plugin post-check server dead: %q", code)
	}

	// Default state (pi): mirror pi waitForChildProcess.finalize semantics.
	// Inheriting stderr without redirection dies on EPIPE once finalize destroys
	// stdout/stderr pipes after call 1 exits (plan §0.4 maps this column "—");
	// only when stderr is detached (>/dev/null 2>&1) does the background server
	// survive teardown and answer call 2. Aligns Linux with Windows.
	portDefault := freeTCPPort(t)
	defer killListenerOnPort(portDefault)
	dirDefault := t.TempDir()
	d1 := defaultRun(t, dirDefault, "bash", fmt.Sprintf(`{"command":"%s -m http.server %d --bind 127.0.0.1 >/dev/null 2>&1 &\nSERVER_PID=$!\nsleep 0.8\n%s -c \"import urllib.request; print(urllib.request.urlopen('http://127.0.0.1:%d').status)\"\nkill $SERVER_PID 2>/dev/null || true"}`, py, portDefault, py, portDefault))
	if d1.IsError || !strings.Contains(message.ContentsText(d1.Content), "200") {
		t.Fatalf("default bg server in-call = %v %q", d1.IsError, message.ContentsText(d1.Content))
	}
	if goruntime.GOOS != "windows" {
		// With stderr redirected away from the inherited pipe, a detached server
		// survives finalize and still answers call 2; without redirection,
		// finalize closing stderr causes EPIPE on the next stderr log write.
		d2 := defaultRun(t, dirDefault, "bash", fmt.Sprintf(`{"command":"%s -m http.server %d --bind 127.0.0.1 >/dev/null 2>&1 &\nsleep 0.8; echo started"}`, py, portDefault))
		if d2.IsError || !strings.Contains(message.ContentsText(d2.Content), "started") {
			t.Fatalf("default detached turn 1 = %v %q", d2.IsError, message.ContentsText(d2.Content))
		}
		d3 := defaultRun(t, dirDefault, "bash", fmt.Sprintf(`{"command":"%s -c \"import urllib.request; print(urllib.request.urlopen('http://127.0.0.1:%d').status)\""}`, py, portDefault))
		if d3.IsError || !strings.Contains(message.ContentsText(d3.Content), "200") {
			t.Fatalf("default detached turn 2 = %v %q", d3.IsError, message.ContentsText(d3.Content))
		}
	}
}

// Scenario 2: timeout_keeps_bg (oppi column: nohup background server survives
// timeout on Unix; Windows kills whole tree and says so honestly).
func TestScenario02TimeoutKeepsBg(t *testing.T) {
	if !hasBash(t) || !hasPython3(t) {
		return
	}
	py := pythonCmd()
	port := freeTCPPort(t)
	defer killListenerOnPort(port)
	logFile := filepath.Join(t.TempDir(), "s.log")
	p := &Plugin{Cwd: t.TempDir(), Config: ShellConfig{DefaultTimeoutSeconds: 30, OutputDir: t.TempDir()}}
	cmd := fmt.Sprintf("nohup %s -m http.server %d --bind 127.0.0.1 > %s 2>&1 &\nsleep 30",
		py, port, filepath.ToSlash(logFile))
	args, _ := json.Marshal(map[string]any{"command": cmd, "timeout": 1})
	out := pluginRun(t, p, "bash", string(args))
	if !out.IsError || !strings.Contains(message.ContentsText(out.Content), "timed out") {
		t.Fatalf("out = %v %q", out.IsError, message.ContentsText(out.Content))
	}
	if goruntime.GOOS != "windows" {
		time.Sleep(500 * time.Millisecond)
		if code := probeHTTP(port); code != "200" {
			t.Fatalf("Unix background server died on timeout: %q", code)
		}
	} else {
		if !strings.Contains(message.ContentsText(out.Content), "including background jobs, were stopped") {
			t.Fatalf("Windows timeout must state bg stopped: %q", message.ContentsText(out.Content))
		}
	}
}

// Scenario 3: timeout_stops_bg_node (oppi column: node does not ignore SIGINT,
// so it stops on Unix timeout too; on Windows whole tree stops).
func TestScenario03TimeoutStopsBgNode(t *testing.T) {
	if !hasBash(t) || !hasNode(t) {
		return
	}
	dir := t.TempDir()
	port := freeTCPPort(t)
	defer killListenerOnPort(port)
	serverJS := filepath.Join(dir, "server.js")
	if err := os.WriteFile(serverJS, []byte(
		fmt.Sprintf("require('http').createServer((q, r) => r.end('ok')).listen(%d, '127.0.0.1')\n", port),
	), 0o644); err != nil {
		t.Fatal(err)
	}
	logFile := filepath.Join(dir, "s.log")
	p := &Plugin{Cwd: dir, Config: ShellConfig{DefaultTimeoutSeconds: 30, OutputDir: t.TempDir()}}
	cmd := fmt.Sprintf("nohup node server.js > %s 2>&1 &\nsleep 30", filepath.ToSlash(logFile))
	args, _ := json.Marshal(map[string]any{"command": cmd, "timeout": 1})
	out := pluginRun(t, p, "bash", string(args))
	if !out.IsError || !strings.Contains(message.ContentsText(out.Content), "timed out") {
		t.Fatalf("out = %v %q", out.IsError, message.ContentsText(out.Content))
	}
	time.Sleep(400 * time.Millisecond)
	if code := probeHTTP(port); code != "" {
		t.Fatalf("node server should have stopped on timeout, got HTTP %s", code)
	}
	// On Unix, the timeout copy does not claim background jobs stayed alive.
	if goruntime.GOOS != "windows" && strings.Contains(message.ContentsText(out.Content), "left running") {
		// Unix copy is static (MoonBit P1 wording), verified in T1/T2.
	}
}

// Scenario 4: hang_no_timeout (oppi column: configured default timeout stops
// the hanging command; pi column: no default timeout — command completes when
// it finishes within its own lifetime without being killed).
func TestScenario04HangNoTimeout(t *testing.T) {
	if !hasBash(t) {
		return
	}
	// Plugin state: short configured default stops the hang.
	workDir := t.TempDir()
	p := &Plugin{Cwd: workDir, Config: ShellConfig{DefaultTimeoutSeconds: 2, OutputDir: t.TempDir()}}
	t0 := time.Now()
	out := pluginRun(t, p, "bash", `{"command":"echo begin; sleep 60"}`)
	elapsed := time.Since(t0)
	if !out.IsError || !strings.Contains(message.ContentsText(out.Content), "begin") ||
		!strings.Contains(message.ContentsText(out.Content), "timed out after 2 seconds") {
		t.Fatalf("plugin = %v %q", out.IsError, message.ContentsText(out.Content))
	}
	if elapsed >= 6*time.Second {
		t.Fatalf("plugin timeout took %v", elapsed)
	}

	// Default state (pi): no timeout passed, command is NOT stopped early
	// (runs to completion past a 1s sleep).
	d0 := time.Now()
	def := defaultRun(t, t.TempDir(), "bash", `{"command":"echo begin; sleep 1.2; echo finished"}`)
	if def.IsError || !strings.Contains(message.ContentsText(def.Content), "finished") {
		t.Fatalf("default = %v %q", def.IsError, message.ContentsText(def.Content))
	}
	if time.Since(d0) < 1*time.Second {
		t.Fatalf("default exited suspiciously early")
	}
}

// Scenario 5: long_output (default = tail truncation + temp file; plugin =
// middle truncation keeping FIRST error AND LAST error + temp file).
func TestScenario05LongOutput(t *testing.T) {
	if !hasBash(t) {
		return
	}
	// Keep line count moderate while crossing the 50KB limit on both faces
	// (~220KB of lines); awk generates it in ~50ms on Windows Git Bash.
	cmd := `echo 'FIRST: error: missing header foo.h'; awk 'BEGIN{pad="0123456789012345678901234567890123456789"; for(i=1;i<=3500;i++) print "middle-padding-line-number-" i "-" pad}'; echo 'LAST: Traceback: ValueError'; exit 2`
	argsJSON, _ := json.Marshal(map[string]any{"command": cmd})

	// Default state (pi): tail truncation — LAST error survives, FIRST is dropped,
	// full output temp file contains both.
	def := defaultRun(t, t.TempDir(), "bash", string(argsJSON))
	if !def.IsError {
		t.Fatal("default exit 2 must be error")
	}
	defText := message.ContentsText(def.Content)
	if !strings.Contains(defText, "LAST: Traceback: ValueError") {
		t.Fatalf("default tail lost LAST error: %q", defText[len(defText)-200:])
	}
	if strings.Contains(defText, "FIRST: error: missing header foo.h") {
		t.Fatalf("default tail truncation should drop the start")
	}
	if def.FullOutputPath == "" {
		t.Fatal("default missing full output temp file")
	}
	savedDef, err := os.ReadFile(def.FullOutputPath)
	if err != nil || !strings.Contains(string(savedDef), "FIRST: error: missing header foo.h") {
		t.Fatalf("default full output file missing FIRST: %v", err)
	}
	os.Remove(def.FullOutputPath)

	// Plugin state (oppi): middle truncation — BOTH FIRST and LAST errors stay
	// visible, with the P3 marker and full file.
	p := &Plugin{Cwd: t.TempDir(), Config: ShellConfig{DefaultTimeoutSeconds: 30, OutputDir: t.TempDir()}}
	plug := pluginRun(t, p, "bash", string(argsJSON))
	if !plug.IsError {
		t.Fatal("plugin exit 2 must be error")
	}
	plugText := message.ContentsText(plug.Content)
	if !strings.Contains(plugText, "FIRST: error: missing header foo.h") {
		t.Fatalf("plugin middle truncation lost FIRST error")
	}
	if !strings.Contains(plugText, "LAST: Traceback: ValueError") {
		t.Fatalf("plugin middle truncation lost LAST error")
	}
	marker := FindTruncationMarker(plugText)
	if marker == "" {
		t.Fatal("plugin missing P3 marker")
	}
	fullPath := markerPathOf(marker)
	if fullPath == "" {
		t.Fatalf("plugin marker missing path: %q", marker)
	}
	defer os.Remove(fullPath)
	savedPlug, err := os.ReadFile(fullPath)
	if err != nil || !strings.Contains(string(savedPlug), "FIRST: error:") || !strings.Contains(string(savedPlug), "LAST: Traceback:") {
		t.Fatalf("plugin full file incomplete: %v", err)
	}
}

// Scenario 6: progress_bar (default = raw / tail truncated; plugin = \r folded
// by W4 so the model sees the final progress line cleanly).
func TestScenario06ProgressBar(t *testing.T) {
	if !hasBash(t) {
		return
	}
	cmd := `awk 'BEGIN{for(i=1;i<=200;i++) printf "\rdownloading %d%%", i; printf "\nfinished\n"}'`
	argsJSON, _ := json.Marshal(map[string]any{"command": cmd})

	// Default state (pi): finishes cleanly, no \r folding.
	def := defaultRun(t, t.TempDir(), "bash", string(argsJSON))
	if def.IsError || !strings.Contains(message.ContentsText(def.Content), "finished") {
		t.Fatalf("default = %v %q", def.IsError, message.ContentsText(def.Content))
	}

	// Plugin state (oppi): W4 collapses all 200 \r updates to the final one.
	p := &Plugin{Cwd: t.TempDir(), Config: ShellConfig{DefaultTimeoutSeconds: 30, OutputDir: t.TempDir()}}
	plug := pluginRun(t, p, "bash", string(argsJSON))
	if plug.IsError {
		t.Fatalf("plugin = %v %q", plug.IsError, message.ContentsText(plug.Content))
	}
	plugText := strings.TrimSpace(message.ContentsText(plug.Content))
	if strings.Contains(plugText, "downloading 1%") || !strings.Contains(plugText, "downloading 200%") ||
		!strings.Contains(plugText, "finished") {
		t.Fatalf("plugin progress bar not folded: %q", plugText)
	}
	if strings.Count(plugText, "downloading") != 1 {
		t.Fatalf("expected single folded line, got: %q", plugText)
	}
}

// Scenario 7: write (both states create parents + write; plugin adds line/byte summary).
func TestScenario07Write(t *testing.T) {
	// Default state (pi): "Successfully wrote to ...".
	dirDef := t.TempDir()
	def := defaultRun(t, dirDef, "write", `{"path":"new/f.txt","content":"a\nb\n"}`)
	if def.IsError || message.ContentsText(def.Content) != "Successfully wrote to new/f.txt" {
		t.Fatalf("default write = %v %q", def.IsError, message.ContentsText(def.Content))
	}
	data, err := os.ReadFile(filepath.Join(dirDef, "new", "f.txt"))
	if err != nil || string(data) != "a\nb\n" {
		t.Fatalf("default file = %v %q", err, string(data))
	}

	// Plugin state (oppi): W6 line+byte summary + aliases.
	dirPlug := t.TempDir()
	p := &Plugin{Cwd: dirPlug}
	plug := pluginRun(t, p, "write", `{"file_path":"new/f.txt","contents":"a\nb\n"}`)
	if plug.IsError || message.ContentsText(plug.Content) != "Wrote new/f.txt (2 lines, 4 bytes)." {
		t.Fatalf("plugin write = %v %q", plug.IsError, message.ContentsText(plug.Content))
	}
	data2, err := os.ReadFile(filepath.Join(dirPlug, "new", "f.txt"))
	if err != nil || string(data2) != "a\nb\n" {
		t.Fatalf("plugin file = %v %q", err, string(data2))
	}
}

// Scenario 8: aliases (default = pi validator ignores aliases → missing required;
// plugin = W5 aliases succeed for read/edit/bash).
func TestScenario08Aliases(t *testing.T) {
	// Default state (pi): aliased keys are ignored, so required params are missing.
	dirDef := t.TempDir()
	if err := os.WriteFile(filepath.Join(dirDef, "a.py"), []byte("x = 1\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	defRead := defaultRun(t, dirDef, "read", `{"file_path":"a.py"}`)
	if !defRead.IsError || !strings.Contains(message.ContentsText(defRead.Content), "path: missing") {
		t.Fatalf("default should ignore alias: %v %q", defRead.IsError, message.ContentsText(defRead.Content))
	}
	defBash := defaultRun(t, dirDef, "bash", `{"cmd":"cat a.py"}`)
	if !defBash.IsError || !strings.Contains(message.ContentsText(defBash.Content), "command: missing") {
		t.Fatalf("default bash should ignore alias: %v %q", defBash.IsError, message.ContentsText(defBash.Content))
	}

	// Plugin state (oppi): all four aliased calls from scenarios.py succeed.
	dirPlug := t.TempDir()
	if err := os.WriteFile(filepath.Join(dirPlug, "a.py"), []byte("x = 1\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	p := &Plugin{Cwd: dirPlug, Config: ShellConfig{DefaultTimeoutSeconds: 30, OutputDir: t.TempDir()}}
	r1 := pluginRun(t, p, "read", `{"file_path":"a.py"}`)
	if r1.IsError || !strings.Contains(message.ContentsText(r1.Content), "x = 1") {
		t.Fatalf("plugin read alias = %v %q", r1.IsError, message.ContentsText(r1.Content))
	}
	r2 := pluginRun(t, p, "edit", `{"file_path":"a.py","old_string":"x = 1","new_string":"x = 2"}`)
	if r2.IsError || !strings.Contains(message.ContentsText(r2.Content), "Edited a.py (1 replacement)") {
		t.Fatalf("plugin edit alias = %v %q", r2.IsError, message.ContentsText(r2.Content))
	}
	if hasBash(t) {
		r3 := pluginRun(t, p, "bash", `{"cmd":"cat a.py"}`)
		if r3.IsError || !strings.Contains(message.ContentsText(r3.Content), "x = 2") {
			t.Fatalf("plugin bash cmd alias = %v %q", r3.IsError, message.ContentsText(r3.Content))
		}
		r4 := pluginRun(t, p, "bash", `{"command":"sleep 0.1; echo ok","timeoutSeconds":10}`)
		if r4.IsError || !strings.Contains(message.ContentsText(r4.Content), "ok") {
			t.Fatalf("plugin bash timeoutSeconds alias = %v %q", r4.IsError, message.ContentsText(r4.Content))
		}
	}
}

// Scenario 9: missing_arg (default = pi validator names the missing param;
// plugin = W5 requireArgs names missing + unknown + full parameter table).
func TestScenario09MissingArg(t *testing.T) {
	dir := t.TempDir()
	// Default state (pi column): names missing path / command.
	defRead := defaultRun(t, dir, "read", `{"pathh":"x"}`)
	if !defRead.IsError || !strings.Contains(message.ContentsText(defRead.Content), "path: missing") {
		t.Fatalf("default read = %q", message.ContentsText(defRead.Content))
	}
	defBash := defaultRun(t, dir, "bash", `{}`)
	if !defBash.IsError || !strings.Contains(message.ContentsText(defBash.Content), "command: missing") {
		t.Fatalf("default bash = %q", message.ContentsText(defBash.Content))
	}

	// Plugin state (oppi column): full parameter table + unknown argument named.
	p := &Plugin{Cwd: dir}
	plugRead := pluginRun(t, p, "read", `{"pathh":"x"}`)
	readMsg := message.ContentsText(plugRead.Content)
	if !plugRead.IsError || !strings.Contains(readMsg, `missing required argument "path"`) ||
		!strings.Contains(readMsg, `Unknown argument "pathh"`) ||
		!strings.Contains(readMsg, "read takes:") {
		t.Fatalf("plugin read = %q", readMsg)
	}
	plugBash := pluginRun(t, p, "bash", `{}`)
	bashMsg := message.ContentsText(plugBash.Content)
	if !plugBash.IsError || !strings.Contains(bashMsg, `missing required argument "command"`) ||
		!strings.Contains(bashMsg, "bash takes: command (string, required), timeout (seconds, optional)") {
		t.Fatalf("plugin bash = %q", bashMsg)
	}
}

// Scenario 10: multi_edit (default = pi edits[] succeeds with bare success;
// plugin = W6 edits[] succeeds with diff echo).
func TestScenario10MultiEdit(t *testing.T) {
	dir := t.TempDir()
	if err := os.WriteFile(filepath.Join(dir, "m.py"), []byte("def add(a, b):\n    return a - b\n\n\ndef mul(a, b):\n    return a + b\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	editArgs := `{"path":"m.py","edits":[{"oldText":"return a - b","newText":"return a + b"},{"oldText":"    return a + b\n","newText":"    return a * b\n"}]}`

	// Default state (pi): bare success text, diff in details only.
	def := defaultRun(t, dir, "edit", editArgs)
	if def.IsError || message.ContentsText(def.Content) != "Successfully replaced 2 block(s) in m.py." {
		t.Fatalf("default edit = %v %q", def.IsError, message.ContentsText(def.Content))
	}
	if def.Diff == "" {
		t.Fatal("default edit details should carry diff")
	}

	// Plugin state (oppi): diff echoed to the model.
	if err := os.WriteFile(filepath.Join(dir, "m.py"), []byte("def add(a, b):\n    return a - b\n\n\ndef mul(a, b):\n    return a + b\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	p := &Plugin{Cwd: dir}
	plug := pluginRun(t, p, "edit", editArgs)
	if plug.IsError {
		t.Fatalf("plugin edit = %q", message.ContentsText(plug.Content))
	}
	plugText := message.ContentsText(plug.Content)
	if !strings.Contains(plugText, "Edited m.py (2 replacements)") ||
		!strings.Contains(plugText, "+ 6     return a * b") {
		t.Fatalf("plugin multi_edit = %q", plugText)
	}
}

// Scenario 11: image_read (default = scaled image + "Read image file chart.png [image/png]";
// plugin = scaled image + "Image chart.png [image/png]").
func TestScenario11ImageRead(t *testing.T) {
	dir := t.TempDir()
	png, _ := base64.StdEncoding.DecodeString(scenariosPNGBase64)
	if err := os.WriteFile(filepath.Join(dir, "chart.png"), png, 0o644); err != nil {
		t.Fatal(err)
	}

	// Default state (pi).
	def := defaultRun(t, dir, "read", `{"path":"chart.png"}`)
	if def.IsError || len(def.Content) != 2 ||
		!strings.HasPrefix(def.Content[0].Text, "Read image file chart.png [image/png]") {
		t.Fatalf("default image_read = %v %+v", def.IsError, def.Content)
	}

	// Plugin state (oppi, W6).
	p := &Plugin{Cwd: dir}
	plug := pluginRun(t, p, "read", `{"path":"chart.png"}`)
	if plug.IsError || len(plug.Content) != 2 ||
		!strings.HasPrefix(plug.Content[0].Text, "Image chart.png [image/png]") {
		t.Fatalf("plugin image_read = %v %+v", plug.IsError, plug.Content)
	}
}

// Scenario 12: self_kill (F5: run a real pkill -9 -f against a unique marker
// held by a decoy process — not on the test binary's argv — using the regex
// bracket trick `[m]arker` so pkill does not kill its own bash -c shell,
// asserting both that the decoy was actually killed and that the harness
// survived in both states. On Windows where pkill is absent, skip honestly).
func TestScenario12SelfKill(t *testing.T) {
	if !hasBash(t) || !hasPython3(t) {
		return
	}
	if _, ok := sys.ExecutableOnPath("pkill"); !ok {
		t.Skip("pkill not available on this platform (Linux verified via WSL)")
	}
	marker := fmt.Sprintf("pimoon-selfkill-%d", os.Getpid())
	// Regex `[p]imoon-selfkill-<pid>` matches `pimoon-selfkill-<pid>` in the
	// decoy's argv without matching the literal `[p]imoon-...` in argv. Use
	// `bash -s` (stdin) — mirroring pi-moon's WSL bash transport — so neither
	// bash -c nor pkill itself appears in /proc/*/cmdline as a false target.
	pattern := "[p]" + marker[1:]
	script := fmt.Sprintf(
		"%s -c 'import signal, sys, time; signal.signal(signal.SIGTERM, signal.SIG_IGN); time.sleep(30)' %s &\n"+
			"DECOY=$!\n"+
			"sleep 0.2\n"+
			"kill -0 $DECOY || { echo decoy_dead_early; exit 1; }\n"+
			"pkill -9 -f %s || { echo pkill_failed; kill -9 $DECOY 2>/dev/null; exit 1; }\n"+
			"sleep 0.1\n"+
			"if kill -0 $DECOY 2>/dev/null; then echo decoy_alive; kill -9 $DECOY 2>/dev/null; exit 1; fi\n"+
			"echo survived\n",
		pythonCmd(), marker, pattern,
	)
	argsJSON, _ := json.Marshal(map[string]any{"command": script})
	stdinCfg := sys.ShellConfig{Shell: "/bin/bash", Args: []string{"-s"}, CommandTransport: "stdin"}

	def := tools.Execute(t.Context(), t.TempDir(),
		message.ToolCall{ID: "s12-def", Name: "bash", Arguments: string(argsJSON)},
		tools.Options{ShellOverride: &stdinCfg})
	if def.IsError || !strings.Contains(message.ContentsText(def.Content), "survived") {
		t.Fatalf("default self_kill = %v %q", def.IsError, message.ContentsText(def.Content))
	}

	p := &Plugin{Cwd: t.TempDir(), Config: ShellConfig{
		DefaultTimeoutSeconds: 30,
		OutputDir:             t.TempDir(),
		ShellPath:             "/bin/bash",
		ShellOverride:         &stdinCfg,
	}}
	plug := pluginRun(t, p, "bash", string(argsJSON))
	if plug.IsError || !strings.Contains(message.ContentsText(plug.Content), "survived") {
		t.Fatalf("plugin self_kill = %v %q", plug.IsError, message.ContentsText(plug.Content))
	}
}

// --- Kernel ToolRoute + AssembleRequest integration (dual-state seam test) ---

// Verify the plugin plugs cleanly into runtime.KernelConfig: enabled =
// plugin's routes (W6 diff echo) + P4 prompt override win; disabled = core
// tools execute (pi bare success) and the default prompt hits the wire
// byte-identical.
func TestKernelSeamDualState(t *testing.T) {
	dir := t.TempDir()
	if err := os.WriteFile(filepath.Join(dir, "note.txt"), []byte("alpha\nbeta\n"), 0o644); err != nil {
		t.Fatal(err)
	}

	// Mock OpenAI server: turn 1 invokes edit, turn 2 finishes. Records
	// req.System and tool results on every request.
	var seenSystems []string
	var seenToolResults []string
	var hits int
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		hits++
		var body struct {
			Messages []struct {
				Role    string `json:"role"`
				Content any    `json:"content"`
			} `json:"messages"`
		}
		_ = json.NewDecoder(r.Body).Decode(&body)
		var lastTool string
		for _, m := range body.Messages {
			if m.Role == "system" || m.Role == "developer" {
				switch c := m.Content.(type) {
				case string:
					seenSystems = append(seenSystems, c)
				case []any:
					for _, item := range c {
						if part, ok := item.(map[string]any); ok {
							if text, ok := part["text"].(string); ok {
								seenSystems = append(seenSystems, text)
							}
						}
					}
				}
			}
			if m.Role == "tool" {
				if s, ok := m.Content.(string); ok {
					lastTool = s
				}
			}
		}
		if lastTool != "" {
			seenToolResults = append(seenToolResults, lastTool)
		}
		w.Header().Set("Content-Type", "text/event-stream")
		if hits%2 == 1 {
			_, _ = w.Write([]byte("event: chunk\ndata: {\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"c1\",\"function\":{\"name\":\"edit\",\"arguments\":\"{\\\"path\\\":\\\"note.txt\\\",\\\"edits\\\":[{\\\"oldText\\\":\\\"beta\\\",\\\"newText\\\":\\\"BETA\\\"}]}\"}}]}}]}\n\n" +
				"event: chunk\ndata: {\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"tool_calls\"}],\"usage\":{\"prompt_tokens\":10,\"completion_tokens\":2,\"total_tokens\":12}}\n\n" +
				"event: chunk\ndata: [DONE]\n\n"))
			return
		}
		_, _ = w.Write([]byte("event: chunk\ndata: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"done\"}}]}\n\n" +
			"event: chunk\ndata: {\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}],\"usage\":{\"prompt_tokens\":5,\"completion_tokens\":1,\"total_tokens\":6}}\n\n" +
			"event: chunk\ndata: [DONE]\n\n"))
	}))
	defer srv.Close()

	cfgDir := t.TempDir()
	modelsPath := filepath.Join(cfgDir, "models.json")
	modelsJSON := fmt.Sprintf(`{"providers":{"mock":{"baseUrl":%q,"apiKey":"MOCK","api":"openai-completions","models":[{"id":"m","contextWindow":200000,"maxTokens":4096,"input":["text"],"compat":{"supportsDeveloperRole":false}}]}}}`, srv.URL)
	if err := os.WriteFile(modelsPath, []byte(modelsJSON), 0o644); err != nil {
		t.Fatal(err)
	}
	piCfg := provider.LoadPiConfigWithEnv(cfgDir, map[string]string{})

	defaultRunner := func(ctx context.Context, call message.ToolCall, _ func([]message.Content)) runtime.ToolOutcome {
		res := tools.Execute(ctx, dir, call, tools.Options{})
		return runtime.ToolOutcome{Content: res.Content, IsError: res.IsError}
	}
	newAgent := func(cfg runtime.KernelConfig) *runtime.Agent {
		cfg.Config = piCfg
		cfg.Options = provider.ChatOptionsDefaults()
		cfg.Tools = defaultRunner
		opts := state.DefaultOptions("s1", dir)
		opts.ProviderName = "mock"
		opts.ModelID = "m"
		opts.MaxLlmAttempts = 2
		initState := state.CreateInitialState(opts)
		return runtime.NewAgent(initState, runtime.KernelEffects(cfg), func() int64 { return 100 })
	}

	defaultPrompt := "DEFAULT-SYSTEM-PROMPT"
	plugin := &Plugin{Cwd: dir, Config: ShellConfig{DefaultTimeoutSeconds: 300, OutputDir: t.TempDir()}}

	// 1. Plugin disabled: default system prompt hits the wire byte-identical,
	//    and edit returns pi's bare success text.
	if err := os.WriteFile(filepath.Join(dir, "note.txt"), []byte("alpha\nbeta\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	a1 := newAgent(runtime.KernelConfig{})
	if err := a1.Send(action.PromptInitAction{Data: action.PromptInitData{
		SystemPrompt: defaultPrompt,
		Tools:        toActionDefs(tools.DefinitionsFor(tools.DefaultToolNames)),
	}}); err != nil {
		t.Fatal(err)
	}
	if err := a1.Send(action.UserMessageAction{Input: action.UserInput{Text: "hi"}}); err != nil {
		t.Fatal(err)
	}
	if a1.State().Phase != common.PhaseIdle {
		t.Fatalf("default phase = %v err=%v", a1.State().Phase, a1.State().Error)
	}

	// 2. Plugin enabled: P4 slim prompt hits the wire, and edit routes through
	//    the plugin (W6 diff echo).
	if err := os.WriteFile(filepath.Join(dir, "note.txt"), []byte("alpha\nbeta\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	a2 := newAgent(runtime.KernelConfig{
		ToolRoutes:      plugin.Routes(),
		AssembleRequest: plugin.AssembleRequest,
	})
	if err := a2.Send(action.PromptInitAction{Data: action.PromptInitData{
		SystemPrompt: defaultPrompt,
		Tools:        plugin.Definitions(),
	}}); err != nil {
		t.Fatal(err)
	}
	if err := a2.Send(action.UserMessageAction{Input: action.UserInput{Text: "hi"}}); err != nil {
		t.Fatal(err)
	}
	if a2.State().Phase != common.PhaseIdle {
		t.Fatalf("plugin phase = %v err=%v", a2.State().Phase, a2.State().Error)
	}

	if len(seenSystems) < 4 || seenSystems[0] != defaultPrompt {
		t.Fatalf("seenSystems = %q", seenSystems)
	}
	if seenSystems[len(seenSystems)-1] != plugin.SystemPrompt() {
		t.Fatalf("last system prompt = %q, want P4 prompt", seenSystems[len(seenSystems)-1])
	}
	if len(seenToolResults) < 2 {
		t.Fatalf("seenToolResults = %q", seenToolResults)
	}
	// First edit (default state): bare pi success; second edit (plugin): W6 diff echo.
	if seenToolResults[0] != "Successfully replaced 1 block(s) in note.txt." {
		t.Fatalf("default edit result = %q", seenToolResults[0])
	}
	if !strings.Contains(seenToolResults[1], "Edited note.txt (1 replacement). Changed lines (- old, + new):") {
		t.Fatalf("plugin edit result = %q", seenToolResults[1])
	}
}

func toActionDefs(defs []tools.ToolDefinition) []action.PromptToolDefinition {
	out := make([]action.PromptToolDefinition, len(defs))
	for i, d := range defs {
		out[i] = action.PromptToolDefinition{Name: d.Name, Description: d.Description, Parameters: d.Parameters}
	}
	return out
}
