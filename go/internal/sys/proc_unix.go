//go:build !windows

// Unix process containment: own process group via Setpgid, group signals,
// /proc-backed member enumeration and the SigIgn face of P1's background-job
// detection (a non-interactive shell runs `cmd &` with SIGINT ignored, and an
// ignored disposition survives exec).
package sys

import (
	"os"
	"os/exec"
	"strconv"
	"strings"
	"syscall"
	"time"
)

const (
	sigint  = syscall.SIGINT
	sigkill = syscall.SIGKILL
)

func isWindows() bool { return false }

func sysProcAttrGroup() *syscall.SysProcAttr {
	return &syscall.SysProcAttr{Setpgid: true}
}

func prepareContainment(cmd *exec.Cmd, _ *SpawnedProcess) error {
	if cmd.SysProcAttr == nil {
		cmd.SysProcAttr = sysProcAttrGroup()
	}
	return nil
}

// attachContainment records the child's process group after Start (the group
// id equals the child's pid under Setpgid).
func attachContainment(spawned *SpawnedProcess) {
	spawned.pgid = spawned.cmd.Process.Pid
}

func closeJobHandle(uintptr) {}

// terminateJob is the Windows job backstop; Unix kills through the group.
func terminateJob(uintptr) {}

// killTreeWindows is the Windows face of KillTree; Unix kills the group.
func killTreeWindows(int) {}

func signalGroup(pgid int, signal syscall.Signal) {
	_ = syscall.Kill(-pgid, signal)
}

func signalPid(pid int, signal syscall.Signal) {
	_ = syscall.Kill(pid, signal)
}

func killGroup(pgid int) {
	_ = syscall.Kill(-pgid, syscall.SIGKILL)
}

// stopForegroundUnix is P1's timeout face: SIGINT to the group (async-listed
// background jobs survive it via the inherited SigIgn disposition), a grace
// wait, then SIGKILL for what is left that is not a background job — and the
// shell itself last.
func stopForegroundUnix(pgid int, grace time.Duration, exited func() bool) {
	_ = syscall.Kill(-pgid, syscall.SIGINT)
	deadline := time.Now().Add(grace)
	for !exited() && time.Now().Before(deadline) {
		time.Sleep(50 * time.Millisecond)
	}
	for _, pid := range groupMembers(pgid) {
		if !isBackgroundJob(pid) {
			_ = syscall.Kill(pid, syscall.SIGKILL)
		}
	}
	_ = syscall.Kill(pgid, syscall.SIGKILL)
}

// groupMembers lists /proc for pids whose process group is pgid.
func groupMembers(pgid int) []int {
	entries, err := os.ReadDir("/proc")
	if err != nil {
		return nil
	}
	var pids []int
	for _, entry := range entries {
		pid, err := strconv.Atoi(entry.Name())
		if err != nil || pid <= 0 {
			continue
		}
		if groupIDOf(pid) == pgid {
			pids = append(pids, pid)
		}
	}
	return pids
}

// groupIDOf parses /proc/<pid>/stat: fields after the comm name in parens are
// "state ppid pgrp …".
func groupIDOf(pid int) int {
	stat, err := os.ReadFile("/proc/" + strconv.Itoa(pid) + "/stat")
	if err != nil {
		return 0
	}
	rest := string(stat)
	if close := strings.LastIndexByte(rest, ')'); close >= 0 && close+2 <= len(rest) {
		rest = rest[close+2:]
	} else {
		return 0
	}
	fields := strings.Fields(rest)
	if len(fields) < 3 {
		return 0
	}
	value, err := strconv.Atoi(fields[2])
	if err != nil {
		return 0
	}
	return value
}

// SigIgn bit for SIGINT (signal 2 → bit 1 of the SigIgn mask).
const sigintIgnBit = 1 << 1

// isBackgroundJob reports whether pid ignores SIGINT (P1: an ignored signal
// stays ignored across exec, so an async-listed job survives group SIGINT).
func isBackgroundJob(pid int) bool {
	status, err := os.ReadFile("/proc/" + strconv.Itoa(pid) + "/status")
	if err != nil {
		return false
	}
	const marker = "SigIgn:"
	text := string(status)
	at := strings.Index(text, marker)
	if at < 0 {
		return false
	}
	fields := strings.Fields(text[at+len(marker):])
	if len(fields) == 0 {
		return false
	}
	mask, err := strconv.ParseUint(fields[0], 16, 64)
	if err != nil {
		return false
	}
	return mask&sigintIgnBit != 0
}
