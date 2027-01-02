// Package common ports core/common: the kernel's shared scalar enums and
// pure policy functions. Nothing here depends on another kernel package, so
// action / state / loop / trace can all reference it without import cycles.
//
// MoonBit spec: core/common/common.mbt (frozen baseline).
package common

import "strings"

// Phase says only "who are we waiting on right now"; it carries no notion of
// how the waiting is driven.
type Phase int

const (
	PhaseIdle Phase = iota
	PhaseThinking
	PhaseCallingTools
)

func (p Phase) Name() string {
	switch p {
	case PhaseIdle:
		return "idle"
	case PhaseThinking:
		return "thinking"
	case PhaseCallingTools:
		return "calling-tools"
	default:
		return "idle"
	}
}

// QueueKind is which column a queued user input sits in (pi's steer() /
// followUp() alignment): Steer is inserted after the current step's tools and
// before the next LLM call; FollowUp waits until the model stops calling
// tools, then opens a new turn.
type QueueKind int

const (
	Steer QueueKind = iota
	FollowUp
)

func (k QueueKind) Name() string {
	switch k {
	case Steer:
		return "steer"
	default:
		return "followUp"
	}
}

// LlmErrorKind classifies an LLM failure — it decides retryability.
type LlmErrorKind string

const (
	KindTimeout LlmErrorKind = "timeout"
	KindNetwork LlmErrorKind = "network"
	KindAuth    LlmErrorKind = "auth"
	KindModel   LlmErrorKind = "model"
	KindAborted LlmErrorKind = "aborted"
	KindUnknown LlmErrorKind = "unknown"
)

func (k LlmErrorKind) Name() string { return string(k) }

// IsRetryable: retrying helps for network jitter and timeouts; auth / bad
// params fail identically no matter how many times you retry.
func IsRetryable(kind LlmErrorKind) bool {
	switch kind {
	case KindTimeout, KindNetwork:
		return true
	default:
		return false
	}
}

// ClassifyLlmError guesses the kind from an error message (the effect only
// gets a string; classification lives in one place). Order matters: network
// is matched before aborted — ECONNABORTED is a connection error, not a user
// interrupt.
func ClassifyLlmError(errText string) LlmErrorKind {
	text := strings.ToLower(errText)
	switch {
	case containsAny(text, []string{
		"network", "fetch failed", "econnreset", "econnrefused", "econnaborted",
		"socket hang up", "enotfound", "connection error", "connection refused",
		"connection reset", "connection closed", "网络",
	}):
		return KindNetwork
	case strings.Contains(text, "abort"):
		return KindAborted
	case containsAny(text, []string{"timeout", "timed out", "超时"}):
		return KindTimeout
	case containsAny(text, []string{"unauthorized", "forbidden", "api key", "401", "403", "鉴权"}):
		return KindAuth
	case containsAny(text, []string{"model", "模型"}):
		return KindModel
	default:
		return KindUnknown
	}
}

func containsAny(text string, needles []string) bool {
	for _, n := range needles {
		if strings.Contains(text, n) {
			return true
		}
	}
	return false
}

// StopReason is why a turn stopped — the UI distinguishes "finished" from
// "cut down" by it.
type StopReason int

const (
	StopCompleted StopReason = iota
	StopMaxTurns
	StopErrored
	StopAborted
)

func (r StopReason) Name() string {
	switch r {
	case StopCompleted:
		return "completed"
	case StopMaxTurns:
		return "maxTurns"
	case StopErrored:
		return "error"
	default:
		return "aborted"
	}
}

// StopCause is the specific cause: Errored lumps timeout / network / auth /
// user interrupt into one class; this layer splits them again for the UI and
// logs to read directly.
type StopCause int

const (
	CauseCompleted StopCause = iota
	CauseMaxTurns
	CauseUser
	CauseTimeout
	CauseNetwork
	CauseAuth
	CauseModel
	CauseLlmError
	CauseToolError
	CauseShutdown
	CauseCompactError
)

func (c StopCause) Name() string {
	switch c {
	case CauseCompleted:
		return "completed"
	case CauseMaxTurns:
		return "maxTurns"
	case CauseUser:
		return "user"
	case CauseTimeout:
		return "timeout"
	case CauseNetwork:
		return "network"
	case CauseAuth:
		return "auth"
	case CauseModel:
		return "model"
	case CauseLlmError:
		return "llm-error"
	case CauseToolError:
		return "tool-error"
	case CauseShutdown:
		return "shutdown"
	default:
		return "compact-error"
	}
}

// StopCauseText renders the cause as one human sentence; UI and logs share
// this instead of each keeping a copy.
func StopCauseText(cause StopCause) string {
	switch cause {
	case CauseCompleted:
		return "模型说完了"
	case CauseMaxTurns:
		return "达到轮数上限"
	case CauseUser:
		return "用户中断"
	case CauseTimeout:
		return "模型调用超时"
	case CauseNetwork:
		return "网络错误"
	case CauseAuth:
		return "鉴权失败"
	case CauseModel:
		return "模型错误"
	case CauseLlmError:
		return "模型调用失败"
	case CauseToolError:
		return "工具执行失败"
	case CauseShutdown:
		return "内核已关闭"
	default:
		return "上下文压缩失败"
	}
}

// CauseFromKind derives the stop cause from the failure kind; when the effect
// carried a real cause, that one wins.
func CauseFromKind(kind LlmErrorKind, cause *StopCause) StopCause {
	if cause != nil {
		return *cause
	}
	switch kind {
	case KindAborted:
		return CauseUser
	case KindTimeout:
		return CauseTimeout
	case KindNetwork:
		return CauseNetwork
	case KindAuth:
		return CauseAuth
	case KindModel:
		return CauseModel
	default:
		return CauseLlmError
	}
}

// TurnEndReason is the outcome of one "turn"; StopReason does not know about
// "interrupted by a new message", this layer does.
type TurnEndReason int

const (
	TurnCompleted TurnEndReason = iota
	TurnMaxTurns
	TurnError
	TurnAborted
	TurnInterrupted
)

func (r TurnEndReason) Name() string {
	switch r {
	case TurnCompleted:
		return "completed"
	case TurnMaxTurns:
		return "maxTurns"
	case TurnError:
		return "error"
	case TurnAborted:
		return "aborted"
	default:
		return "interrupted"
	}
}

// TurnReasonText is the human version, written into the turn.end node label.
func TurnReasonText(reason TurnEndReason) string {
	switch reason {
	case TurnCompleted:
		return "模型说完了"
	case TurnMaxTurns:
		return "达到轮数上限"
	case TurnAborted:
		return "用户中断"
	case TurnInterrupted:
		return "被新消息打断"
	default:
		return "出错收工"
	}
}

// Summarize takes the first line of a text, capped at 60 characters — used
// by trace node labels and list items.
func Summarize(text string) string {
	trimmed := strings.TrimSpace(text)
	if trimmed == "" {
		return ""
	}
	first := trimmed
	if idx := strings.Index(trimmed, "\n"); idx >= 0 {
		first = trimmed[:idx]
	}
	if len([]rune(first)) > 60 {
		runes := []rune(first)
		return string(runes[:59]) + "…"
	}
	return first
}
