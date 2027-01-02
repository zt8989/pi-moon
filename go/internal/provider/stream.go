package provider

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"time"

	goai "github.com/zendev-sh/goai"
	"github.com/zendev-sh/goai/provider"
)

// stream.go: the guarded run loop around goai's DoStream. Two deadlines guard
// every wait (#62): the idle deadline — extended only by model events, never
// by heartbeats / blank lines / payload-less chunks — and the optional total
// cap (#59). Waiting for the response head (TTFT) shares the idle budget with
// the stream itself: one deadline from request start. Retry is not here; the
// kernel reducer owns it.
const abortPollInterval = 100 * time.Millisecond

// draft is one tool call being assembled from stream fragments.
type draft struct {
	id        string
	name      string
	arguments string
}

// accumulator mirrors StreamAccumulator: everything a stream produced.
type accumulator struct {
	text         string
	thinking     string
	drafts       []*draft
	usage        provider.Usage
	hasUsage     bool
	finishReason provider.FinishReason
	sawFinish    bool
	tap          *usageTap
}

func (a *accumulator) draftByID(id string) *draft {
	for _, d := range a.drafts {
		if d.id == id {
			return d
		}
	}
	d := &draft{id: id}
	a.drafts = append(a.drafts, d)
	return d
}

// applyChunk folds one goai chunk into the accumulator and reports whether it
// counts as a model event (the only thing that extends the idle deadline).
// Signature-only / redacted thinking chunks carry no text but came from a
// real typed frame — they count, fail-open (MoonBit's anthropic rule: any
// typed data frame is progress; ping never reaches chunk level).
func (a *accumulator) applyChunk(chunk provider.StreamChunk) (progress bool) {
	switch chunk.Type {
	case provider.ChunkText:
		if chunk.Text == "" {
			// Citation-style metadata-only text chunk: real frame, fail-open.
			return true
		}
		a.text += chunk.Text
		return true
	case provider.ChunkReasoning:
		if chunk.Text == "" {
			return true
		}
		a.thinking += chunk.Text
		return true
	case provider.ChunkToolCallStreamStart:
		d := a.draftByID(chunk.ToolCallID)
		if chunk.ToolCallID != "" {
			d.id = chunk.ToolCallID
		}
		d.name += chunk.ToolName
		return true
	case provider.ChunkToolCallDelta:
		d := a.draftByID(chunk.ToolCallID)
		if chunk.ToolCallID != "" {
			d.id = chunk.ToolCallID
		}
		d.name += chunk.ToolName
		d.arguments += chunk.ToolInput
		return true
	case provider.ChunkToolCall:
		d := a.draftByID(chunk.ToolCallID)
		if chunk.ToolCallID != "" {
			d.id = chunk.ToolCallID
		}
		if chunk.ToolName != "" {
			d.name = chunk.ToolName
		}
		if chunk.ToolInput != "" {
			d.arguments = chunk.ToolInput
		}
		return true
	case provider.ChunkStepFinish:
		if chunk.FinishReason != "" {
			a.finishReason = chunk.FinishReason
			a.sawFinish = true
		}
		return true
	case provider.ChunkFinish:
		if chunk.FinishReason != "" {
			a.finishReason = chunk.FinishReason
			a.sawFinish = true
		}
		if chunk.Usage != (provider.Usage{}) {
			a.usage = chunk.Usage
			a.hasUsage = true
		}
		return true
	case provider.ChunkError:
		return true
	default:
		return true
	}
}

func (a *accumulator) finalizeUsage() {
	if a.tap != nil && a.hasUsage {
		var beat anthropicUsageBeat
		beat.Input = int64(a.usage.InputTokens)
		beat.CacheRead = int64(a.usage.CacheReadTokens)
		beat.CacheWrite = int64(a.usage.CacheWriteTokens)
		a.tap.mergeInto(&beat)
		a.usage.InputTokens = int(beat.Input)
		a.usage.CacheReadTokens = int(beat.CacheRead)
		a.usage.CacheWriteTokens = int(beat.CacheWrite)
	}
}

// toolCalls assembles the named drafts; unnamed drafts are dropped and empty
// arguments normalize to "{}" (MoonBit StreamAccumulator::tool_calls).
func (a *accumulator) toolCalls() []ToolCall {
	var calls []ToolCall
	for i, d := range a.drafts {
		if d.name == "" {
			continue
		}
		id := d.id
		if id == "" {
			id = fmt.Sprintf("call_%d", i)
		}
		args := d.arguments
		if args == "" {
			args = "{}"
		}
		calls = append(calls, ToolCall{ID: id, Name: d.name, Arguments: args})
	}
	return calls
}

// isTruncated: the stream ended improperly — no finish reason, no content,
// no tool calls. Usually a truncated connection; retry as a network error
// instead of handing an empty message to the model. (MoonBit also requires
// "not done": goai cannot distinguish [DONE]/message_stop from clean EOF at
// chunk level, so "saw a non-empty finish reason" carries that half here.
// A complete-but-empty stream therefore reports truncated — registered
// difference, appendix C candidate.)
func (a *accumulator) isTruncated() bool {
	return !a.sawFinish && a.text == "" && len(a.toolCalls()) == 0
}

// toAssistantMessage assembles the kernel-facing message. stop_reason uses
// the two agreed values: toolUse with calls; otherwise stop / length —
// decoupled from the provider's raw finish reason.
func (a *accumulator) toAssistantMessage(model PiModelInfo) AssistantMessage {
	calls := a.toolCalls()
	msg := AssistantMessage{Usage: UsageFromGoai(a.usage, model)}
	if a.thinking != "" {
		msg.Blocks = append(msg.Blocks, ThinkingBlock(a.thinking))
	}
	if a.text != "" {
		msg.Blocks = append(msg.Blocks, TextBlock(a.text))
	}
	for _, call := range calls {
		msg.Blocks = append(msg.Blocks, ToolCallBlock(call))
	}
	if len(calls) > 0 {
		msg.StopReason = StopToolUse
	} else if a.finishReason == provider.FinishLength {
		msg.StopReason = StopLength
	} else {
		msg.StopReason = StopStop
	}
	return msg
}

// abortedMessage keeps the partial output on interrupt with tool-call blocks
// stripped (a half-written arguments JSON behind no tool result would make
// the next request an illegal message sequence). nil when nothing to keep.
func (a *accumulator) abortedMessage(model PiModelInfo) *AssistantMessage {
	msg := a.toAssistantMessage(model)
	kept := msg.Blocks[:0:0]
	for _, b := range msg.Blocks {
		if b.Kind != BlockToolCall {
			kept = append(kept, b)
		}
	}
	if len(kept) == 0 {
		return nil
	}
	msg.Blocks = kept
	msg.StopReason = StopAborted
	return &msg
}

// anthropicEnvelope re-parses an anthropic error body into (type, message).
func anthropicEnvelope(body string) (string, string, bool) {
	var parsed struct {
		Error struct {
			Type    string `json:"type"`
			Message string `json:"message"`
		} `json:"error"`
	}
	if err := json.Unmarshal([]byte(body), &parsed); err != nil || parsed.Error.Type == "" {
		return "", "", false
	}
	return parsed.Error.Type, parsed.Error.Message, true
}

// anthropicStreamErrorKind is decode_error_event's kind table for in-stream
// (post-200) anthropic error events.
func anthropicStreamErrorKind(etype string) LlmErrorKind {
	switch etype {
	case "overloaded_error", "api_error", "rate_limit_error":
		return KindNetwork
	case "timeout_error":
		return KindTimeout
	case "authentication_error", "permission_error", "billing_error":
		return KindAuth
	default:
		return KindModel
	}
}

// classifyCallError maps a goai call error to (failure text suffix, kind).
// The provider/model/attempt context is prepended by the caller. Overflow
// messages pass through verbatim — the loop layer keys its compaction trigger
// on "prompt is too long". The tap's recorded status restores the
// "http <code>: <type>:" wording prefix that MoonBit builds from the body.
func (c *Client) classifyCallError(tap *usageTap, err error) (string, LlmErrorKind) {
	var overflow *goai.ContextOverflowError
	if errors.As(err, &overflow) {
		if code := tap.statusOf(); code >= 400 && overflow.ResponseBody != "" {
			return HTTPFailure(c.lineProtocol(), code, overflow.ResponseBody)
		}
		return overflow.Message, KindModel
	}
	var apiErr *goai.APIError
	if errors.As(err, &apiErr) {
		if apiErr.StatusCode > 0 {
			return HTTPFailure(c.lineProtocol(), apiErr.StatusCode, apiErr.ResponseBody)
		}
		// In-stream error event (status was 200). Anthropic envelopes get
		// decode_error_event's kind table; OpenAI-shaped error objects — which
		// almost always carry a type too — must not fall into that table:
		// upstream wording is only timeout-aware, everything else stays
		// retryable network (MoonBit classify_upstream_error).
		if c.lineProtocol() == ProtocolAnthropicMessages {
			if etype, message, ok := anthropicEnvelope(apiErr.ResponseBody); ok {
				return "stream error: " + etype + ": " + message, anthropicStreamErrorKind(etype)
			}
		}
		return "上游流中报错：" + apiErr.Message, ClassifyUpstreamError(apiErr.Message)
	}
	return "transport error: " + err.Error(), ClassifyTransport(err.Error())
}

// anthropicStopFailure maps the two stop reasons MoonBit turns into Model
// errors mid-stream: refusal (the explanation rides stop_details, which goai
// does not expose) and the Claude context-window-exceeded reason whose
// verbatim wording keeps the loop's compaction trigger alive. Empty return:
// normal finish.
func anthropicStopFailure(tap *usageTap) *LlmFailure {
	switch tap.stopReasonOf() {
	case "refusal":
		return &LlmFailure{Error: "model refused", Kind: KindModel}
	case "model_context_window_exceeded":
		return &LlmFailure{Error: "prompt is too long (model_context_window_exceeded)", Kind: KindModel}
	default:
		return nil
	}
}

func (c *Client) lineProtocol() Protocol { return c.Resolved.Protocol }

// guard is the two-deadline clock of one attempt (MoonBit CallClock).
type guard struct {
	startedAt   time.Time
	idle        time.Duration
	total       time.Duration // 0 = unlimited
	progressDdl time.Time
}

func (g *guard) initialProgressDeadline() time.Time { return g.startedAt.Add(g.idle) }

// totalFired reports whether the total cap expired (total takes precedence
// when both deadlines are past — it is the harder constraint).
func (g *guard) totalFired() bool {
	return g.total > 0 && !time.Now().Before(g.startedAt.Add(g.total))
}

// boundUntil returns the wait duration to the nearer deadline.
func (g *guard) boundUntil() time.Duration {
	bound := time.Until(g.progressDdl)
	if g.total > 0 {
		if t := time.Until(g.startedAt.Add(g.total)); t < bound {
			bound = t
		}
	}
	if bound < 0 {
		bound = 0
	}
	return bound
}

// timeoutFailure renders the fired-deadline failure; totalFired decides
// which wording applies (total takes precedence — the harder constraint).
func (c *Client) timeoutFailure(g *guard, opts ChatOptions, ttft bool, startedAt time.Time) *LlmFailure {
	ctx := ErrorContext(c.Resolved.ProviderName, c.Resolved.Model.ID, startedAt, opts.attemptNumber(), opts.attemptMax())
	if g.totalFired() {
		return &LlmFailure{
			Error: ctx + "总时长超限：--max-call-time " + FormatSeconds(g.total.Milliseconds()) +
				"s 已到（真实增量持续到达也会被硬顶；按每次尝试计）；" + HintTotal,
			Kind:  KindTimeout,
			Cause: CauseTimeout,
		}
	}
	if ttft {
		return &LlmFailure{
			Error: ctx + "响应头超时（TTFT）：" + FormatSeconds(g.idle.Milliseconds()) +
				"s 内未收到响应头；" + HintTTFT,
			Kind:  KindTimeout,
			Cause: CauseTimeout,
		}
	}
	return &LlmFailure{
		Error: ctx + "空闲超时：" + FormatSeconds(g.idle.Milliseconds()) +
			"s 内没有任何模型事件（心跳/空行/空包不续命）；" + HintIdle,
		Kind:  KindTimeout,
		Cause: CauseTimeout,
	}
}

func (c *Client) failed(startedAt time.Time, opts ChatOptions, suffix string, kind LlmErrorKind, cause string) *LlmFailure {
	return &LlmFailure{
		Error: ErrorContext(c.Resolved.ProviderName, c.Resolved.Model.ID, startedAt, opts.attemptNumber(), opts.attemptMax()) + suffix,
		Kind:  kind,
		Cause: cause,
	}
}

// timerC resets a stoppable timer and returns its channel, draining a
// pending fire first (single-consumer loop).
func timerC(t *time.Timer, d time.Duration) (<-chan time.Time, *time.Timer) {
	if t == nil {
		t = time.NewTimer(d)
		return t.C, t
	}
	if !t.Stop() {
		select {
		case <-t.C:
		default:
		}
	}
	t.Reset(d)
	return t.C, t
}

// RunChat performs one streaming LLM call for the resolved provider: build
// the request (unattended note, compat injection), run goai's DoStream under
// the two-deadline guard, fold chunks into an assistant message and return
// the terminal outcome. No retry happens here — every failure is reported to
// the caller (the kernel reducer decides retry vs give-up).
func RunChat(ctx context.Context, client *Client, req *ChatRequest, opts ChatOptions, hooks ProviderHooks) Outcome {
	runCtx, cancel := context.WithCancel(ctx)
	defer cancel()
	hooks = fillHooks(hooks)
	var notices []string
	note := ""
	if hooks.Unattended() {
		note = UnattendedNote
	}
	params, call := client.BuildParams(req, opts, note, &notices)

	startedAt := time.Now()
	g := &guard{
		startedAt:   startedAt,
		idle:        time.Duration(opts.IdleTimeoutMs) * time.Millisecond,
		total:       time.Duration(opts.MaxCallTimeMs) * time.Millisecond,
		progressDdl: startedAt.Add(time.Duration(opts.IdleTimeoutMs) * time.Millisecond),
	}
	if g.idle <= 0 {
		// A zero/negative idle budget would fire instantly; fall back to the
		// 120s default (the CLI validates, this keeps direct callers safe).
		g.idle = 120 * time.Second
		g.progressDdl = startedAt.Add(g.idle)
	}

	type streamTask struct {
		result *provider.StreamResult
		err    error
	}
	taskCh := make(chan streamTask, 1)
	startTap := &usageTap{}
	go func() {
		res, err := client.doStream(runCtx, params, call, startTap)
		taskCh <- streamTask{res, err}
	}()

	abortTicker := time.NewTicker(abortPollInterval)
	defer abortTicker.Stop()
	var timer *time.Timer
	defer func() {
		if timer != nil {
			timer.Stop()
		}
	}()
	timerCh, timer := timerC(nil, g.boundUntil())

	fail := func(f *LlmFailure) Outcome {
		return Outcome{Failure: f, Notices: notices}
	}

	// Phase 1: wait for the response head (TTFT) under the shared budget.
	var stream <-chan provider.StreamChunk
	for stream == nil {
		select {
		case <-runCtx.Done():
			return fail(&LlmFailure{Error: "用户中断", Kind: KindAborted, Cause: CauseUser})
		case <-abortTicker.C:
			if hooks.ShouldAbort() {
				return fail(&LlmFailure{Error: "用户中断", Kind: KindAborted, Cause: CauseUser})
			}
		case <-timerCh:
			return fail(client.timeoutFailure(g, opts, true, startedAt))
		case task := <-taskCh:
			if task.err != nil {
				suffix, kind := client.classifyCallError(startTap, task.err)
				return fail(client.failed(startedAt, opts, suffix, kind, ""))
			}
			stream = task.result.Stream
		}
	}

	acc := &accumulator{tap: startTap}
	failFromChunk := func(err error) Outcome {
		suffix, kind := client.classifyCallError(startTap, err)
		return fail(client.failed(startedAt, opts, suffix, kind, ""))
	}

	for {
		select {
		case <-runCtx.Done():
			if msg := acc.abortedMessage(client.Resolved.Model); msg != nil {
				return Outcome{Message: msg, Notices: notices}
			}
			return fail(&LlmFailure{Error: "用户中断", Kind: KindAborted, Cause: CauseUser})
		case <-abortTicker.C:
			if hooks.ShouldAbort() {
				hooks.OnTick()
				if msg := acc.abortedMessage(client.Resolved.Model); msg != nil {
					return Outcome{Message: msg, Notices: notices}
				}
				return fail(&LlmFailure{Error: "用户中断", Kind: KindAborted, Cause: CauseUser})
			}
		case <-timerCh:
			return fail(client.timeoutFailure(g, opts, false, startedAt))
		case chunk, ok := <-stream:
			if !ok {
				acc.finalizeUsage()
				if acc.isTruncated() {
					return fail(client.failed(startedAt, opts, TruncationError(client.lineProtocol()), KindNetwork, ""))
				}
				msg := acc.toAssistantMessage(client.Resolved.Model)
				return Outcome{Message: &msg, Notices: notices}
			}
			if chunk.Type == provider.ChunkError {
				return failFromChunk(chunk.Error)
			}
			// Anthropic stop reasons that MoonBit classifies as Model errors
			// (message_delta flows through the tap before goai parses it, so
			// the raw reason is already recorded when the finish chunk lands).
			if chunk.Type == provider.ChunkStepFinish || chunk.Type == provider.ChunkFinish {
				if client.lineProtocol() == ProtocolAnthropicMessages {
					if f := anthropicStopFailure(startTap); f != nil {
						return fail(client.failed(startedAt, opts, f.Error, f.Kind, ""))
					}
				}
			}
			if acc.applyChunk(chunk) {
				// Only model events extend the idle deadline (#62).
				g.progressDdl = time.Now().Add(g.idle)
			}
			switch chunk.Type {
			case provider.ChunkText:
				hooks.OnContent(chunk.Text)
			case provider.ChunkReasoning:
				hooks.OnThinking(chunk.Text)
			}
			hooks.OnTick()
			timerCh, timer = timerC(timer, g.boundUntil())
		}
	}
}
