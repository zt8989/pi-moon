// Plugin shell tests — ports of MoonBit tools_wbtest's P1–P4 cases
// (T1/T2, T3, T4, T5, T11, T12, T13, T17, T22, plus the illegal-config
// fallback diagnostic).
package oppi

import (
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
	"time"

	"github.com/zt8989/pi-moon/go/internal/message"
	"github.com/zt8989/pi-moon/go/internal/sys"
)

func requireBash(t *testing.T) {
	t.Helper()
	if _, err := sys.GetShellConfig(""); err != nil {
		t.Skipf("no bash shell available: %v", err)
	}
}

func bashArgs(t *testing.T, command string, timeout *float64) map[string]any {
	t.Helper()
	args := map[string]any{"command": command}
	if timeout != nil {
		args["timeout"] = *timeout
	}
	return args
}

func floatPtr(v float64) *float64 { return &v }

// markerPathOf extracts the full-output path from a P3 marker
// (MoonBit marker_path_of).
func markerPathOf(marker string) string {
	at := strings.Index(marker, "full output")
	if at < 0 {
		return ""
	}
	rest := marker[at+len("full output"):]
	colon := strings.Index(rest, ": ")
	if colon < 0 {
		return ""
	}
	tail := rest[colon+2:]
	if semi := strings.IndexByte(tail, ';'); semi >= 0 {
		return tail[:semi]
	}
	return tail
}

// T1 / T2: default timeout triggers, platform copy tells the truth, no output
// means the temp file is deleted.
func TestPluginShellT1T2DefaultTimeout(t *testing.T) {
	requireBash(t)
	outDir := t.TempDir()
	t0 := time.Now()
	result, err := RunShell(
		t.Context(),
		ShellConfig{DefaultTimeoutSeconds: 1, OutputDir: outDir},
		bashArgs(t, "sleep 10", nil),
		t.TempDir(),
		nil, nil, time.Now,
	)
	elapsed := time.Since(t0)
	if err != nil {
		t.Fatalf("RunShell error: %v", err)
	}
	if !result.IsError {
		t.Fatalf("expected error result: %+v", result)
	}
	text := message.ContentsText(result.Content)
	for _, needle := range []string{
		"timed out after 1 seconds",
		"background",
		"timeout",
		`pass "timeout"`,
	} {
		if !strings.Contains(text, needle) {
			t.Fatalf("text missing %q: %q", needle, text)
		}
	}
	if elapsed >= 4*time.Second {
		t.Fatalf("timeout took too long: %v", elapsed)
	}
	if runtime.GOOS == "windows" {
		if !strings.Contains(text, "including background jobs, were stopped") ||
			!strings.Contains(text, "detached from the shell") {
			t.Fatalf("Windows copy mismatch: %q", text)
		}
	} else {
		if !strings.Contains(text, "left running") ||
			!strings.Contains(text, "poll the output file") {
			t.Fatalf("Unix copy mismatch: %q", text)
		}
	}
	// Empty timeout deletes the output file.
	entries, _ := os.ReadDir(outDir)
	if len(entries) != 0 {
		t.Fatalf("expected empty outDir after no-output timeout, got %d entries", len(entries))
	}
}

// T3: per-call timeout overrides the default timeout.
func TestPluginShellT3CallTimeoutOverridesDefault(t *testing.T) {
	requireBash(t)
	result, err := RunShell(
		t.Context(),
		ShellConfig{DefaultTimeoutSeconds: 1, OutputDir: t.TempDir()},
		bashArgs(t, "sleep 1.5; echo late", floatPtr(5)),
		t.TempDir(),
		nil, nil, time.Now,
	)
	if err != nil || result.IsError {
		t.Fatalf("result = %v %+v", err, result)
	}
	if !strings.Contains(message.ContentsText(result.Content), "late") {
		t.Fatalf("content = %q", message.ContentsText(result.Content))
	}
}

// T4: illegal per-call timeout fails loudly (never falls back silently).
func TestPluginShellT4IllegalCallTimeoutFailsLoudly(t *testing.T) {
	requireBash(t)
	result, err := RunShell(
		t.Context(),
		ShellConfig{DefaultTimeoutSeconds: 5, OutputDir: t.TempDir()},
		bashArgs(t, "echo hi", floatPtr(0)),
		t.TempDir(),
		nil, nil, time.Now,
	)
	if err == nil || !strings.Contains(err.Error(), "Invalid timeout") {
		t.Fatalf("err = %v, result = %+v", err, result)
	}
}

// P1 config rule: negative settings default falls back to 300 with diagnostic;
// 0 disables.
func TestPluginShellP1ConfigFallbackAndZeroDisable(t *testing.T) {
	val, diag := resolveDefaultTimeout(-5)
	if val != DefaultTimeoutSeconds || !strings.Contains(diag, "fell back to 300s") {
		t.Fatalf("negative config = %d, %q", val, diag)
	}
	zero, diagZero := resolveDefaultTimeout(0)
	if zero != 0 || diagZero != "" {
		t.Fatalf("zero config = %d, %q", zero, diagZero)
	}
	// 24h ceiling on per-call timeout.
	if capped := capCallTimeout(48 * time.Hour); capped != 24*time.Hour {
		t.Fatalf("cap = %v", capped)
	}
}

// T5: [took Ns] appears only when elapsed >= threshold; non-zero exit keeps
// its status sentence. Uses an injected clock so the assertion never depends
// on Windows Git Bash startup jitter (checklist K3).
func TestPluginShellT5SlowNoticeAndExitCode(t *testing.T) {
	requireBash(t)
	cfg := ShellConfig{DefaultTimeoutSeconds: 30, SlowNoticeSeconds: 5, OutputDir: t.TempDir()}
	dir := t.TempDir()

	slowClock := func() func() time.Time {
		calls := 0
		base := time.Date(2027, 1, 2, 0, 0, 0, 0, time.UTC)
		return func() time.Time {
			calls++
			if calls == 1 {
				return base
			}
			return base.Add(6 * time.Second)
		}
	}
	slow, err := RunShell(t.Context(), cfg, bashArgs(t, "echo done", nil), dir, nil, nil, slowClock())
	if err != nil || slow.IsError {
		t.Fatalf("slow = %v %+v", err, slow)
	}
	if !strings.Contains(message.ContentsText(slow.Content), "[took 6s]") {
		t.Fatalf("slow missing notice: %q", message.ContentsText(slow.Content))
	}

	fastClock := func() func() time.Time {
		calls := 0
		base := time.Date(2027, 1, 2, 0, 0, 0, 0, time.UTC)
		return func() time.Time {
			calls++
			if calls == 1 {
				return base
			}
			return base.Add(2 * time.Second)
		}
	}
	fast, err := RunShell(t.Context(), cfg, bashArgs(t, "echo quick", nil), dir, nil, nil, fastClock())
	if err != nil || fast.IsError {
		t.Fatalf("fast = %v %+v", err, fast)
	}
	if strings.Contains(message.ContentsText(fast.Content), "[took") {
		t.Fatalf("fast unexpectedly had notice: %q", message.ContentsText(fast.Content))
	}

	failed, err := RunShell(t.Context(), cfg, bashArgs(t, "exit 3", nil), dir, nil, nil, fastClock())
	if err != nil || !failed.IsError {
		t.Fatalf("failed = %v %+v", err, failed)
	}
	text := message.ContentsText(failed.Content)
	if !strings.Contains(text, "Command exited with code 3") || strings.Contains(text, "[took") {
		t.Fatalf("failed = %q", text)
	}
}

// T10 / T22: long output keeps head AND tail, marker points at the saved file
// (3000 lines); short output deletes the file.
func TestPluginShellT10T22TruncationAndRetention(t *testing.T) {
	requireBash(t)
	outDir := t.TempDir()
	cfg := ShellConfig{DefaultTimeoutSeconds: 30, OutputDir: outDir}
	dir := t.TempDir()

	// Untruncated: no marker, no file left behind.
	quiet, err := RunShell(t.Context(), cfg, bashArgs(t, "echo hi", nil), dir, nil, nil, time.Now)
	if err != nil || quiet.IsError {
		t.Fatalf("quiet = %v %+v", err, quiet)
	}
	qText := message.ContentsText(quiet.Content)
	if strings.Contains(qText, " omitted") {
		t.Fatalf("unexpected omission: %q", qText)
	}
	entries, _ := os.ReadDir(outDir)
	if len(entries) != 0 {
		t.Fatalf("untruncated call left %d files", len(entries))
	}

	// Truncated: head + tail both present, full file has all 3000 lines.
	cmd := "i=1; while [ $i -le 3000 ]; do echo line-$i; i=$((i+1)); done"
	longRes, err := RunShell(t.Context(), cfg, bashArgs(t, cmd, nil), dir, nil, nil, time.Now)
	if err != nil || longRes.IsError {
		t.Fatalf("long = %v %+v", err, longRes)
	}
	body := message.ContentsText(longRes.Content)
	if !strings.Contains(body, "line-1\n") || !strings.HasSuffix(body, "line-3000") {
		t.Fatalf("head/tail missing: head=%q tail=%q", body[:60], body[len(body)-40:])
	}
	marker := FindTruncationMarker(body)
	if marker == "" {
		t.Fatalf("no truncation marker in %q", body[len(body)-200:])
	}
	path := markerPathOf(marker)
	if path == "" {
		t.Fatalf("marker has no path: %q", marker)
	}
	defer os.Remove(path)
	saved, err := os.ReadFile(path)
	if err != nil {
		t.Fatalf("saved file unreadable: %v", err)
	}
	savedLines := strings.Split(strings.TrimSpace(string(saved)), "\n")
	if len(savedLines) != 3000 || savedLines[0] != "line-1" || savedLines[2999] != "line-3000" {
		t.Fatalf("saved lines = %d first=%q last=%q", len(savedLines), savedLines[0], savedLines[len(savedLines)-1])
	}
}

// T11: background job does not hold the call open (returns immediately at
// shell exit).
func TestPluginShellT11BackgroundDoesNotHoldCall(t *testing.T) {
	requireBash(t)
	outDir := t.TempDir()
	workDir := t.TempDir()
	t0 := time.Now()
	result, err := RunShell(
		t.Context(),
		ShellConfig{DefaultTimeoutSeconds: 30, OutputDir: outDir},
		bashArgs(t, "sleep 1.5 & echo started", nil),
		workDir,
		nil, nil, time.Now,
	)
	elapsed := time.Since(t0)
	if err != nil || result.IsError {
		t.Fatalf("result = %v %+v", err, result)
	}
	if !strings.Contains(message.ContentsText(result.Content), "started") {
		t.Fatalf("content = %q", message.ContentsText(result.Content))
	}
	if elapsed >= 1400*time.Millisecond {
		t.Fatalf("call was held by background job: %v", elapsed)
	}
	// On Windows the background sleep briefly holds output-N.log open
	// (best-effort delete-pending); wait briefly so TempDir cleanup succeeds.
	if runtime.GOOS == "windows" {
		time.Sleep(1700 * time.Millisecond)
	}
}

// T12: background process continues writing to the same output file after the
// call returns (no SIGPIPE).
func TestPluginShellT12BackgroundKeepsWritingSameFile(t *testing.T) {
	requireBash(t)
	dir := t.TempDir()
	outDir := t.TempDir()
	command := "i=0; while [ $i -le 3000 ]; do echo fill-$i; i=$((i+1)); done; (sleep 1; echo bg-line; echo survived > marker.txt) & echo started"
	result, err := RunShell(
		t.Context(),
		ShellConfig{DefaultTimeoutSeconds: 30, OutputDir: outDir},
		bashArgs(t, command, nil),
		dir,
		nil, nil, time.Now,
	)
	if err != nil || result.IsError {
		t.Fatalf("result = %v %+v", err, result)
	}
	text := message.ContentsText(result.Content)
	if !strings.Contains(text, "started") || strings.Contains(text, "bg-line") {
		t.Fatalf("at return: %q", text[:minInt(len(text), 120)])
	}
	marker := FindTruncationMarker(text)
	path := markerPathOf(marker)
	if path == "" {
		t.Fatalf("no retained path in marker %q", marker)
	}
	defer os.Remove(path)

	time.Sleep(2500 * time.Millisecond)
	saved, err := os.ReadFile(path)
	if err != nil {
		t.Fatalf("output file unreadable: %v", err)
	}
	if !strings.Contains(string(saved), "started") || !strings.Contains(string(saved), "bg-line") {
		t.Fatalf("bg-line missing from saved file")
	}
	if _, err := os.Stat(filepath.Join(dir, "marker.txt")); err != nil {
		t.Fatalf("marker.txt not created by surviving background job: %v", err)
	}
}

// T13 + F3: timeout stops what the platform says (Windows whole tree, Unix
// foreground only); partial output is kept both in result and on disk.
func TestPluginShellT13TimeoutStopsAndRetainsPartial(t *testing.T) {
	requireBash(t)
	dir := t.TempDir()
	outDir := t.TempDir()

	// Partial output + timeout retains the output file (F3).
	partial, err := RunShell(
		t.Context(),
		ShellConfig{DefaultTimeoutSeconds: 30, OutputDir: outDir},
		bashArgs(t, "printf began; sleep 10", floatPtr(1)),
		dir, nil, nil, time.Now,
	)
	if err != nil || !partial.IsError {
		t.Fatalf("partial = %v %+v", err, partial)
	}
	pText := message.ContentsText(partial.Content)
	if !strings.Contains(pText, "began") || !strings.Contains(pText, "timed out") {
		t.Fatalf("partial = %q", pText)
	}
	entries, _ := os.ReadDir(outDir)
	if len(entries) != 1 {
		t.Fatalf("timeout with output must retain file, got %d", len(entries))
	}

	// Silent background job on timeout: Windows kills the whole tree; Unix
	// leaves background alive.
	bgDir := t.TempDir()
	bgRes, err := RunShell(
		t.Context(),
		ShellConfig{DefaultTimeoutSeconds: 30, OutputDir: t.TempDir()},
		bashArgs(t, "(sleep 2; echo alive > m2.txt) > /dev/null 2>&1 & sleep 30", floatPtr(1)),
		bgDir, nil, nil, time.Now,
	)
	if err != nil || !bgRes.IsError {
		t.Fatalf("bg = %v %+v", err, bgRes)
	}
	bgText := message.ContentsText(bgRes.Content)
	time.Sleep(2500 * time.Millisecond)
	_, statErr := os.Stat(filepath.Join(bgDir, "m2.txt"))
	if runtime.GOOS == "windows" {
		if !strings.Contains(bgText, "including background jobs, were stopped") {
			t.Fatalf("Windows bg copy = %q", bgText)
		}
		if statErr == nil {
			t.Fatal("Windows timeout should kill background jobs too")
		}
	} else {
		if !strings.Contains(bgText, "left running") {
			t.Fatalf("Unix bg copy = %q", bgText)
		}
		if statErr != nil {
			t.Fatalf("Unix background job should have survived and written m2.txt: %v", statErr)
		}
	}
}

// T17: plugin definitions carry the configured default timeout; 0 disables
// honestly (never "time out after 0s").
func TestPluginDefinitionsT17(t *testing.T) {
	custom := (&Plugin{Config: ShellConfig{DefaultTimeoutSeconds: 600}}).Definitions()
	if len(custom) != 4 || custom[0].Name != "bash" {
		t.Fatalf("defs = %+v", custom)
	}
	if !strings.Contains(custom[0].Description, "600") || !strings.Contains(custom[0].Parameters, "600") {
		t.Fatalf("custom bash = %+v", custom[0])
	}
	def := (&Plugin{}).Definitions()
	if !strings.Contains(def[0].Description, "300") || !strings.Contains(def[0].Parameters, "300") {
		t.Fatalf("default bash = %+v", def[0])
	}
	disabled := (&Plugin{Config: ShellConfig{DefaultTimeoutSeconds: 0, DefaultTimeoutSet: true}}).Definitions()
	if !strings.Contains(disabled[0].Description, "no default timeout") ||
		strings.Contains(disabled[0].Description, "time out after 0s") {
		t.Fatalf("disabled bash desc = %q", disabled[0].Description)
	}
	if !strings.Contains(disabled[0].Parameters, "no default limit") ||
		strings.Contains(disabled[0].Parameters, "(default 0") {
		t.Fatalf("disabled bash schema = %q", disabled[0].Parameters)
	}
	if strings.Contains(def[0].Description, "no default timeout") ||
		strings.Contains(def[0].Parameters, "no default limit") {
		t.Fatalf("default bash must not use disabled wording: %+v", def[0])
	}
}

func minInt(a, b int) int {
	if a < b {
		return a
	}
	return b
}
