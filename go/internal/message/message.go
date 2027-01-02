// Package message ports core/message: the conversation message model (user /
// assistant / toolResult / system) plus the six-field usage accounting.
//
// One rule: messages is the history that goes to the model — it only ever
// holds final values. Streaming increments (llm.delta / tool.progress) never
// land here; they exist for rendering only.
//
// MoonBit spec: core/message/message.mbt (frozen baseline). Sum types become
// an interface + type switch (plan §3.1 phase 2).
package message

// ToolCall is one model-requested tool invocation. Arguments is a JSON
// object string; the kernel passes it through to provider and tool
// implementations without parsing it.
type ToolCall struct {
	ID        string
	Name      string
	Arguments string
}

// ContentKind discriminates content blocks (MoonBit's Content enum).
type ContentKind int

const (
	ContentText ContentKind = iota
	ContentThinking
	ContentToolCall
	ContentImage
)

// Content is one block of a message's content.
type Content struct {
	Kind  ContentKind
	Text  string   // ContentText / ContentThinking
	Call  ToolCall // ContentToolCall
	Image string   // ContentImage
}

// Convenience constructors for content blocks.
func TextContent(text string) Content     { return Content{Kind: ContentText, Text: text} }
func ThinkingContent(text string) Content { return Content{Kind: ContentThinking, Text: text} }
func ToolCallContent(call ToolCall) Content {
	return Content{Kind: ContentToolCall, Call: call}
}
func ImageContent(url string) Content { return Content{Kind: ContentImage, Image: url} }

// Usage is the six-field token accounting plus cost. Input EXCLUDES cache
// hits (gateway ledgers count them separately); output includes reasoning;
// reasoning is output's non-priced subset; total = input + cache_read +
// cache_creation + output is the context footprint of the call.
type Usage struct {
	Input         int64
	CacheRead     int64
	CacheCreation int64
	Output        int64
	Reasoning     int64
	Total         int64
	Cost          float64
}

// ZeroUsage is the all-zero usage.
func ZeroUsage() Usage { return Usage{} }

// AddUsage sums two usages component-wise (session accumulation, summary
// merging). All seven components add.
func AddUsage(a, b Usage) Usage {
	return Usage{
		Input:         a.Input + b.Input,
		CacheRead:     a.CacheRead + b.CacheRead,
		CacheCreation: a.CacheCreation + b.CacheCreation,
		Output:        a.Output + b.Output,
		Reasoning:     a.Reasoning + b.Reasoning,
		Total:         a.Total + b.Total,
		Cost:          a.Cost + b.Cost,
	}
}

// SubUsage computes "this call" from two cumulative snapshots; the caller
// guarantees b is a prefix of a.
func SubUsage(a, b Usage) Usage {
	return Usage{
		Input:         a.Input - b.Input,
		CacheRead:     a.CacheRead - b.CacheRead,
		CacheCreation: a.CacheCreation - b.CacheCreation,
		Output:        a.Output - b.Output,
		Reasoning:     a.Reasoning - b.Reasoning,
		Total:         a.Total - b.Total,
		Cost:          a.Cost - b.Cost,
	}
}

// IsZero reports the all-zero usage (token and cost).
func (u Usage) IsZero() bool {
	return u.Input == 0 && u.CacheRead == 0 && u.CacheCreation == 0 &&
		u.Output == 0 && u.Reasoning == 0 && u.Total == 0 && u.Cost == 0
}

// UserPart is a user message. With attachments, content mixes text / image
// blocks. CompactionSummary is a structural marker: this user message is a
// compaction summary, not something a human typed (markers over content
// sniffing: a user can type the exact same text by hand).
type UserPart struct {
	Content           []Content
	Timestamp         int64
	CompactionSummary bool
	// TokensBefore is the pre-compaction context size (summary messages
	// only; ordinary messages carry 0).
	TokensBefore int64
}

// AssistantPart is an assistant message. StopReason is a string ("stop" /
// "toolUse" / "aborted" / …) because providers disagree; the kernel only
// special-cases "aborted".
type AssistantPart struct {
	Content      []Content
	StopReason   string
	ErrorMessage string
	HasError     bool
	Usage        *Usage
	Timestamp    int64
}

// ToolResultPart is a tool result message. ToolCallID must pair with that
// ToolCall.ID — the only pairing the provider considers legal.
type ToolResultPart struct {
	ToolCallID string
	ToolName   string
	Content    []Content
	IsError    bool
	Timestamp  int64
}

// SystemPart is a mid-history system / developer message.
type SystemPart struct {
	Role      string
	Content   string
	Sections  []Section
	Source    string
	HasSource bool
	Timestamp int64
}

// Section is one key/value entry of a system message.
type Section struct {
	Key   string
	Value string
}

// MessageKind discriminates the four message kinds (MoonBit's Message enum).
type MessageKind int

const (
	KindUser MessageKind = iota
	KindAssistant
	KindToolResult
	KindSystem
)

// Message is one history entry. The payload fields are mutually exclusive by
// Kind; exactly one Part pointer is set.
type Message struct {
	Kind      MessageKind
	User      *UserPart
	Assistant *AssistantPart
	Result    *ToolResultPart
	System    *SystemPart
}

func UserMsg(part *UserPart) Message { return Message{Kind: KindUser, User: part} }
func AssistantMsg(part *AssistantPart) Message {
	return Message{Kind: KindAssistant, Assistant: part}
}
func ToolResultMsg(part *ToolResultPart) Message {
	return Message{Kind: KindToolResult, Result: part}
}
func SystemMsg(part *SystemPart) Message { return Message{Kind: KindSystem, System: part} }

// BlockText renders one content block as plain text (non-text blocks get a
// placeholder marker).
func BlockText(block Content) string {
	switch block.Kind {
	case ContentText, ContentThinking:
		return block.Text
	case ContentToolCall:
		return "[调用 " + block.Call.Name + "]"
	default:
		return "[image]"
	}
}

// ContentsText joins content blocks into human-readable text: text blocks
// are space-joined, empty blocks are skipped.
func ContentsText(blocks []Content) string {
	var parts []string
	for _, block := range blocks {
		text := BlockText(block)
		if text != "" {
			parts = append(parts, text)
		}
	}
	return joinSpace(parts)
}

func joinSpace(parts []string) string {
	out := ""
	for i, p := range parts {
		if i > 0 {
			out += " "
		}
		out += p
	}
	return out
}

// Content returns the message's content blocks (system messages: none).
func (m Message) Content() []Content {
	switch m.Kind {
	case KindUser:
		return m.User.Content
	case KindAssistant:
		return m.Assistant.Content
	case KindToolResult:
		return m.Result.Content
	default:
		return nil
	}
}

// Text is the message's plain-text form (rendering / node labels).
func (m Message) Text() string {
	if m.Kind == KindSystem {
		return m.System.Content
	}
	return ContentsText(m.Content())
}

// Role is the message role (same values as pi-ai's role).
func (m Message) Role() string {
	switch m.Kind {
	case KindUser:
		return "user"
	case KindAssistant:
		return "assistant"
	case KindToolResult:
		return "toolResult"
	default:
		return "system"
	}
}

// Timestamp is the message time.
func (m Message) Timestamp() int64 {
	switch m.Kind {
	case KindUser:
		return m.User.Timestamp
	case KindAssistant:
		return m.Assistant.Timestamp
	case KindToolResult:
		return m.Result.Timestamp
	default:
		return m.System.Timestamp
	}
}

// ToolCalls extracts the tool calls of an assistant part (in order).
func (p *AssistantPart) ToolCalls() []ToolCall {
	var calls []ToolCall
	for _, block := range p.Content {
		if block.Kind == ContentToolCall {
			calls = append(calls, block.Call)
		}
	}
	return calls
}

// ToolCalls returns the message's tool calls; non-assistant messages have none.
func (m Message) ToolCalls() []ToolCall {
	if m.Kind == KindAssistant {
		return m.Assistant.ToolCalls()
	}
	return nil
}

// ToolResultID is the call id a toolResult message pairs with; other kinds
// have none (second return false).
func (m Message) ToolResultID() (string, bool) {
	if m.Kind == KindToolResult {
		return m.Result.ToolCallID, true
	}
	return "", false
}

// UserTextMessage builds a plain-text user message.
func UserTextMessage(text string, timestamp int64) Message {
	return UserMsg(&UserPart{
		Content:   []Content{TextContent(text)},
		Timestamp: timestamp,
	})
}

// AssistantTextMessage builds a plain-text assistant message.
func AssistantTextMessage(text string, stopReason string, timestamp int64) Message {
	return AssistantMsg(&AssistantPart{
		Content:    []Content{TextContent(text)},
		StopReason: stopReason,
		Timestamp:  timestamp,
	})
}

// ToolResultTextMessage builds a plain-text tool result message.
func ToolResultTextMessage(call ToolCall, text string, isError bool, timestamp int64) Message {
	return ToolResultMsg(&ToolResultPart{
		ToolCallID: call.ID,
		ToolName:   call.Name,
		Content:    []Content{TextContent(text)},
		IsError:    isError,
		Timestamp:  timestamp,
	})
}
