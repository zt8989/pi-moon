package provider

import (
	"bytes"
	"encoding/json"
	"io"
	"net/http"
	"sync"
)

// sse_tap.go: application-layer bypass for a goai v0.11.0 gap on the
// Anthropic line. Its stream parser reads input/cache counters from
// message_start only; message_delta's second beat (the authoritative final
// usage) is dropped. MoonBit's accumulator merges both beats field-by-field
// (non-zero replaces), and the usage contract — golden corpus included —
// needs that merge. Rather than patching the dependency (forbidden), the
// wrapper installs a pass-through RoundTripper via goai's public
// WithHTTPClient option and parses the usage beats as the SSE bytes flow
// through. Nothing is buffered or modified; the upstream body is delivered
// untouched.

type anthropicUsageBeat struct {
	Input      int64 `json:"input_tokens"`
	CacheRead  int64 `json:"cache_read_input_tokens"`
	CacheWrite int64 `json:"cache_creation_input_tokens"`
}

// usageTap records what goai's stream parser drops but the MoonBit contract
// needs: the message_delta usage second beat, the message_delta raw
// stop_reason (refusal / model_context_window_exceeded are folded by goai
// into content-filter / length finishes), and the HTTP status code (goai's
// overflow error carries no status, so the "http N:" wording needs it).
// Writes happen on body reads inside goai's parse goroutine; the stream
// consumer reads snapshots after the chunk channel closed or handed over a
// chunk — the channel handoff gives the happens-before, the mutex guards the
// field updates themselves.
type usageTap struct {
	mu         sync.Mutex
	final      anthropicUsageBeat
	seen       bool
	stopReason string
	status     int
}

func (t *usageTap) record(beat anthropicUsageBeat) {
	t.mu.Lock()
	defer t.mu.Unlock()
	if beat.Input != 0 {
		t.final.Input = beat.Input
	}
	if beat.CacheRead != 0 {
		t.final.CacheRead = beat.CacheRead
	}
	if beat.CacheWrite != 0 {
		t.final.CacheWrite = beat.CacheWrite
	}
	t.seen = true
}

func (t *usageTap) recordStopReason(reason string) {
	t.mu.Lock()
	defer t.mu.Unlock()
	t.stopReason = reason
}

func (t *usageTap) recordStatus(code int) {
	t.mu.Lock()
	defer t.mu.Unlock()
	t.status = code
}

// stopReasonOf returns the last message_delta stop_reason seen ("" = none).
func (t *usageTap) stopReasonOf() string {
	t.mu.Lock()
	defer t.mu.Unlock()
	return t.stopReason
}

// statusOf returns the recorded HTTP status code (0 = unknown).
func (t *usageTap) statusOf() int {
	t.mu.Lock()
	defer t.mu.Unlock()
	return t.status
}

// mergeInto applies the recorded second beat over goai's parsed usage with
// the accumulator's rule: a non-zero incoming field replaces.
func (t *usageTap) mergeInto(usage *anthropicUsageBeat) {
	t.mu.Lock()
	defer t.mu.Unlock()
	if !t.seen {
		return
	}
	if t.final.Input != 0 {
		usage.Input = t.final.Input
	}
	if t.final.CacheRead != 0 {
		usage.CacheRead = t.final.CacheRead
	}
	if t.final.CacheWrite != 0 {
		usage.CacheWrite = t.final.CacheWrite
	}
}

type tapLineState struct {
	rest bytes.Buffer
}

type tapResponse struct {
	io.ReadCloser
	tap   *usageTap
	state *tapLineState
}

// feedLine parses one SSE line; data lines carrying a message_delta usage get
// recorded. Parse failures are silently ignored: the tap must never disturb
// the stream, goai remains the primary parser.
func (t *tapResponse) feedLine(line []byte) {
	rest, ok := bytes.CutPrefix(bytes.TrimSpace(line), []byte("data:"))
	if !ok {
		return
	}
	payload := string(bytes.TrimSpace(rest))
	if payload == "" || payload == "[DONE]" {
		return
	}
	var frame struct {
		Type  string `json:"type"`
		Delta struct {
			StopReason string `json:"stop_reason"`
		} `json:"delta"`
		Usage *anthropicUsageBeat `json:"usage"`
	}
	if json.Unmarshal([]byte(payload), &frame) != nil {
		return
	}
	if frame.Type == "message_delta" {
		if frame.Usage != nil {
			t.tap.record(*frame.Usage)
		}
		if frame.Delta.StopReason != "" {
			t.tap.recordStopReason(frame.Delta.StopReason)
		}
	}
}

// Read hands bytes through unchanged, feeding a line splitter along the way
// (a split line is buffered until its remainder arrives).
func (t *tapResponse) Read(p []byte) (int, error) {
	n, err := t.ReadCloser.Read(p)
	if n > 0 {
		chunk := p[:n]
		for len(chunk) > 0 {
			idx := bytes.IndexByte(chunk, '\n')
			if idx < 0 {
				t.state.rest.Write(chunk)
				break
			}
			line := chunk[:idx]
			chunk = chunk[idx+1:]
			if t.state.rest.Len() > 0 {
				t.state.rest.Write(line)
				line = t.state.rest.Bytes()
			}
			t.feedLine(line)
			t.state.rest.Reset()
		}
	}
	return n, err
}

type roundTripperFunc func(*http.Request) (*http.Response, error)

func (f roundTripperFunc) RoundTrip(req *http.Request) (*http.Response, error) {
	return f(req)
}

// newUsageTapRoundTripper wraps the transport: every response's status is
// recorded and every body is tapped (non-SSE bodies simply produce no
// matching data lines); bytes pass through untouched.
func newUsageTapRoundTripper(inner http.RoundTripper, tap *usageTap) http.RoundTripper {
	if inner == nil {
		inner = http.DefaultTransport
	}
	return roundTripperFunc(func(req *http.Request) (*http.Response, error) {
		resp, err := inner.RoundTrip(req)
		if err != nil || resp == nil || resp.Body == nil {
			return resp, err
		}
		tap.recordStatus(resp.StatusCode)
		resp.Body = &tapResponse{
			ReadCloser: resp.Body,
			tap:        tap,
			state:      &tapLineState{},
		}
		return resp, nil
	})
}
