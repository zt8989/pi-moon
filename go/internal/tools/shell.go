// bash / powershell — the pi shell face: no default timeout (an explicit
// timeout validates first), output streams through the rolling accumulator
// with a spill file, the result is tail-truncated (last 2000 lines / 50KB)
// with the full output saved to a temp file, exit codes and timeouts are
// appended status lines, and streaming updates ride out at 100ms.
package tools

import (
	"context"
	"fmt"
	"path/filepath"
	"strings"
	"sync"
	"time"

	"github.com/zt8989/pi-moon/go/internal/message"
	"github.com/zt8989/pi-moon/go/internal/sys"
)

// bashUpdateThrottle is pi BASH_UPDATE_THROTTLE_MS.
const bashUpdateThrottle = 100 * time.Millisecond

// waitIdleGrace is pi EXIT_STDIO_GRACE_MS: after the shell exits, in-flight
// pipe output gets a short quiet window before the streams tear down, so a
// background holder cannot pin the call nor truncate a writing tail.
const waitIdleGrace = 100 * time.Millisecond

const (
	// maxTimeoutSecondsText is pi MAX_TIMEOUT_MS / 1000 (2_147_483.647).
	maxTimeoutSecondsText    = "2147483.647"
	maxTimeoutMs             = 2_147_483_647
	structuredOutputMaxBytes = 1024 * 1024
)

// ShellToolDetails carries the shell result's details face.
type ShellToolDetails struct {
	Truncation      *TruncationResult
	FullOutputPath  string
	FullOutputError string
	ExitCode        int
	WallTimeSeconds float64
}

func executeShell(ctx context.Context, cwd string, kind string, args map[string]any, opts Options) (Result, error) {
	command, _ := argString(args, "command")

	// The optional timeout: undefined = no timeout (pi's face — the model
	// decides); invalid values fail loudly before anything spawns.
	var timeoutMs int64 = -1
	var timeoutSecArg float64
	if raw, present := args["timeout"]; present {
		seconds, ok := toNumber(raw)
		if !ok {
			return Result{}, errText("Invalid timeout: must be a finite number of seconds")
		}
		if seconds <= 0 {
			return Result{}, errText("Invalid timeout: must be a finite number of seconds")
		}
		ms := seconds * 1000
		if ms > maxTimeoutMs {
			return Result{}, errText("Invalid timeout: maximum is " + maxTimeoutSecondsText + " seconds")
		}
		timeoutMs = int64(ms)
		timeoutSecArg = seconds
	}

	var cfg sys.ShellConfig
	var err error
	if kind == "bash" {
		if opts.ShellOverride != nil {
			cfg = *opts.ShellOverride
		} else {
			cfg, err = sys.GetShellConfig(opts.ShellPath)
		}
	} else {
		cfg, err = sys.GetPowerShellConfig()
		if err == nil {
			// pi's PowerShell padding: UTF-8 output encoding, and (Windows
			// PowerShell 5.1 only) the NativeCommandError exit fix.
			command = PowerShellCommand(command, filepath.Base(cfg.Shell))
		}
	}
	if err != nil {
		return Result{}, err
	}
	if !sys.Exists(cwd) {
		return Result{}, errText("Working directory does not exist: " + cwd + "\nCannot execute " + kind + " commands.")
	}

	startedAt := nowOf(opts)
	accumulator := NewOutputAccumulator(OutputAccumulatorOptions{TempFilePrefix: "pi-" + kind})

	// Streaming updates: throttled snapshots while the process runs.
	var updateMu sync.Mutex
	var lastUpdateAt time.Time
	progress := func() {
		if opts.OnProgress == nil {
			return
		}
		updateMu.Lock()
		if time.Since(lastUpdateAt) < bashUpdateThrottle {
			updateMu.Unlock()
			return
		}
		lastUpdateAt = time.Now()
		updateMu.Unlock()
		snapshot := accumulator.Snapshot(true)
		blocks := []message.Content{message.TextContent(snapshot.Content)}
		opts.OnProgress(blocks)
	}

	onChunk := func(data []byte) {
		accumulator.Append(data)
		progress()
	}

	env := envOf(opts)
	var timeoutDuration time.Duration
	if timeoutMs >= 0 {
		timeoutDuration = time.Duration(timeoutMs) * time.Millisecond
	}
	exitCode, timedOut, aborted, spawnErr := sys.StreamRun(ctx, cfg, command, cwd, env, onChunk, timeoutDuration, waitIdleGrace)
	accumulator.Finish()
	accumulator.CloseTempFile()

	snapshot := accumulator.Snapshot(true)
	text := snapshot.Content
	result := Result{}

	appendStatus := func(text, status string) string {
		if text == "" {
			return status
		}
		return text + "\n\n" + status
	}

	if aborted {
		return Result{
			Content: []message.Content{message.TextContent(appendStatus(text, "Command aborted"))},
			IsError: true,
		}, nil
	}
	if timedOut {
		return Result{
			Content: []message.Content{message.TextContent(appendStatus(text, "Command timed out after "+formatSecondsArg(timeoutSecArg)+" seconds"))},
			IsError: true,
		}, nil
	}
	if spawnErr != nil && exitCode < 0 {
		// Spawn itself failed (shell missing, cwd lost): no output face.
		return Result{}, spawnErr
	}

	wallTime := nowOf(opts).Sub(startedAt).Seconds()
	wallTimeSeconds := float64(int(wallTime*10+0.5)) / 10

	if snapshot.Truncation.Truncated {
		result.Truncation = &snapshot.Truncation
		if snapshot.FullOutput != nil {
			if snapshot.FullOutput.Saved {
				result.FullOutputPath = snapshot.FullOutput.Path
			} else {
				result.FullOutputError = snapshot.FullOutput.Error
			}
		}
		text = formatTruncatedShellOutput(text, snapshot, accumulator.LastLineBytes())
	}
	if text == "" {
		text = "(no output)"
	}

	result.ExitCode = exitCode
	result.WallTimeSeconds = wallTimeSeconds

	if exitCode != 0 {
		result.Content = []message.Content{message.TextContent(appendStatus(text, "Command exited with code "+itoa(exitCode)))}
		result.IsError = true
		return result, nil
	}
	result.Content = []message.Content{message.TextContent(text)}
	return result, nil
}

// formatTruncatedShellOutput adds pi's truncation marker: which lines
// survived, and where the full output lives.
func formatTruncatedShellOutput(text string, snapshot OutputSnapshot, lastLineBytes int) string {
	truncation := snapshot.Truncation
	var fullOutput string
	switch {
	case snapshot.FullOutput == nil:
		fullOutput = "Full output could not be saved"
	case !snapshot.FullOutput.Saved:
		fullOutput = "Could not save the full output: " + snapshot.FullOutput.Error
	default:
		fullOutput = "Full output: " + snapshot.FullOutput.Path
	}
	startLine := truncation.TotalLines - truncation.OutputLines + 1
	endLine := truncation.TotalLines
	if truncation.LastLinePartial {
		lastLineSize := FormatSize(lastLineBytes)
		return text + "\n\n[Showing last " + FormatSize(truncation.OutputBytes) + " of line " +
			itoa(startLine) + " (line is " + lastLineSize + "). " + fullOutput + "]"
	}
	if truncation.TruncatedBy == "lines" {
		return text + "\n\n[Showing lines " + itoa(startLine) + "-" + itoa(endLine) + " of " +
			itoa(truncation.TotalLines) + ". " + fullOutput + "]"
	}
	return text + "\n\n[Showing lines " + itoa(startLine) + "-" + itoa(endLine) + " of " +
		itoa(truncation.TotalLines) + " (" + FormatSize(DefaultMaxBytes) + " limit). " + fullOutput + "]"
}

// PowerShellCommand composes pi's PowerShell command prefix: UTF-8 output
// encoding, and (Windows PowerShell 5.1 only) the NativeCommandError exit
// fix; a trailing backtick would continue the user's last line into the
// suffix, so such commands stay unchanged.
func PowerShellCommand(command string, shellBase string) string {
	const utf8OutputPrefix = "try { [Console]::OutputEncoding=[System.Text.Encoding]::UTF8 } catch {}\n"
	const windowsPowerShellExitSuffix = "\n;\nif ($?) { exit 0 }\nif (($LASTEXITCODE -eq 0) -and (\"$($Error[0].FullyQualifiedErrorId)\" -like \"NativeCommandError*\")) { exit 0 }\nexit 1"
	padded := utf8OutputPrefix + command
	if strings.EqualFold(shellBase, "powershell.exe") && !strings.HasSuffix(command, "`") {
		padded += windowsPowerShellExitSuffix
	}
	return padded
}

// formatSecondsArg formats timeout seconds matching JS template string
// interpolation (`${timeout}`: whole numbers without decimal, fractional
// numbers with minimal decimals, e.g. 5 -> "5", 5.5 -> "5.5").
func formatSecondsArg(seconds float64) string {
	if seconds == float64(int64(seconds)) {
		return itoa(int(seconds))
	}
	return strings.TrimRight(strings.TrimRight(fmt.Sprintf("%.6f", seconds), "0"), ".")
}
