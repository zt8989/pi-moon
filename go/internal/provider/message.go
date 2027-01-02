package provider

// Chat-message types on the provider surface. The kernel port (phase 2) owns
// the full message model; phase 1 freezes the narrow shape the provider
// consumes and produces, mirroring core/message's wire-relevant fields so the
// mapping stays one-to-one.

// Role discriminates a history message, mirroring core/message's four kinds.
// RoleSystem mid-history folds per protocol (in place on the OpenAI line,
// into the system array on the Anthropic line).
type Role string

const (
	RoleUser       Role = "user"
	RoleAssistant  Role = "assistant"
	RoleSystem     Role = "system"
	RoleToolResult Role = "toolResult"
)

// Stop reasons on the assistant part. `toolUse` and `stop`/`length` follow the
// accumulator's mapping; `aborted` marks the partial message kept when the
// user interrupts mid-stream.
const (
	StopToolUse = "toolUse"
	StopStop    = "stop"
	StopLength  = "length"
	StopAborted = "aborted"
)

// ToolCall is one model-requested tool invocation. Arguments is a JSON object
// string; empty arguments are normalized to "{}" when assembling.
type ToolCall struct {
	ID        string
	Name      string
	Arguments string
}

// ToolResult is the outcome side of a tool call (core/message ToolResultPart).
// IsError rides along on the Anthropic wire as the tool_result block's
// is_error field; the OpenAI line has no such field (MoonBit parity).
type ToolResult struct {
	ToolCallID string
	ToolName   string
	Content    string
	IsError    bool
}

type BlockKind string

const (
	BlockText     BlockKind = "text"
	BlockThinking BlockKind = "thinking"
	BlockToolCall BlockKind = "toolCall"
	BlockImage    BlockKind = "image"
)

// Block is one content item of a user/assistant message.
type Block struct {
	Kind  BlockKind
	Text  string // BlockText / BlockThinking
	URL   string // BlockImage
	Call  ToolCall
	IsErr bool
}

// TextBlock, ThinkingBlock, ToolCallBlock and ImageBlock are shorthands for
// building histories in tests and callers.
func TextBlock(text string) Block     { return Block{Kind: BlockText, Text: text} }
func ThinkingBlock(text string) Block { return Block{Kind: BlockThinking, Text: text} }
func ToolCallBlock(call ToolCall) Block {
	return Block{Kind: BlockToolCall, Call: call}
}
func ImageBlock(url string) Block { return Block{Kind: BlockImage, URL: url} }

// ChatMessage is one history entry. RoleToolResult messages carry exactly one
// result in Result (the kernel invariant: every toolCall gets a result).
type ChatMessage struct {
	Role   Role
	Blocks []Block
	Result ToolResult
}

// UserMessage, AssistantMsg and ToolResultMsg build history entries.
func UserMessage(blocks ...Block) ChatMessage {
	return ChatMessage{Role: RoleUser, Blocks: blocks}
}

func AssistantMsg(blocks ...Block) ChatMessage {
	return ChatMessage{Role: RoleAssistant, Blocks: blocks}
}

func SystemMsg(blocks ...Block) ChatMessage {
	return ChatMessage{Role: RoleSystem, Blocks: blocks}
}

func ToolResultMsg(result ToolResult) ChatMessage {
	return ChatMessage{Role: RoleToolResult, Result: result}
}

// AssistantMessage is what a completed call hands back to the kernel: content
// blocks (thinking, text, tool calls in emission order), the stop reason and
// the six-field usage of this call.
type AssistantMessage struct {
	Blocks     []Block
	StopReason string
	Usage      Usage
}

// ToolCalls extracts the tool calls from an assistant message.
func (m *AssistantMessage) ToolCalls() []ToolCall {
	var calls []ToolCall
	for _, b := range m.Blocks {
		if b.Kind == BlockToolCall {
			calls = append(calls, b.Call)
		}
	}
	return calls
}

// Text concatenates the text blocks (no separator), mirroring the kernel's
// contents_text.
func (m *AssistantMessage) Text() string {
	out := ""
	for _, b := range m.Blocks {
		if b.Kind == BlockText {
			out += b.Text
		}
	}
	return out
}

// Thinking concatenates the thinking blocks.
func (m *AssistantMessage) Thinking() string {
	out := ""
	for _, b := range m.Blocks {
		if b.Kind == BlockThinking {
			out += b.Text
		}
	}
	return out
}

// PromptToolDefinition declares one tool to the model (core/action's prompt
// tool shape). Parameters is a JSON Schema object string; empty means an
// empty object on the wire.
type PromptToolDefinition struct {
	Name        string
	Description string
	Parameters  string
}

// ChatRequest is one conversational round: the frozen system head plus the
// replayed history. The unattended tail note is appended per call by the
// effect (hooks.Unattended), never stored here.
type ChatRequest struct {
	System   string
	Messages []ChatMessage
	Tools    []PromptToolDefinition
}
