// common 的纯策略断言：错误分类顺序敏感（network 先于 aborted）、可重试面、
// cause 推导、文案。对照 core/common 语义（冻结基线）。
package common

import "testing"

func TestClassifyLlmErrorOrderMatters(t *testing.T) {
	// ECONNABORTED 是连接错误，不是用户中断 —— network 必须先于 aborted 认。
	if got := ClassifyLlmError("request failed: ECONNABORTED"); got != KindNetwork {
		t.Fatalf("econnaborted = %v", got)
	}
	cases := map[string]LlmErrorKind{
		"fetch failed":             KindNetwork,
		"connection reset by peer": KindNetwork,
		"socket hang up":           KindNetwork,
		"用户中断了请求 abort":            KindAborted,
		"request timed out":        KindTimeout,
		"超时":                       KindTimeout,
		"401 unauthorized":         KindAuth,
		"invalid api key":          KindAuth,
		"model not found":          KindModel,
		"模型不存在":                    KindModel,
		"something odd":            KindUnknown,
	}
	for text, want := range cases {
		if got := ClassifyLlmError(text); got != want {
			t.Fatalf("classify(%q) = %v, want %v", text, got, want)
		}
	}
}

func TestIsRetryable(t *testing.T) {
	if !IsRetryable(KindTimeout) || !IsRetryable(KindNetwork) {
		t.Fatal("timeout/network are retryable")
	}
	for _, kind := range []LlmErrorKind{KindAuth, KindModel, KindAborted, KindUnknown} {
		if IsRetryable(kind) {
			t.Fatalf("%v must not be retryable", kind)
		}
	}
}

func TestCauseFromKind(t *testing.T) {
	// The effect's real cause wins.
	cause := CauseTimeout
	if got := CauseFromKind(KindAborted, &cause); got != CauseTimeout {
		t.Fatalf("explicit cause = %v", got)
	}
	// Otherwise derived from the kind.
	if got := CauseFromKind(KindAborted, nil); got != CauseUser {
		t.Fatalf("aborted → %v", got)
	}
	if got := CauseFromKind(KindNetwork, nil); got != CauseNetwork {
		t.Fatalf("network → %v", got)
	}
	if got := CauseFromKind(KindUnknown, nil); got != CauseLlmError {
		t.Fatalf("unknown → %v", got)
	}
}

func TestSummarize(t *testing.T) {
	if got := Summarize("  \n "); got != "" {
		t.Fatalf("blank = %q", got)
	}
	if got := Summarize("第一行\n第二行"); got != "第一行" {
		t.Fatalf("first line = %q", got)
	}
	long := ""
	for i := 0; i < 100; i++ {
		long += "字"
	}
	got := Summarize(long)
	runes := []rune(got)
	if len(runes) != 60 || runes[59] != '…' {
		t.Fatalf("long summary = %d runes, tail %q", len(runes), string(runes[len(runes)-1:]))
	}
}

func TestNames(t *testing.T) {
	if PhaseThinking.Name() != "thinking" || QueueKind(FollowUp).Name() != "followUp" {
		t.Fatal("phase/queue names")
	}
	if StopReason(StopMaxTurns).Name() != "maxTurns" || StopCause(CauseCompactError).Name() != "compact-error" {
		t.Fatal("stop names")
	}
	if TurnEndReason(TurnInterrupted).Name() != "interrupted" {
		t.Fatal("turn reason names")
	}
	if StopCauseText(CauseUser) != "用户中断" || TurnReasonText(TurnError) != "出错收工" {
		t.Fatal("cause texts")
	}
}
