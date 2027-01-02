// Process execution for the tool layer: shell resolution (pi getShellConfig /
// getPowerShellConfig semantics), spawns into process groups on Unix and job
// objects on Windows, tree kills, and the two output faces — merged pipes
// (pi default state) and a single file (oppi plugin state, P2).
package sys

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"
)

// ShellConfig is one resolved shell invocation (pi utils/shell.ts).
type ShellConfig struct {
	Shell string
	Args  []string
	// CommandTransport carries the command: "argv" appends it to Args,
	// "stdin" writes it to the shell's stdin, "env" sets it in the
	// PI_BASH_COMMAND environment variable (Cygwin/MSYS argv truncation
	// workaround, pi #12340).
	CommandTransport string
}

// ShellCommandEnvVar carries the command when CommandTransport == "env".
const ShellCommandEnvVar = "PI_BASH_COMMAND"

const windowsEnvCommandRunner = `: "${` + ShellCommandEnvVar + `?pi: the command was not passed in ` + ShellCommandEnvVar + `}"; eval -- "unset ` + ShellCommandEnvVar + `; $` + ShellCommandEnvVar + `"`

// Session env variables a nested session must not inherit from its parent.
var sessionEnvKeys = []string{
	"PI_SESSION_ID", "PI_SESSION_FILE", "PI_PROVIDER", "PI_MODEL", "PI_REASONING_LEVEL",
	ShellCommandEnvVar,
}

// ShellEnv is the environment a shell runs with: the process env minus the
// parent session's PI_* variables (pi resolveSpawnContext with no session
// context). Host wiring adds its own session variables on top.
func ShellEnv() []string {
	var out []string
	for _, kv := range os.Environ() {
		key, _, _ := strings.Cut(kv, "=")
		blocked := false
		for _, banned := range sessionEnvKeys {
			if key == banned {
				blocked = true
				break
			}
		}
		if !blocked {
			out = append(out, kv)
		}
	}
	return out
}

// ExecutableOnPath finds a command on PATH ("where" / "which" semantics, pi
// findExecutableOnPath; the first existing match wins on Windows).
func ExecutableOnPath(executable string) (string, bool) {
	if isWindows() {
		out, err := captureRun(context.Background(), "", nil, "where", []string{executable}, 5*time.Second)
		if err != nil || out.exitCode != 0 {
			return "", false
		}
		for _, line := range strings.Split(strings.ReplaceAll(out.stdout, "\r\n", "\n"), "\n") {
			candidate := strings.TrimSpace(line)
			if candidate != "" && fileExists(candidate) {
				return candidate, true
			}
		}
		return "", false
	}
	out, err := captureRun(context.Background(), "", nil, "which", []string{executable}, 5*time.Second)
	if err != nil || out.exitCode != 0 {
		return "", false
	}
	first := strings.TrimSpace(strings.SplitN(out.stdout, "\n", 2)[0])
	if first == "" {
		return "", false
	}
	return first, true
}

func fileExists(path string) bool {
	if _, err := os.Stat(path); err != nil {
		return false
	}
	return true
}

// GetShellConfig resolves bash (pi getShellConfig): a custom path when given,
// then on Windows Git Bash in known locations → Git Bash of git.exe on PATH →
// bash.exe on PATH; on Unix /bin/bash → bash on PATH → sh. Windows bash paths
// get the env transport (Cygwin argv truncation), a legacy WSL launcher stdin.
func GetShellConfig(customShellPath string) (ShellConfig, error) {
	if customShellPath != "" {
		if !fileExists(customShellPath) {
			return ShellConfig{}, fmt.Errorf("Custom shell path not found: %s", customShellPath)
		}
		return bashShellConfig(customShellPath), nil
	}
	if isWindows() {
		var candidates []string
		if programFiles := os.Getenv("ProgramFiles"); programFiles != "" {
			candidates = append(candidates, filepath.Join(programFiles, "Git", "bin", "bash.exe"))
		}
		if programFilesX86 := os.Getenv("ProgramFiles(x86)"); programFilesX86 != "" {
			candidates = append(candidates, filepath.Join(programFilesX86, "Git", "bin", "bash.exe"))
		}
		for _, candidate := range candidates {
			if fileExists(candidate) {
				return bashShellConfig(candidate), nil
			}
		}
		if gitBash := findGitBashOfGitOnPath(); gitBash != "" {
			return bashShellConfig(gitBash), nil
		}
		if bashOnPath, ok := ExecutableOnPath("bash.exe"); ok {
			return bashShellConfig(bashOnPath), nil
		}
		return ShellConfig{}, errors.New(
			"No bash shell found. Options:\n" +
				"  1. Install Git for Windows: https://git-scm.com/download/win\n" +
				"  2. Add your bash to PATH (Cygwin, MSYS2, etc.)\n" +
				"  3. Set shellPath in settings.json\n\n" +
				"Searched Git Bash in:\n" +
				strings.Join(prefixed(candidates), "\n") + "\n" +
				"  the Git for Windows installation of git.exe on PATH")
	}
	if fileExists("/bin/bash") {
		return bashShellConfig("/bin/bash"), nil
	}
	if bashOnPath, ok := ExecutableOnPath("bash"); ok {
		return bashShellConfig(bashOnPath), nil
	}
	return ShellConfig{Shell: "sh", Args: []string{"-c"}}, nil
}

func prefixed(paths []string) []string {
	out := make([]string, len(paths))
	for i, p := range paths {
		out[i] = "  " + p
	}
	return out
}

// findGitBashOfGitOnPath asks git where its Windows shell lives (Git 2.47+)
// and returns the adjacent bin/bash.exe launcher (pi's strategy: the launcher
// sets up MSYSTEM, which usr/bin/bash.exe needs).
func findGitBashOfGitOnPath() string {
	git, ok := ExecutableOnPath("git.exe")
	if !ok {
		return ""
	}
	out, err := captureRun(context.Background(), "", nil, git, []string{"var", "GIT_SHELL_PATH"}, 5*time.Second)
	if err != nil || out.exitCode != 0 {
		return ""
	}
	gitShell := filepath.Clean(strings.TrimSpace(out.stdout))
	suffix := `usr\bin\sh.exe`
	if !strings.HasSuffix(strings.ToLower(gitShell), strings.ToLower(suffix)) {
		return ""
	}
	bash := filepath.Join(filepath.Dir(filepath.Dir(gitShell)), "bin", "bash.exe")
	if fileExists(bash) {
		return bash
	}
	return ""
}

// isWindowsBashPath matches Git Bash / MSYS2 / Cygwin bash.exe (the WSL Store
// launcher under WindowsApps starts WSL, which drops Windows env vars).
func isWindowsBashPath(path string) bool {
	normalized := strings.ToLower(filepath.Clean(path))
	segments := strings.Split(normalized, "\\")
	name := segments[len(segments)-1]
	if name != "bash.exe" && name != "bash" {
		return false
	}
	for _, segment := range segments {
		if segment == "windowsapps" {
			return false
		}
	}
	return true
}

// isLegacyWslBashPath matches the System32/Sysnative WSL bash launcher, which
// mangles -c quoting and must read the command from stdin (pi isLegacyWslBashPath).
func isLegacyWslBashPath(path string) bool {
	normalized := strings.ToLower(strings.ReplaceAll(filepath.Clean(path), "/", "\\"))
	if !strings.HasPrefix(normalized, "c:") {
		return false
	}
	systemRoot := os.Getenv("SystemRoot")
	if systemRoot != "" {
		root := strings.ToLower(strings.ReplaceAll(filepath.Clean(systemRoot), "/", "\\"))
		if !strings.HasPrefix(root, "c:") {
			return false
		}
		for _, directory := range []string{"System32", "Sysnative"} {
			if normalized == strings.ToLower(filepath.Join(root, directory, "bash.exe")) {
				return true
			}
		}
		return false
	}
	// Windows directory unknown: fall back to conventional launcher paths.
	return strings.HasSuffix(normalized, `\windows\system32\bash.exe`) ||
		strings.HasSuffix(normalized, `\windows\sysnative\bash.exe`)
}

func bashShellConfig(shell string) ShellConfig {
	if isWindows() && isLegacyWslBashPath(shell) {
		return ShellConfig{Shell: shell, Args: []string{"-s"}, CommandTransport: "stdin"}
	}
	if isWindows() && isWindowsBashPath(shell) {
		return ShellConfig{Shell: shell, Args: []string{"-c", windowsEnvCommandRunner}, CommandTransport: "env"}
	}
	return ShellConfig{Shell: shell, Args: []string{"-c"}}
}

// PowerShellArgs is pi POWERSHELL_ARGS.
var PowerShellArgs = []string{"-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-Command"}

// GetPowerShellConfig resolves PowerShell on Windows, preferring pwsh 7.
func GetPowerShellConfig() (ShellConfig, error) {
	if !isWindows() {
		return ShellConfig{}, errors.New("The powershell tool is only available on Windows.")
	}
	if pwsh, ok := ExecutableOnPath("pwsh.exe"); ok {
		return ShellConfig{Shell: pwsh, Args: append([]string(nil), PowerShellArgs...)}, nil
	}
	if powershell, ok := ExecutableOnPath("powershell.exe"); ok {
		return ShellConfig{Shell: powershell, Args: append([]string(nil), PowerShellArgs...)}, nil
	}
	return ShellConfig{}, errors.New(
		"No PowerShell executable found. Install PowerShell or add powershell.exe/pwsh.exe to PATH.")
}

// CapturedRun is a finished capture-style run.
type CapturedRun struct {
	Stdout   string
	Stderr   string
	ExitCode int
}

// RunCapture runs a short command with stdout/stderr captured (rg, where,
// which). A missing binary surfaces as an error.
func RunCapture(ctx context.Context, cwd string, env []string, program string, args []string, timeout time.Duration) (CapturedRun, error) {
	out, err := captureRun(ctx, cwd, env, program, args, timeout)
	if err != nil {
		return CapturedRun{}, err
	}
	return CapturedRun{Stdout: out.stdout, Stderr: out.stderr, ExitCode: out.exitCode}, nil
}

type captureResult struct {
	stdout   string
	stderr   string
	exitCode int
}

func captureRun(ctx context.Context, cwd string, env []string, program string, args []string, timeout time.Duration) (captureResult, error) {
	if timeout <= 0 {
		timeout = 10 * time.Second
	}
	ctx, cancel := context.WithTimeout(ctx, timeout)
	defer cancel()
	cmd := exec.CommandContext(ctx, program, args...)
	cmd.Dir = cwd
	if env != nil {
		cmd.Env = env
	}
	var stdout, stderr bytes.Buffer
	cmd.Stdout = &stdout
	cmd.Stderr = &stderr
	cmd.SysProcAttr = sysProcAttrGroup()
	err := cmd.Run()
	if err != nil {
		var exitErr *exec.ExitError
		if errors.As(err, &exitErr) {
			// Non-zero exits are data for the caller (rg "no match" = 1).
		} else {
			return captureResult{}, err
		}
	}
	return captureResult{stdout: stdout.String(), stderr: stderr.String(), exitCode: cmd.ProcessState.ExitCode()}, nil
}

// PipePumps is the live plumbing PipeTarget.apply installed.
type PipePumps struct {
	// Done closes when both pumps reached EOF (all writers gone).
	Done chan struct{}
	// LastActivity stamps the most recent chunk arrival (unix nanos).
	LastActivity atomic.Int64
	// CloseWrites closes the parent's copies of the child's stdout/stderr
	// write ends immediately after cmd.Start() (like os/exec does), so EOF
	// arrives as soon as the child and its descendants close their handles.
	CloseWrites func()
}

// WaitIdle returns once both pumps hit EOF, or once no chunk arrived for
// idle measured AFTER process exit (pi waitForChildProcess post-exit face),
// capped at 4*idle so a chatty background descendant cannot pin the call
// indefinitely.
func (p *PipePumps) WaitIdle(idle time.Duration) {
	if idle <= 0 {
		idle = 100 * time.Millisecond
	}
	exitTime := time.Now()
	// Stamp LastActivity to at least exitTime so the grace window counts from
	// process exit (not from a chunk that arrived before exit while we slept).
	if last := time.Unix(0, p.LastActivity.Load()); last.Before(exitTime) {
		p.LastActivity.Store(exitTime.UnixNano())
	}
	hardDeadline := exitTime.Add(max(idle*4, 400*time.Millisecond))
	for {
		select {
		case <-p.Done:
			return
		default:
		}
		now := time.Now()
		if now.After(hardDeadline) || now.After(time.Unix(0, p.LastActivity.Load()).Add(idle)) {
			return
		}
		time.Sleep(10 * time.Millisecond)
	}
}

// StdioTarget is where a child's stdout and stderr go.
type StdioTarget interface {
	// Applies the target to cmd before start and returns a teardown that
	// ends the plumbing (may be a no-op for file targets).
	apply(cmd *exec.Cmd) (teardown func(), err error)
}

// PipeTarget pumps both streams through OnChunk (order = write order within
// a pipe; the two pipes interleave as the OS delivers chunks). apply fills
// Pumps so the caller can wait for the EOF-or-idle face.
type PipeTarget struct {
	OnChunk func([]byte)
	Pumps   *PipePumps
}

func (p *PipeTarget) apply(cmd *exec.Cmd) (func(), error) {
	stdoutRead, stdoutWrite, err := os.Pipe()
	if err != nil {
		return nil, err
	}
	stderrRead, stderrWrite, err := os.Pipe()
	if err != nil {
		stdoutRead.Close()
		stdoutWrite.Close()
		return nil, err
	}
	cmd.Stdout = stdoutWrite
	cmd.Stderr = stderrWrite
	pumps := &PipePumps{}
	pumps.LastActivity.Store(time.Now().UnixNano())
	done := make(chan struct{})
	var closeOnce sync.Once
	closeWrites := func() {
		closeOnce.Do(func() {
			_ = stdoutWrite.Close()
			_ = stderrWrite.Close()
		})
	}
	var wg sync.WaitGroup
	pump := func(read *os.File) {
		defer wg.Done()
		buf := make([]byte, 32*1024)
		for {
			n, err := read.Read(buf)
			if n > 0 {
				chunk := make([]byte, n)
				copy(chunk, buf[:n])
				pumps.LastActivity.Store(time.Now().UnixNano())
				p.OnChunk(chunk)
			}
			if err != nil {
				break
			}
		}
	}
	wg.Add(2)
	go pump(stdoutRead)
	go pump(stderrRead)
	go func() {
		wg.Wait()
		_ = stdoutRead.Close()
		_ = stderrRead.Close()
		close(done)
	}()
	p.Pumps = pumps
	pumps.CloseWrites = closeWrites
	teardown := func() {
		// Drop the parent's write ends; if both pumps already hit EOF (normal
		// exit), wait for cleanup. When a background descendant still holds a
		// pipe open, close the read ends asynchronously: on Windows os.File.Close
		// waits on poll.FD's readLock, which an in-flight ReadFile holds until
		// the writer exits (matching Node's stream.destroy() without blocking).
		closeWrites()
		select {
		case <-done:
			return
		default:
		}
		go func() {
			_ = stdoutRead.Close()
			_ = stderrRead.Close()
		}()
	}
	return teardown, nil
}

// FileTarget redirects both streams into one open file (P2 face: the child
// holds the descriptor, so background output keeps flowing after the call
// returns and nobody can die of a broken pipe).
type FileTarget struct {
	File *os.File
}

func (f FileTarget) apply(cmd *exec.Cmd) (func(), error) {
	cmd.Stdout = f.File
	cmd.Stderr = f.File
	return func() {}, nil
}

// SpawnedProcess is a started child plus its containment handles.
type SpawnedProcess struct {
	cmd      *exec.Cmd
	teardown func()
	waitDone chan error
	job      uintptr // Windows job object handle; 0 elsewhere
	pgid     int     // Unix process group id
}

// Wait waits for the process to exit (never for held stdio handles) or for
// ctx to cancel. On cancellation it returns ctx.Err() immediately so the
// caller can KillTree / StopForeground; WaitReap collects the wait goroutine
// with a bounded timeout so a stuck OS handle never wedges the caller.
func (p *SpawnedProcess) Wait(ctx context.Context) error {
	waitDone := make(chan error, 1)
	go func() { waitDone <- p.cmd.Wait() }()
	p.waitDone = waitDone
	select {
	case err := <-waitDone:
		p.waitDone = nil
		return err
	case <-ctx.Done():
		return ctx.Err()
	}
}

// WaitReap collects the wait goroutine after a kill so no goroutine leaks.
func (p *SpawnedProcess) WaitReap() {
	if p.waitDone == nil {
		return
	}
	select {
	case <-p.waitDone:
		p.waitDone = nil
	case <-time.After(2 * time.Second):
		p.waitDone = nil
	}
}

// PID is the child's process id.
func (p *SpawnedProcess) PID() int { return p.cmd.Process.Pid }

// Exited reports whether the process has already been waited on.
func (p *SpawnedProcess) Exited() bool { return p.cmd.ProcessState != nil }

// WaitRaw waits for the process with no timeout handling: the caller owns
// the timeout / abort selection (the plugin's P1 face needs both).
func (p *SpawnedProcess) WaitRaw() error { return p.cmd.Wait() }

// Teardown ends the stdio plumbing after the wait settles.
func (p *SpawnedProcess) Teardown() {
	if p.teardown != nil {
		p.teardown()
		p.teardown = nil
	}
}

// CloseJob releases the Windows job handle after the process has been reaped.
func (p *SpawnedProcess) CloseJob() {
	closeJobHandle(p.job)
	p.job = 0
}

// KillTree stops the whole tree: Unix kills the process group; Windows
// terminates the job object (which contains all descendants) and falls back
// to taskkill /F /T when no job handle was attached.
func (p *SpawnedProcess) KillTree() {
	if isWindows() {
		if p.job != 0 {
			terminateJob(p.job)
			return
		}
		killTreeWindows(p.cmd.Process.Pid)
		return
	}
	killGroup(p.pgid)
}

// StopForeground stops a Unix command's foreground face the P1 way: SIGINT to
// the group (async-listed background jobs ignore it across exec), a grace
// wait, then SIGKILL for what is left that is not ignoring SIGINT — plus the
// shell itself. Windows has neither groups nor SIGINT: the whole tree stops.
func (p *SpawnedProcess) StopForeground(grace time.Duration, exited func() bool) {
	if isWindows() {
		p.KillTree()
		return
	}
	stopForegroundUnix(p.pgid, grace, exited)
}

// Spawn starts a child in its own group (Unix Setpgid) / job (Windows) with
// the given stdio target. The caller must Teardown() after the wait settles
// and KillTree() on timeout or abort.
func Spawn(ctx context.Context, cfg ShellConfig, command, cwd string, env []string, target StdioTarget) (*SpawnedProcess, error) {
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	cmd := exec.Command(cfg.Shell, cfg.Args...) //nolint:gosec // the shell path comes from configured resolution, not user input
	cmd.Dir = cwd
	if env != nil {
		cmd.Env = env
	}
	switch cfg.CommandTransport {
	case "stdin":
		cmd.Stdin = strings.NewReader(command)
	case "env":
		cmd.Env = setEnvVar(env, ShellCommandEnvVar, command)
	default:
		cmd.Args = append(cmd.Args, command)
	}
	teardown, err := target.apply(cmd)
	if err != nil {
		return nil, err
	}
	spawned := &SpawnedProcess{cmd: cmd, teardown: teardown}
	if err := prepareContainment(cmd, spawned); err != nil {
		teardown()
		return nil, err
	}
	if err := cmd.Start(); err != nil {
		teardown()
		closeJobHandle(spawned.job)
		return nil, err
	}
	if pt, ok := target.(*PipeTarget); ok && pt.Pumps != nil && pt.Pumps.CloseWrites != nil {
		pt.Pumps.CloseWrites()
	}
	attachContainment(spawned)
	return spawned, nil
}

// setEnvVar sets key=value on a Windows/Unix env slice without leaving
// case-insensitive duplicates behind (Windows Go exec.Command deduplicates
// env vars case-insensitively keeping the first match, so appending
// PI_BASH_COMMAND onto an env slice that already contains pi_bash_command
// would silently drop the new value).
func setEnvVar(env []string, key, value string) []string {
	if env == nil {
		env = ShellEnv()
	}
	prefix := key + "="
	out := make([]string, 0, len(env)+1)
	replaced := false
	win := isWindows()
	for _, kv := range env {
		k, _, _ := strings.Cut(kv, "=")
		match := k == key
		if win && strings.EqualFold(k, key) {
			match = true
		}
		if match {
			if !replaced {
				out = append(out, prefix+value)
				replaced = true
			}
			continue
		}
		out = append(out, kv)
	}
	if !replaced {
		out = append(out, prefix+value)
	}
	return out
}

// StreamRun runs a shell command with merged streaming output (pi bash face:
// no default timeout, tree kill on explicit timeout / abort). It returns when
// the wait settles: process exit, then both pipes at EOF or idle for
// idleAfter (pi EXIT_STDIO_GRACE_MS = 100ms) — background holders do not pin
// the call, active ones get a grace window so their tail is not truncated.
func StreamRun(ctx context.Context, cfg ShellConfig, command, cwd string, env []string, onChunk func([]byte), timeout, idleAfter time.Duration) (exitCode int, timedOut, aborted bool, err error) {
	target := PipeTarget{OnChunk: onChunk}
	spawned, spawnErr := Spawn(ctx, cfg, command, cwd, env, &target)
	if spawnErr != nil {
		return 0, false, false, spawnErr
	}
	pumps := target.Pumps
	if timeout > 0 {
		var cancel context.CancelFunc
		ctx, cancel = context.WithTimeout(ctx, timeout)
		defer cancel()
	}
	waitErr := spawned.Wait(ctx)
	if ctx.Err() != nil {
		spawned.KillTree()
		// Wait() started the single cmd.Wait() goroutine; WaitReap collects
		// its result after KillTree so WaitRaw is never called a second time.
		spawned.WaitReap()
		spawned.Teardown()
		spawned.CloseJob()
		if errors.Is(ctx.Err(), context.DeadlineExceeded) && timeout > 0 {
			return 1, true, false, ctx.Err()
		}
		return 1, false, true, ctx.Err()
	}
	// Process exited: give in-flight pipe chunks the idle window, then tear
	// the streams down (waitForChildProcess's grace face).
	if pumps != nil {
		pumps.WaitIdle(idleAfter)
	}
	spawned.WaitReap()
	spawned.Teardown()
	spawned.CloseJob()
	return exitCodeOf(waitErr), false, false, nil
}

// RunToFile runs a command with both streams into an open file and returns
// at process exit (P2 face). The caller keeps the file open afterwards so a
// live background writer keeps flowing. stopForeground (plugin P1, Unix)
// replaces the plain tree kill on timeout when non-nil.
func RunToFile(ctx context.Context, cfg ShellConfig, command, cwd string, env []string, file *os.File, timeout time.Duration, stopForeground func(*SpawnedProcess, func() bool) bool) (exitCode int, timedOut, aborted bool, err error) {
	spawned, spawnErr := Spawn(ctx, cfg, command, cwd, env, FileTarget{File: file})
	if spawnErr != nil {
		return 0, false, false, spawnErr
	}
	exited := func() bool {
		return spawned.cmd.ProcessState != nil
	}
	if timeout > 0 {
		var cancel context.CancelFunc
		ctx, cancel = context.WithTimeout(ctx, timeout)
		defer cancel()
	}
	waitDone := make(chan error, 1)
	go func() { waitDone <- spawned.cmd.Wait() }()
	var waitErr error
	timedOutHere := false
	abortedHere := false
	select {
	case waitErr = <-waitDone:
	case <-ctx.Done():
		if errors.Is(ctx.Err(), context.DeadlineExceeded) && timeout > 0 {
			timedOutHere = true
		} else {
			abortedHere = true
		}
		stopped := false
		if stopForeground != nil {
			stopped = stopForeground(spawned, exited)
		}
		if !stopped {
			spawned.KillTree()
		}
		waitErr = <-waitDone
	}
	spawned.Teardown()
	if timedOutHere {
		return exitCodeOf(waitErr), true, false, waitErr
	}
	if abortedHere {
		return exitCodeOf(waitErr), false, true, waitErr
	}
	return exitCodeOf(waitErr), false, false, nil
}

// exitCodeOf maps a wait error onto pi's resolved exit code: a signal-killed
// shell gets the standard shell convention 128 + signal number, so callers do
// not mistake termination for success.
func exitCodeOf(err error) int {
	if err == nil {
		return 0
	}
	var exitErr *exec.ExitError
	if !errors.As(err, &exitErr) {
		return 1
	}
	if code := exitErr.ExitCode(); code >= 0 {
		return code
	}
	if waitStatus, ok := exitErr.Sys().(syscall.WaitStatus); ok && waitStatus.Signaled() {
		return 128 + int(waitStatus.Signal())
	}
	return 1
}
