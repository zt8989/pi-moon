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

// usageTap records the latest non-zero Anthropic usage fields seen in
// message_delta frames. Writes happen on body reads inside goai's parse
// goroutine; the stream consumer reads the snapshot after the chunk channel
// closed, which happens after the last body read — the channel handoff gives
// the happens-before, the mutex guards the field updates themselves.
type usageTap struct {
	mu    sync.Mutex
	final anthropicUsageBeat
	seen  bool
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
		Type  string              `json:"type"`
		Usage *anthropicUsageBeat `json:"usage"`
	}
	if json.Unmarshal([]byte(payload), &frame) != nil || frame.Usage == nil {
		return
	}
	if frame.Type == "message_delta" {
		t.tap.record(*frame.Usage)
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

// newUsageTapRoundTripper wraps the transport: every response body is tapped
// (non-SSE bodies simply produce no matching data lines); bytes pass through
// untouched.
func newUsageTapRoundTripper(inner http.RoundTripper, tap *usageTap) http.RoundTripper {
	if inner == nil {
		inner = http.DefaultTransport
	}
	return roundTripperFunc(func(req *http.Request) (*http.Response, error) {
		resp, err := inner.RoundTrip(req)
		if err != nil || resp == nil || resp.Body == nil {
			return resp, err
		}
		resp.Body = &tapResponse{
			ReadCloser: resp.Body,
			tap:        tap,
			state:      &tapLineState{},
		}
		return resp, nil
	})
}
