// Plugin bash execution — the P1+P2 face (MoonBit norms): a default timeout
// (300s, 0 disables, 24h cap; the setting falls back on illegal values), a
// per-call timeout that fails loudly when illegal, output streamed straight
// to one file (the call returns when the shell exits — a background holder
// of the file cannot pin it, and nobody dies of SIGPIPE), ToolProgress tail
// reads every 100ms, the 8MB retention cap, and the per-platform honest
// timeout copy.
package oppi

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"time"

	"github.com/zt8989/pi-moon/go/internal/message"
	"github.com/zt8989/pi-moon/go/internal/sys"
)

// Defaults (MoonBit P1 / P2 single sources).
const (
	DefaultTimeoutSeconds = 300
	MaxTimeoutSeconds     = 24 * 3600
	// MaxStreamBytes is the retention cap: bytes of combined output kept in
	// memory; the full stream keeps flowing into the output file.
	MaxStreamBytes = 8 * 1024 * 1024
	// ProgressSnapshotBytes caps the tail a progress snapshot carries.
	ProgressSnapshotBytes = 200 * 1024
	// ProgressInterval is the ToolProgress throttle.
	ProgressInterval = 100 * time.Millisecond
	// KillGrace is P1's Unix SIGINT → SIGKILL wait (oppi KILL_GRACE_MS).
	KillGrace = 2 * time.Second
	// outputDirPrefix names the per-process output directory.
	outputDirPrefix = "pi-moon-bash"
)

// ShellConfig is the plugin's configuration (settings
// shell.defaultTimeoutSeconds face).
type ShellConfig struct {
	// DefaultTimeoutSeconds: 300 by default (zero value when DefaultTimeoutSet
	// is false); 0 with DefaultTimeoutSet=true explicitly disables; positive
	// overrides; negative falls back to 300 with a diagnostic.
	DefaultTimeoutSeconds int
	// DefaultTimeoutSet distinguishes an explicit 0 (disabled) from the Go
	// zero value (use the 300s default).
	DefaultTimeoutSet bool
	// SlowNoticeSeconds is the "[took Ns]" threshold (tests inject smaller).
	SlowNoticeSeconds int
	// ShellPath is an explicit bash path (settings shell.path).
	ShellPath string
	// ShellOverride bypasses GetShellConfig when non-nil (used by tests such as
	// WSL stdin-transport Scenario 12).
	ShellOverride *sys.ShellConfig
	// Env is the shell environment; nil = sys.ShellEnv.
	Env func() []string
	// OutputDir overrides the temp directory (tests).
	OutputDir string
}

// EffectiveTimeout resolves the configured default timeout: explicit 0 stays
// 0 (disabled); unset zero value defaults to 300; negative falls back to 300
// and returns a diagnostic (P1's 回落并记诊断).
func (c ShellConfig) EffectiveTimeout() (int, string) {
	if c.DefaultTimeoutSeconds == 0 && !c.DefaultTimeoutSet {
		return DefaultTimeoutSeconds, ""
	}
	return resolveDefaultTimeout(c.DefaultTimeoutSeconds)
}

// RunResult is the plugin shell's outcome (the face the route runner folds
// into a kernel ToolOutcome).
type RunResult struct {
	Content    []message.Content
	IsError    bool
	Diagnostic string // settings fallback note, when the configured default was illegal
	// FullOutputPath is set on the timeout face: the file kept for the
	// background writers (F3).
	FullOutputPath string
}

// resolveDefaultTimeout folds the configured value: 0 stays 0 (explicitly
// off); negative falls back to the default and says so (P1's 回落并记诊断).
func resolveDefaultTimeout(configured int) (int, string) {
	if configured == 0 {
		return 0, ""
	}
	if configured < 0 {
		return DefaultTimeoutSeconds, "settings shell.defaultTimeoutSeconds was " +
			itoa(configured) + "; fell back to " + itoa(DefaultTimeoutSeconds) + "s"
	}
	return configured, ""
}

// validateCallTimeout is the per-call face (MoonBit validate_timeout_seconds):
// the caller gave an argument, so an illegal value fails loudly instead of
// silently shrinking to the default.
func validateCallTimeout(seconds float64) (time.Duration, error) {
	if seconds <= 0 {
		return 0, errors.New("Invalid timeout: must be a positive number of seconds")
	}
	milliseconds := int64(seconds * 1000)
	if milliseconds <= 0 {
		return 0, errors.New("Invalid timeout: too small")
	}
	return time.Duration(milliseconds) * time.Millisecond, nil
}

// capCallTimeout is P1's 24h ceiling.
func capCallTimeout(duration time.Duration) time.Duration {
	if duration > time.Duration(MaxTimeoutSeconds)*time.Second {
		return time.Duration(MaxTimeoutSeconds) * time.Second
	}
	return duration
}

// timeoutNotice is MoonBit timeout_notice: what stopped, per platform, and
// the two ways out.
func timeoutNotice(effectiveSeconds int, timeoutSource string) string {
	window := "The shell and its foreground child were stopped; background jobs started with & are left running and keep writing to the output file. " +
		"If the command needs longer, pass a larger \"timeout\" (seconds) or run it in the background and poll the output file."
	if isWindowsHost() {
		window = "The shell and every process it started, including background jobs, were stopped. " +
			"If the command needs longer, pass a larger \"timeout\" (seconds) or start the program detached from the shell so it outlives the call."
	}
	return "Command timed out after " + itoa(effectiveSeconds) + " seconds (" + timeoutSource + "). " + window
}

func isWindowsHost() bool {
	return filepath.Separator == '\\'
}

// RunShell runs one bash command the P1+P2 way. args carries the parsed
// `command` and optional `timeout`; shouldAbort is polled before spawn and
// while waiting; progress receives the 100ms tail snapshots.
func RunShell(
	ctx context.Context,
	cfg ShellConfig,
	args map[string]any,
	cwd string,
	shouldAbort func() bool,
	progress func([]message.Content),
	now func() time.Time,
) (RunResult, error) {
	if now == nil {
		now = time.Now
	}
	if shouldAbort == nil {
		shouldAbort = func() bool { return false }
	}
	command, _ := args["command"].(string)

	// Timeout resolution: a legal call timeout wins; then the configured
	// default (0 = off); nothing means no timeout.
	timeoutSource := "the default; pass \"timeout\" to override"
	var timeoutDuration time.Duration
	configured, diagnostic := cfg.EffectiveTimeout()
	if configured > 0 {
		timeoutDuration = time.Duration(configured) * time.Second
	}
	if raw, present := args["timeout"]; present {
		seconds, ok := toNumberValue(raw)
		if !ok {
			return RunResult{}, errors.New("Invalid timeout: must be a positive number of seconds")
		}
		duration, err := validateCallTimeout(seconds)
		if err != nil {
			return RunResult{}, err
		}
		timeoutDuration = capCallTimeout(duration)
		timeoutSource = "as requested"
	}

	started := now()

	dir, err := outputDir(cfg.OutputDir)
	if err != nil {
		return RunResult{}, fmt.Errorf("Failed to create shell output dir: %s", err.Error())
	}
	outputPath := filepath.Join(dir, "output-"+itoa(nextOutputSeq())+".log")
	// The file must exist before the child spawns: the redirection face only
	// opens it, the convention "it is there" is ours to keep. Both stdout and
	// stderr point at this file; the parent closes its handle as soon as the
	// child starts so Windows delete-pending / unlink works cleanly afterwards.
	file, err := os.OpenFile(outputPath, os.O_RDWR|os.O_CREATE|os.O_EXCL, 0o600)
	if err != nil {
		return RunResult{}, fmt.Errorf("Failed to create output file: %s", err.Error())
	}
	closeFile := func() {
		if file != nil {
			_ = file.Close()
			file = nil
		}
	}
	defer closeFile()
	// Track whether we own the parent dir (auto-created per-run temp dir):
	// if so, remove the empty dir alongside the file; if caller passed
	// OutputDir, leave the dir intact.
	cleanupPath := func() {
		_ = os.Remove(outputPath)
		if cfg.OutputDir == "" {
			_ = os.Remove(dir)
		}
	}

	// The pre-spawn abort check: a stop pressed in the gap between tools must
	// not spawn a half-run process (MoonBit execute_shell).
	if shouldAbort() {
		closeFile()
		cleanupPath()
		return RunResult{
			Content: []message.Content{message.TextContent("用户中断，未执行")},
			IsError: true,
		}, nil
	}

	var shellCfg sys.ShellConfig
	var shellErr error
	if cfg.ShellOverride != nil {
		shellCfg = *cfg.ShellOverride
	} else {
		shellCfg, shellErr = sys.GetShellConfig(cfg.ShellPath)
	}
	if shellErr != nil {
		closeFile()
		cleanupPath()
		return RunResult{}, fmt.Errorf("Failed to resolve bash: %s", shellErr.Error())
	}

	env := cfg.Env
	if env == nil {
		env = sys.ShellEnv
	}

	emitter := &progressEmitter{emit: progress}
	spawned, spawnErr := sys.Spawn(ctx, shellCfg, command, cwd, env(), sys.FileTarget{File: file})
	if spawnErr != nil {
		closeFile()
		cleanupPath()
		return RunResult{}, fmt.Errorf("Failed to run bash: %s", spawnErr.Error())
	}
	// The child holds its own inherited handle; drop the parent's copy now.
	closeFile()

	// The watcher loop reads file increments every 100ms into the retention
	// buffer (capped at MaxStreamBytes) and emits ToolProgress tail snapshots
	// whenever new bytes arrived (MoonBit P2 polling face).
	stopWatcher := make(chan struct{})
	watcherDone := make(chan struct{})
	exitSize := make(chan int64, 1)
	go func() {
		defer close(watcherDone)
		reader, openErr := os.Open(outputPath)
		var offset int64
		if openErr == nil {
			defer reader.Close()
		}
		readMore := func(bounded bool) {
			if openErr != nil {
				return
			}
			var limit int64 = -1
			if bounded {
				if info, statErr := reader.Stat(); statErr == nil {
					limit = info.Size()
				}
			}
			buf := make([]byte, 32*1024)
			for rounds := 0; rounds < 64; rounds++ {
				if limit >= 0 && offset >= limit {
					break
				}
				toRead := len(buf)
				if limit >= 0 && int64(toRead) > limit-offset {
					toRead = int(limit - offset)
				}
				if toRead <= 0 {
					break
				}
				n, readErr := reader.ReadAt(buf[:toRead], offset)
				if n > 0 {
					offset += int64(n)
					emitter.append(buf[:n])
				}
				if readErr != nil || n == 0 {
					break
				}
			}
		}
		ticker := time.NewTicker(ProgressInterval)
		defer ticker.Stop()
		for {
			select {
			case <-stopWatcher:
				// Bounded drain: read only what existed at exit (background
				// writers may keep appending after the call returns).
				readMore(true)
				exitSize <- offset
				return
			case <-ticker.C:
				if ctx.Err() != nil {
					continue
				}
				readMore(false)
				emitter.maybeEmit()
			}
		}
	}()

	exited := func() bool { return spawned.Exited() }
	waitDone := make(chan error, 1)
	go func() { waitDone <- spawned.WaitRaw() }()

	var waitErr error
	timedOutHere, abortedHere := false, false
	waitCtx := ctx
	if timeoutDuration > 0 {
		var cancel context.CancelFunc
		waitCtx, cancel = context.WithTimeout(ctx, timeoutDuration)
		defer cancel()
	}
	select {
	case waitErr = <-waitDone:
	case <-waitCtx.Done():
		if timeoutDuration > 0 && waitCtx.Err() == context.DeadlineExceeded {
			timedOutHere = true
		} else {
			abortedHere = true
		}
		if timedOutHere && !isWindowsHost() {
			// P1's Unix face: SIGINT the group, grace, SIGKILL what is left
			// that is not ignoring SIGINT — background jobs survive.
			spawned.StopForeground(KillGrace, exited)
		} else {
			// Windows timeouts and user aborts stop the whole tree.
			spawned.KillTree()
		}
		waitErr = <-waitDone
	}
	spawned.WaitReap()
	close(stopWatcher)
	bytesAtExit := <-exitSize
	<-watcherDone

	// Drain any final bytes up to exitSize (also covers fast commands that
	// exited before the first 100ms tick).
	collected := emitter.takeCollected()
	if int64(len(collected)) < bytesAtExit {
		collected = readRangeOfFile(outputPath, bytesAtExit)
	}
	// Emit final progress snapshot if new bytes arrived since last tick.
	emitter.setCollected(collected)
	emitter.maybeEmit()
	spawned.Teardown()
	spawned.CloseJob()

	// W4: collapse carriage-return progress bars before truncation so the
	// model sees what a terminal would show.
	combined := CollapseCarriageReturns(sys.DecodeLossy(collected))
	elapsed := now().Sub(started)
	elapsedDisplay := elapsedDisplaySeconds(elapsed)

	tookNote := ""
	if elapsedDisplay >= cfg.slowNoticeOrDefault() {
		tookNote = "[took " + itoa(elapsedDisplay) + "s]"
	}

	result := RunResult{Diagnostic: diagnostic}
	switch {
	case timedOutHere:
		effectiveSeconds := int(timeoutDuration.Seconds())
		if timeoutDuration.Milliseconds()%1000 != 0 || timeoutDuration < time.Second {
			effectiveSeconds = elapsedDisplaySeconds(timeoutDuration)
		}
		status := timeoutNotice(effectiveSeconds, timeoutSource)
		if tookNote != "" {
			status = appendText(status, tookNote)
		}
		// F3: a timeout with any output keeps the file (the Unix copy
		// promises background jobs still write to it); an empty one deletes.
		if combined == "" {
			cleanupPath()
			result.Content = []message.Content{message.TextContent(status)}
		} else {
			truncated := TruncateMiddle(combined, DefaultMaxLines, DefaultMaxBytes, outputPath, retentionNote(collected))
			result.Content = []message.Content{message.TextContent(appendText(truncated.Content, status))}
			result.FullOutputPath = outputPath
		}
		result.IsError = true
	case abortedHere:
		if combined == "" {
			cleanupPath()
			result.Content = []message.Content{message.TextContent(appendText("(no output)", "用户中断（进程已终止）"))}
		} else {
			truncated := TruncateMiddle(combined, DefaultMaxLines, DefaultMaxBytes, outputPath, retentionNote(collected))
			// The user's stop keeps the partial output only when the marker
			// face says something was omitted (MoonBit's cancelled face).
			if !truncated.Truncated {
				cleanupPath()
			}
			result.Content = []message.Content{message.TextContent(appendText(truncated.Content, "用户中断（进程已终止）"))}
		}
		result.IsError = true
	default:
		exitCode := sysExitCode(waitErr)
		truncated := TruncateMiddle(combined, DefaultMaxLines, DefaultMaxBytes, outputPath, retentionNote(collected))
		// Retention rule: truncated keeps the file (the marker names it);
		// clean output deletes it best effort (Unix unlink / Windows
		// delete-pending; a failure just leaves the file behind).
		if !truncated.Truncated {
			cleanupPath()
		}
		// When a background descendant still holds outputPath open on Windows,
		// the OS defers deletion until the process exits (same as MoonBit's
		// best-effort remove_file).
		body := truncated.Content
		if body == "" {
			body = "(no output)"
		}
		if tookNote != "" {
			body = appendText(body, tookNote)
		}
		if exitCode == 0 {
			result.Content = []message.Content{message.TextContent(body)}
		} else {
			result.Content = []message.Content{message.TextContent(appendText(body, "Command exited with code "+itoa(exitCode)))}
			result.IsError = true
		}
	}
	return result, nil
}

func (c ShellConfig) slowNoticeOrDefault() int {
	if c.SlowNoticeSeconds <= 0 {
		return 30
	}
	return c.SlowNoticeSeconds
}

// elapsedDisplaySeconds ceil-rounds to whole seconds (MoonBit
// (elapsed_ms + 999) / 1000).
func elapsedDisplaySeconds(elapsed time.Duration) int {
	ms := elapsed.Milliseconds()
	if ms <= 0 {
		return 0
	}
	return int((ms + 999) / 1000)
}

// outputDir resolves the directory run files live in. When OutputDir is not
// overridden it creates one temp dir per run and removeQuiet cleans up both
// the file and the empty dir once the command finishes (so no empty dirs
// accumulate in %TEMP% while keeping tests isolated).
func outputDir(override string) (string, error) {
	if override != "" {
		if err := os.MkdirAll(override, 0o755); err != nil {
			return "", err
		}
		return override, nil
	}
	return os.MkdirTemp("", outputDirPrefix)
}

var (
	outputSeqMu    sync.Mutex
	outputSeqValue int
)

func nextOutputSeq() int {
	outputSeqMu.Lock()
	defer outputSeqMu.Unlock()
	outputSeqValue++
	return outputSeqValue
}

// progressEmitter accumulates the retention copy and emits the tail
// snapshots (P2's ToolProgress face).
type progressEmitter struct {
	mu          sync.Mutex
	collected   []byte
	lastSentLen int
	emit        func([]message.Content)
}

func (p *progressEmitter) append(data []byte) {
	p.mu.Lock()
	defer p.mu.Unlock()
	if len(p.collected) < MaxStreamBytes {
		p.collected = append(p.collected, data...)
	}
}

func (p *progressEmitter) maybeEmit() {
	p.mu.Lock()
	if len(p.collected) <= p.lastSentLen {
		p.mu.Unlock()
		return
	}
	p.lastSentLen = len(p.collected)
	text := p.snapshotTextLocked()
	p.mu.Unlock()
	if p.emit != nil && text != "" {
		p.emit([]message.Content{message.TextContent(text)})
	}
}

func (p *progressEmitter) snapshotTextLocked() string {
	start := 0
	if len(p.collected) > ProgressSnapshotBytes {
		start = len(p.collected) - ProgressSnapshotBytes
	}
	return TailTruncate(string(p.collected[start:]), DefaultMaxLines, DefaultMaxBytes).Content
}

func (p *progressEmitter) setCollected(data []byte) {
	p.mu.Lock()
	defer p.mu.Unlock()
	if len(data) > MaxStreamBytes {
		data = data[:MaxStreamBytes]
	}
	p.collected = append(p.collected[:0], data...)
}

func (p *progressEmitter) takeCollected() []byte {
	p.mu.Lock()
	defer p.mu.Unlock()
	out := make([]byte, len(p.collected))
	copy(out, p.collected)
	return out
}

// readRangeOfFile reads the first maxBytes of path (used for fast commands
// that finished before the first 100ms watcher tick).
func readRangeOfFile(path string, maxBytes int64) []byte {
	f, err := os.Open(path)
	if err != nil {
		return nil
	}
	defer f.Close()
	if maxBytes > MaxStreamBytes {
		maxBytes = MaxStreamBytes
	}
	data, err := io.ReadAll(io.LimitReader(f, maxBytes))
	if err != nil {
		return nil
	}
	return data
}

// toNumberValue accepts numbers and numeric strings (the JSON face).
func toNumberValue(value any) (float64, bool) {
	switch v := value.(type) {
	case float64:
		return v, true
	case int:
		return float64(v), true
	case int64:
		return float64(v), true
	case string:
		var number float64
		if err := json.Unmarshal([]byte(strings.TrimSpace(v)), &number); err == nil {
			return number, true
		}
	}
	return 0, false
}

// retentionNote is MoonBit retention_note_of: when the retention cap was
// hit, the shown "tail" ends at the cap — the marker says so.
func retentionNote(collected []byte) string {
	if len(collected) >= MaxStreamBytes {
		return "; note: output exceeded the 8MB retention limit, the tail shown ends at byte " + itoa(MaxStreamBytes)
	}
	return ""
}

func removeQuiet(path string) {
	_ = os.Remove(path)
}

func appendText(text, status string) string {
	if text == "" {
		return status
	}
	return text + "\n\n" + status
}

// sysExitCode maps a wait error onto the shell convention face (a
// signal-killed shell never looks successful).
func sysExitCode(err error) int {
	if err == nil {
		return 0
	}
	var exitErr *exec.ExitError
	if errors.As(err, &exitErr) {
		if code := exitErr.ExitCode(); code >= 0 {
			return code
		}
		return 1
	}
	return 1
}
