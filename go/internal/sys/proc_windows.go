//go:build windows

// Windows process containment: a per-call job object so a timeout (or an
// abort) can terminate the whole tree with one call, plus pi's taskkill
// /F /T fallback when no job handle could be created. KILL_ON_JOB_CLOSE is
// deliberately NOT set: it would kill background jobs still running after a
// successful call returns, which the plugin state documents as alive (P1/P2).
package sys

import (
	"context"
	"os/exec"
	"strconv"
	"syscall"
	"time"

	"golang.org/x/sys/windows"
)

func isWindows() bool { return true }

func sysProcAttrGroup() *syscall.SysProcAttr {
	// HideWindow matches pi's windowsHide: true. Do NOT set
	// CREATE_NEW_PROCESS_GROUP: in a non-console Go test process Git Bash
	// (MSYS2) can stall waiting on console-group initialization.
	return &syscall.SysProcAttr{
		HideWindow: true,
	}
}

// prepareContainment creates the per-call job and sets the process
// attributes on cmd. A job is a robustness backstop, not a hard requirement:
// spawn continues with taskkill alone when job creation fails.
func prepareContainment(cmd *exec.Cmd, spawned *SpawnedProcess) error {
	if cmd.SysProcAttr == nil {
		cmd.SysProcAttr = sysProcAttrGroup()
	}
	job, err := newKillableJob()
	if err != nil {
		return nil
	}
	spawned.job = job
	return nil
}

// attachContainment assigns the started child (and by inheritance its
// descendants) to the job. On failure, drop the unused job so KillTree
// falls back to taskkill /F /T.
func attachContainment(spawned *SpawnedProcess) {
	if spawned.job != 0 {
		if !assignToJob(spawned.job, uintptr(spawned.cmd.Process.Pid)) {
			closeJobHandle(spawned.job)
			spawned.job = 0
		}
	}
}

func killTreeWindows(pid int) {
	// Best effort, matching pi/oppi: taskkill may already be too late or
	// fail on a dying process; both ignore the error.
	taskkill, ok := ExecutableOnPath("taskkill.exe")
	if !ok {
		taskkill = `C:\Windows\System32\taskkill.exe`
	}
	_, _ = captureRun(context.Background(), "", nil, taskkill, []string{"/F", "/T", "/PID", strconv.Itoa(pid)}, 10*time.Second)
}

// --- Job objects (kernel32, ~30 lines self-written; no cgo, syscall only) ---

var (
	kernel32               = syscall.NewLazyDLL("kernel32.dll")
	procCreateJobObjectW   = kernel32.NewProc("CreateJobObjectW")
	procAssignProcessToJob = kernel32.NewProc("AssignProcessToJobObject")
	procTerminateJobObject = kernel32.NewProc("TerminateJobObject")
)

// newKillableJob creates a job handle TerminateJobObject can empty. Default
// job limits (LimitFlags = 0): descendants inherit membership in the job and
// KILL_ON_JOB_CLOSE stays off — normal returns leave background jobs alive
// while TerminateJobObject stops the whole tree on timeout.
func newKillableJob() (uintptr, error) {
	handle, _, err := procCreateJobObjectW.Call(0, 0)
	if handle == 0 {
		return 0, err
	}
	return handle, nil
}

func assignToJob(job, pid uintptr) bool {
	handle, err := windows.OpenProcess(windows.PROCESS_SET_QUOTA|windows.PROCESS_TERMINATE, false, uint32(pid))
	if err != nil {
		return false
	}
	defer windows.CloseHandle(handle)
	r, _, _ := procAssignProcessToJob.Call(job, uintptr(handle))
	return r != 0
}

func terminateJob(job uintptr) {
	_, _, _ = procTerminateJobObject.Call(job, 1)
}

func closeJobHandle(job uintptr) {
	if job != 0 {
		_ = windows.CloseHandle(windows.Handle(job))
	}
}

// The Unix faces of KillTree / StopForeground are unreachable here (Windows
// stops trees through the job and taskkill); stubs keep proc.go compilable.
func killGroup(int) {}

func stopForegroundUnix(int, time.Duration, func() bool) {}
