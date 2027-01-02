package provider

import (
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strings"
)

// pi-shaped config: models.json / auth.json / settings.json (§4.2 C1). The
// MoonBit tree (core/provider/config.mbt) is the behavior spec; parsing
// tolerates the legacy shapes and collects diagnostics instead of failing on
// the first oddity.

// ModelCompat is the per-model compatibility table consumed by the compat
// injection layer. Field names and defaults follow MoonBit's ModelCompat.
type ModelCompat struct {
	// ThinkingFormat: openai / deepseek / qwen / zai / openrouter / together /
	// string-thinking; empty means guess from provider name + baseUrl.
	ThinkingFormat string
	// MaxTokensField: "max_tokens" (default) or "max_completion_tokens".
	MaxTokensField string
	// SupportsReasoningEffort gates the reasoning_effort parameter.
	SupportsReasoningEffort bool
	// SupportsUsageInStreaming gates stream_options.include_usage (OpenAI
	// line sends it unconditionally under goai — known boundary, X12).
	SupportsUsageInStreaming bool
	// RequiresReasoningContent: DeepSeek-style assistant history must carry
	// reasoning_content. Thinking history is replayed as reasoning parts;
	// goai's openai.Chat does not serialize them (X12), noted as diagnostic.
	RequiresReasoningContent bool
	// SupportsDeveloperRole is accepted but degrades to system messages:
	// goai has no developer role (registered difference).
	SupportsDeveloperRole bool
	// RequiresToolResultName is kept as a config knob but no longer takes
	// effect on the OpenAI line (no body transformer, X12) — diagnostic.
	RequiresToolResultName bool
	// ForceAdaptiveThinking: Anthropic new models reject budget thinking;
	// {type:"adaptive"} + output_config.effort is their switch.
	ForceAdaptiveThinking bool
}

// PiModelInfo is one model entry resolved from models.json.
type PiModelInfo struct {
	ID            string
	Name          string
	API           string
	BaseURL       string // per-model override of the provider's baseUrl
	Reasoning     bool
	ContextWindow int
	MaxTokens     int // 0 = unset
	// ThinkingLevelMap: level → provider string; a key present with an empty
	// value means "this level is not supported" (explicit null in JSON).
	ThinkingLevelMap map[string]string
	// Missing map keys fall back to the raw level.
	HasThinkingLevelMap bool
	CostInput           float64
	CostOutput          float64
	// Cache unit prices (USD / M tokens). Missing keys fall back to
	// CostInput (better to over-report); explicit 0 = free (pi's rule).
	CostCacheRead  float64
	CostCacheWrite float64
	Compat         ModelCompat
	// Headers merge verbatim into every request (same-name overrides the
	// protocol default header).
	Headers map[string]string
}

// PiProviderInfo is one provider entry from models.json.
type PiProviderInfo struct {
	Name    string
	BaseURL string
	API     string
	APIKey  string // models.json apiKey: highest-priority stored credential
	Models  []PiModelInfo
}

// PiConfig is the resolved view of the three pi config files. Missing files
// are not errors — defaults carry the run.
type PiConfig struct {
	Providers            []PiProviderInfo
	DefaultProvider      string
	DefaultModel         string
	DefaultThinkingLevel string
	Auth                 map[string]string // provider → api key (auth.json)
	Env                  map[string]string
	AgentDir             string
	// Diagnostics: problems met while reading config (bad JSON, unreadable
	// file…). Missing files are not listed — that is not an error.
	Diagnostics []string
}

// DefaultThinkingLevelConst mirrors MoonBit's "off" default.
const DefaultThinkingLevel = "off"

// DefaultMaxTokens backs custom models whose catalog entry has no maxTokens
// (Anthropic Messages requires the field; about one medium answer).
const DefaultMaxTokens = 8192

// ConfigError is a Resolve failure; the message wording follows MoonBit's
// ProviderError::to_string exactly.
type ConfigError struct {
	Code    string // unknown_provider / unknown_model / unsupported_api / missing_base_url / config
	Message string
}

func (e *ConfigError) Error() string { return e.Message }

func errUnknownProvider(name string) *ConfigError {
	return &ConfigError{Code: "unknown_provider",
		Message: "unknown provider `" + name +
			"`: not in models.json and not a built-in OpenAI-compatible provider"}
}

func errUnknownModel(provider, model string) *ConfigError {
	return &ConfigError{Code: "unknown_model",
		Message: "unknown model `" + model + "` for provider `" + provider + "`"}
}

func errUnsupportedAPI(api, provider string) *ConfigError {
	return &ConfigError{Code: "unsupported_api",
		Message: "provider `" + provider + "` uses api `" + api +
			"`; this port speaks `openai-completions` and `anthropic-messages`"}
}

func errMissingBaseURL(provider string) *ConfigError {
	return &ConfigError{Code: "missing_base_url",
		Message: "provider `" + provider + "` has no baseUrl (set it in models.json)"}
}

// ─── small JSON helpers: safe value extraction, pi-schema strictness ───

func fieldString(obj map[string]any, key string) (string, bool) {
	v, ok := obj[key].(string)
	return v, ok
}

// fieldStringOr is fieldString for struct literals: absent / non-string → "".
func fieldStringOr(obj map[string]any, key string) string {
	v, _ := obj[key].(string)
	return v
}

func fieldBool(obj map[string]any, key string, fallback bool) bool {
	if v, ok := obj[key].(bool); ok {
		return v
	}
	return fallback
}

func fieldInt(obj map[string]any, key string, fallback int) int {
	if v, ok := obj[key].(float64); ok {
		return int(v)
	}
	return fallback
}

func fieldFloat(obj map[string]any, key string, fallback float64) float64 {
	if v, ok := obj[key].(float64); ok {
		return v
	}
	return fallback
}

func fieldObject(obj map[string]any, key string) (map[string]any, bool) {
	v, ok := obj[key].(map[string]any)
	return v, ok
}

func fieldStringArray(obj map[string]any, key string) ([]string, bool) {
	arr, ok := obj[key].([]any)
	if !ok {
		return nil, false
	}
	out := make([]string, 0, len(arr))
	for _, item := range arr {
		if s, ok := item.(string); ok {
			out = append(out, s)
		}
	}
	return out, true
}

// ─── compat inference (same direction as pi-ai's detectCompat, only the
// knobs this kernel consumes) ───

func containsAny(text string, needles []string) bool {
	for _, n := range needles {
		if strings.Contains(text, n) {
			return true
		}
	}
	return false
}

func detectThinkingFormat(provider, baseURL string) string {
	probe := strings.ToLower(provider) + " " + strings.ToLower(baseURL)
	switch {
	case containsAny(probe, []string{"deepseek"}):
		return "deepseek"
	case containsAny(probe, []string{"dashscope", "aliyuncs", "qwen"}):
		return "qwen"
	case containsAny(probe, []string{"openrouter"}):
		return "openrouter"
	case containsAny(probe, []string{"bigmodel", "zai", "zhipu"}):
		return "zai"
	case containsAny(probe, []string{"together"}):
		return "together"
	default:
		return "openai"
	}
}

func parseCompat(provider, baseURL string, obj map[string]any) ModelCompat {
	compat, _ := fieldObject(obj, "compat")
	probe := strings.ToLower(provider) + " " + strings.ToLower(baseURL)
	detectedEffort := !containsAny(probe, []string{"zai", "bigmodel", "moonshot", "together"})

	format, ok := fieldString(compat, "thinkingFormat")
	if !ok {
		format = detectThinkingFormat(provider, baseURL)
	}
	maxTokensField, ok := fieldString(compat, "maxTokensField")
	if !ok {
		maxTokensField = "max_tokens"
	}
	return ModelCompat{
		ThinkingFormat:           format,
		MaxTokensField:           maxTokensField,
		SupportsReasoningEffort:  fieldBool(compat, "supportsReasoningEffort", detectedEffort),
		SupportsUsageInStreaming: fieldBool(compat, "supportsUsageInStreaming", true),
		RequiresReasoningContent: fieldBool(compat, "requiresReasoningContentOnAssistantMessages", false),
		SupportsDeveloperRole:    fieldBool(compat, "supportsDeveloperRole", false),
		RequiresToolResultName:   fieldBool(compat, "requiresToolResultName", false),
		ForceAdaptiveThinking:    fieldBool(compat, "forceAdaptiveThinking", false),
	}
}

func parseThinkingLevelMap(obj map[string]any) (map[string]string, bool) {
	levels, ok := fieldObject(obj, "thinkingLevelMap")
	if !ok {
		return nil, false
	}
	out := make(map[string]string, len(levels))
	for key, value := range levels {
		// String values map the level; null maps to "" meaning "this level
		// is not supported" (explicit null stays distinct from "no mapping").
		if s, ok := value.(string); ok {
			out[key] = s
		} else if value == nil {
			out[key] = ""
		}
	}
	return out, true
}

// parseHeaders collects model-level headers; string values only.
func parseHeaders(obj map[string]any) map[string]string {
	headers, ok := fieldObject(obj, "headers")
	if !ok {
		return nil
	}
	var out map[string]string
	for key, value := range headers {
		if s, ok := value.(string); ok {
			if out == nil {
				out = make(map[string]string)
			}
			out[key] = s
		}
	}
	return out
}

// ─── ordered JSON: MoonBit's Map preserves object key order, and provider /
// model order is observable ("the only provider", "the first model",
// --list-models). encoding/json into maps loses order, so the config files
// are read through a token decoder that keeps it. Field lookups still go
// through the plain map helpers; only iteration order comes from the tree.

type jsonNode struct {
	kind    byte // 'o' object, 'a' array, 's' string, 'n' number, 'b' bool, 'z' null
	str     string
	num     float64
	boolean bool
	keys    []string
	vals    []jsonNode
}

func decodeOrdered(raw []byte) (jsonNode, error) {
	dec := json.NewDecoder(strings.NewReader(string(raw)))
	dec.UseNumber()
	return decodeNode(dec)
}

func decodeNode(dec *json.Decoder) (jsonNode, error) {
	tok, err := dec.Token()
	if err != nil {
		return jsonNode{}, err
	}
	switch t := tok.(type) {
	case json.Delim:
		switch t {
		case '{':
			n := jsonNode{kind: 'o'}
			for dec.More() {
				keyTok, err := dec.Token()
				if err != nil {
					return jsonNode{}, err
				}
				key, _ := keyTok.(string)
				val, err := decodeNode(dec)
				if err != nil {
					return jsonNode{}, err
				}
				n.keys = append(n.keys, key)
				n.vals = append(n.vals, val)
			}
			if _, err := dec.Token(); err != nil { // consume '}'
				return jsonNode{}, err
			}
			return n, nil
		case '[':
			n := jsonNode{kind: 'a'}
			for dec.More() {
				val, err := decodeNode(dec)
				if err != nil {
					return jsonNode{}, err
				}
				n.vals = append(n.vals, val)
			}
			if _, err := dec.Token(); err != nil { // consume ']'
				return jsonNode{}, err
			}
			return n, nil
		default:
			return jsonNode{}, fmt.Errorf("unexpected delimiter %v", t)
		}
	case string:
		return jsonNode{kind: 's', str: t}, nil
	case json.Number:
		f, _ := t.Float64()
		return jsonNode{kind: 'n', num: f}, nil
	case bool:
		return jsonNode{kind: 'b', boolean: t}, nil
	default:
		return jsonNode{kind: 'z'}, nil
	}
}

func (n jsonNode) toAny() any {
	switch n.kind {
	case 'o':
		out := make(map[string]any, len(n.keys))
		for i, k := range n.keys {
			out[k] = n.vals[i].toAny()
		}
		return out
	case 'a':
		out := make([]any, 0, len(n.vals))
		for i := range n.vals {
			out = append(out, n.vals[i].toAny())
		}
		return out
	case 's':
		return n.str
	case 'n':
		return n.num
	case 'b':
		return n.boolean
	default:
		return nil
	}
}

func (n jsonNode) object() (map[string]any, bool) {
	if n.kind != 'o' {
		return nil, false
	}
	return n.toAny().(map[string]any), true
}

func parseModel(provider, providerBaseURL, providerAPI, fallbackID string, obj map[string]any) PiModelInfo {
	// MoonBit semantics: an explicit string (including "") wins; only an
	// absent key falls back.
	id, ok := fieldString(obj, "id")
	if !ok {
		id = fallbackID
	}
	name, ok := fieldString(obj, "name")
	if !ok {
		name = id
	}
	api, ok := fieldString(obj, "api")
	if !ok || api == "" {
		api = providerAPI
	}
	cost, _ := fieldObject(obj, "cost")
	costInput := fieldFloat(cost, "input", 0)
	costOutput := fieldFloat(cost, "output", 0)

	model := PiModelInfo{
		ID:               id,
		Name:             name,
		API:              api,
		Reasoning:        fieldBool(obj, "reasoning", false),
		ContextWindow:    fieldInt(obj, "contextWindow", 0),
		MaxTokens:        fieldInt(obj, "maxTokens", 0),
		ThinkingLevelMap: map[string]string{},
		CostInput:        costInput,
		CostOutput:       costOutput,
		CostCacheRead:    fieldFloat(cost, "cacheRead", costInput),
		CostCacheWrite:   fieldFloat(cost, "cacheWrite", costInput),
		Compat:           parseCompat(provider, providerBaseURL, obj),
	}
	if baseURL, ok := fieldString(obj, "baseUrl"); ok {
		model.BaseURL = baseURL
	}
	if m, ok := parseThinkingLevelMap(obj); ok {
		model.ThinkingLevelMap = m
		model.HasThinkingLevelMap = true
	}
	if h := parseHeaders(obj); h != nil {
		model.Headers = h
	}
	return model
}

// parseModels walks the models value in document order: array shape first,
// then the legacy { "<id>": {...} } object shape.
func parseModelsNode(provider, baseURL, providerAPI string, node jsonNode) []PiModelInfo {
	var models []PiModelInfo
	switch node.kind {
	case 'a':
		for _, item := range node.vals {
			if obj, ok := item.object(); ok {
				models = append(models, parseModel(provider, baseURL, providerAPI, "", obj))
			}
		}
	case 'o':
		for i, id := range node.keys {
			if obj, ok := node.vals[i].object(); ok {
				models = append(models, parseModel(provider, baseURL, providerAPI, id, obj))
			}
		}
	}
	return models
}

func parseProvider(name string, obj map[string]any, modelsNode jsonNode) PiProviderInfo {
	baseURL, _ := fieldString(obj, "baseUrl")
	api, ok := fieldString(obj, "api")
	if !ok || api == "" {
		api = "openai-completions"
	}
	apiKey, _ := fieldString(obj, "apiKey")
	return PiProviderInfo{
		Name:    name,
		BaseURL: baseURL,
		API:     api,
		APIKey:  apiKey,
		Models:  parseModelsNode(name, baseURL, api, modelsNode),
	}
}

// parseProviders reads both documented shapes ({"providers": {...}} wrapper
// or the root object itself) preserving entry order. raw == nil (missing or
// invalid file) yields no providers and no double diagnostics — readJSONFile
// already reported parse problems.
func parseProviders(raw []byte) ([]PiProviderInfo, error) {
	if raw == nil {
		return nil, nil
	}
	root, err := decodeOrdered(raw)
	if err != nil {
		return nil, err
	}
	table := root
	// Current shape: { "providers": { "<name>": {...} } }; the legacy shape
	// is the root object itself — read both.
	if root.kind == 'o' {
		for i, key := range root.keys {
			if key == "providers" && root.vals[i].kind == 'o' {
				table = root.vals[i]
				break
			}
		}
	}
	var providers []PiProviderInfo
	if table.kind != 'o' {
		return providers, nil
	}
	for i, name := range table.keys {
		if obj, ok := table.vals[i].object(); ok {
			// Legacy root objects may mix scalars (version…) in; entries with
			// object values only.
			modelsNode := jsonNode{}
			for j, key := range table.vals[i].keys {
				if key == "models" {
					modelsNode = table.vals[i].vals[j]
					break
				}
			}
			providers = append(providers, parseProvider(name, obj, modelsNode))
		}
	}
	return providers, nil
}

func parseAuth(raw []byte) map[string]string {
	if raw == nil {
		return nil
	}
	var root map[string]any
	if err := json.Unmarshal(raw, &root); err != nil {
		return nil
	}
	out := make(map[string]string)
	for name, value := range root {
		switch v := value.(type) {
		case map[string]any:
			if key, ok := fieldString(v, "key"); ok {
				out[name] = key
			}
		case string:
			out[name] = v
		}
	}
	return out
}

// ─── agent dir resolution ───

func trimTrailingSlashPath(path string) string {
	if len(path) > 1 && (strings.HasSuffix(path, "/") || strings.HasSuffix(path, "\\")) {
		return path[:len(path)-1]
	}
	return path
}

// ResolveAgentDir picks the pi-moon config root: PI_MOON_AGENT_DIR >
// PI_CODING_AGENT_DIR (compat) > ~/.pi-moon/agent (USERPROFILE > HOME).
func ResolveAgentDir(env func(string) (string, bool)) string {
	for _, key := range []string{"PI_MOON_AGENT_DIR", "PI_CODING_AGENT_DIR"} {
		if dir, ok := env(key); ok && dir != "" {
			return trimTrailingSlashPath(dir)
		}
	}
	home, ok := env("USERPROFILE")
	if !ok || home == "" {
		home, ok = env("HOME")
	}
	if !ok || home == "" {
		home = "."
	}
	return trimTrailingSlashPath(home) + "/.pi-moon/agent"
}

func readJSONFile(path string, diagnostics *[]string) []byte {
	raw, err := os.ReadFile(path)
	if err != nil {
		if !os.IsNotExist(err) {
			*diagnostics = append(*diagnostics, path+": "+err.Error())
		}
		return nil
	}
	// Validate JSON here so parse errors surface once, at load time.
	var v any
	if err := json.Unmarshal(raw, &v); err != nil {
		*diagnostics = append(*diagnostics, path+": invalid JSON: "+err.Error())
		return nil
	}
	return raw
}

// LoadPiConfig reads the config from the real environment (production
// entry); LoadPiConfigWithEnv injects an environment map for tests. Missing
// files are fine: settings fall back to defaults, and models can come from
// the built-in provider table alone. When agentDir is empty it is resolved
// from the environment (ResolveAgentDir), and a missing directory is created
// on first start (everything inside then reads as defaults).
func LoadPiConfig(agentDir string) *PiConfig {
	envMap := make(map[string]string)
	for _, key := range os.Environ() {
		if i := strings.IndexByte(key, '='); i > 0 {
			envMap[key[:i]] = key[i+1:]
		}
	}
	return LoadPiConfigWithEnv(agentDir, envMap)
}

// LoadPiConfigWithEnv reads the three pi config files from agentDir against
// the given environment view. Missing files are fine: settings fall back to
// defaults, and models can come from the built-in provider table alone.
// When agentDir is empty it is resolved from the environment
// (ResolveAgentDir), and a missing directory is created on first start
// (everything inside then reads as defaults).
func LoadPiConfigWithEnv(agentDir string, envMap map[string]string) *PiConfig {
	env := func(key string) (string, bool) {
		v, ok := envMap[key]
		return v, ok
	}
	if agentDir == "" {
		agentDir = ResolveAgentDir(env)
	} else {
		agentDir = trimTrailingSlashPath(agentDir)
	}
	var diagnostics []string
	if _, err := os.Stat(agentDir); os.IsNotExist(err) {
		if err := os.MkdirAll(agentDir, 0o755); err != nil {
			diagnostics = append(diagnostics, "无法创建配置目录 "+agentDir+"："+err.Error())
		}
	}

	var providersRaw, authRaw, settingsRaw []byte
	if raw := readJSONFile(filepath.Join(agentDir, "models.json"), &diagnostics); raw != nil {
		providersRaw = raw
	}
	if raw := readJSONFile(filepath.Join(agentDir, "auth.json"), &diagnostics); raw != nil {
		authRaw = raw
	}
	if raw := readJSONFile(filepath.Join(agentDir, "settings.json"), &diagnostics); raw != nil {
		settingsRaw = raw
	}

	providers, err := parseProviders(providersRaw)
	if err != nil {
		diagnostics = append(diagnostics, filepath.Join(agentDir, "models.json")+": invalid JSON: "+err.Error())
	}

	envMapCopy := make(map[string]string, len(envMap))
	for k, v := range envMap {
		envMapCopy[k] = v
	}

	settings := map[string]any{}
	if len(settingsRaw) > 0 {
		if err := json.Unmarshal(settingsRaw, &settings); err != nil {
			settings = map[string]any{}
		}
	}

	defaultThinking := DefaultThinkingLevel
	if v, ok := fieldString(settings, "defaultThinkingLevel"); ok && v != "" {
		defaultThinking = v
	}

	return &PiConfig{
		Providers:            providers,
		DefaultProvider:      fieldStringOr(settings, "defaultProvider"),
		DefaultModel:         fieldStringOr(settings, "defaultModel"),
		DefaultThinkingLevel: defaultThinking,
		Auth:                 parseAuth(authRaw),
		Env:                  envMapCopy,
		AgentDir:             agentDir,
		Diagnostics:          diagnostics,
	}
}

// ─── built-in providers (OpenAI-compatible ones plus the Anthropic line) ───

func builtinBaseURL(name string) (string, bool) {
	switch name {
	case "openai":
		return "https://api.openai.com/v1", true
	case "anthropic":
		return "https://api.anthropic.com", true
	case "deepseek":
		return "https://api.deepseek.com/v1", true
	case "openrouter":
		return "https://openrouter.ai/api/v1", true
	case "groq":
		return "https://api.groq.com/openai/v1", true
	case "mistral":
		return "https://api.mistral.ai/v1", true
	case "xai":
		return "https://api.x.ai/v1", true
	case "together":
		return "https://api.together.xyz/v1", true
	case "moonshot":
		return "https://api.moonshot.cn/v1", true
	case "zhipu":
		return "https://open.bigmodel.cn/api/paas/v4", true
	// z.ai international and bigmodel domestic coding endpoints.
	case "zai":
		return "https://api.z.ai/api/coding/paas/v4", true
	case "zai-coding-cn":
		return "https://open.bigmodel.cn/api/coding/paas/v4", true
	case "dashscope", "qwen":
		return "https://dashscope.aliyuncs.com/compatible-mode/v1", true
	case "ollama":
		return "http://127.0.0.1:11434/v1", true
	default:
		return "", false
	}
}

// builtinAPI: anthropic speaks anthropic-messages, everything else is
// OpenAI-compatible.
func builtinAPI(name string) string {
	if name == "anthropic" {
		return "anthropic-messages"
	}
	return "openai-completions"
}

// ProviderEnvKey maps a provider name to its credential env var:
// foo-bar → FOO_BAR_API_KEY (pi's rule).
func ProviderEnvKey(name string) string {
	var b strings.Builder
	for _, ch := range strings.ToUpper(name) {
		if (ch >= '0' && ch <= '9') || (ch >= 'A' && ch <= 'Z') {
			b.WriteRune(ch)
		} else {
			b.WriteByte('_')
		}
	}
	b.WriteString("_API_KEY")
	return b.String()
}

func (c *PiConfig) findProvider(name string) (PiProviderInfo, bool) {
	for _, p := range c.Providers {
		if p.Name == name {
			return p, true
		}
	}
	return PiProviderInfo{}, false
}

func syntheticProvider(name, baseURL, api string) PiProviderInfo {
	return PiProviderInfo{Name: name, BaseURL: baseURL, API: api}
}

func syntheticModel(provider PiProviderInfo, providerName, modelID string) PiModelInfo {
	return PiModelInfo{
		ID:               modelID,
		Name:             modelID,
		API:              provider.API,
		Reasoning:        false,
		ThinkingLevelMap: map[string]string{},
		Compat:           parseCompat(providerName, provider.BaseURL, nil),
	}
}

func (c *PiConfig) resolveAPIKey(provider PiProviderInfo, explicit string) string {
	if explicit != "" {
		return explicit
	}
	if provider.APIKey != "" {
		return provider.APIKey
	}
	if key, ok := c.Auth[provider.Name]; ok && key != "" {
		return key
	}
	return c.Env[ProviderEnvKey(provider.Name)]
}

// ResolvedProvider is everything one request needs.
type ResolvedProvider struct {
	ProviderName  string
	BaseURL       string
	API           string
	Protocol      Protocol
	Model         PiModelInfo
	APIKey        string
	ThinkingLevel string
	AgentDir      string
}

// Describe renders the one-line "who is being used" banner text.
func (r *ResolvedProvider) Describe() string {
	suffix := ""
	if r.APIKey == "" {
		suffix = " [no key]"
	}
	return r.ProviderName + "/" + r.Model.ID +
		" (thinking=" + r.ThinkingLevel + ")" + suffix
}

// Resolve picks provider / model / api key / thinking level. Priority matches
// pi: provider = explicit > settings defaultProvider > the only provider >
// built-ins; model = explicit > defaultModel > the provider's first model;
// api key = explicit > models.json apiKey > auth.json > <ID>_API_KEY;
// thinking = explicit > defaultThinkingLevel > "off". Unknown models under a
// known provider resolve synthetically (custom gateways); unknown protocols
// are a hard error.
func (c *PiConfig) Resolve(providerName, modelName, apiKey, thinking string) (*ResolvedProvider, error) {
	if providerName == "" {
		providerName = c.DefaultProvider
	}
	var info PiProviderInfo
	var haveInfo bool
	if providerName != "" {
		info, haveInfo = c.findProvider(providerName)
	}
	if !haveInfo && providerName == "" && len(c.Providers) == 1 {
		info, haveInfo = c.Providers[0], true
	}
	if !haveInfo && providerName != "" {
		if baseURL, ok := builtinBaseURL(providerName); ok {
			info, haveInfo = syntheticProvider(providerName, baseURL, builtinAPI(providerName)), true
		}
	}
	if !haveInfo {
		name := providerName
		if name == "" {
			name = "（未指定）"
		}
		return nil, errUnknownProvider(name)
	}

	if modelName == "" {
		modelName = c.DefaultModel
	}
	var model PiModelInfo
	var haveModel bool
	for _, candidate := range info.Models {
		if candidate.ID == modelName {
			model = candidate
			haveModel = true
		}
	}
	if !haveModel && modelName == "" && len(info.Models) > 0 {
		model, haveModel = info.Models[0], true
	}
	if !haveModel {
		if modelName == "" {
			return nil, errUnknownModel(info.Name, "（未指定）")
		}
		// Model not in the catalog (custom gateway): send with OpenAI-compat
		// defaults as long as the provider has a baseUrl; do not pretend to
		// know its window or price.
		model = syntheticModel(info, info.Name, modelName)
	}

	protocol, ok := FromAPI(model.API)
	if !ok {
		return nil, errUnsupportedAPI(model.API, info.Name)
	}

	// A provider without baseUrl falls back to the built-in table (catalog
	// overrides of built-ins often only carry apiKey + models).
	providerBase := info.BaseURL
	if providerBase == "" {
		providerBase, _ = builtinBaseURL(info.Name)
	}
	baseURL := model.BaseURL
	if baseURL == "" {
		baseURL = providerBase
	}
	if baseURL == "" {
		return nil, errMissingBaseURL(info.Name)
	}

	thinkingLevel := c.DefaultThinkingLevel
	if thinking != "" {
		thinkingLevel = thinking
	}

	return &ResolvedProvider{
		ProviderName:  info.Name,
		BaseURL:       baseURL,
		API:           model.API,
		Protocol:      protocol,
		Model:         model,
		APIKey:        c.resolveAPIKey(info, apiKey),
		ThinkingLevel: thinkingLevel,
		AgentDir:      c.AgentDir,
	}, nil
}

// ThinkingLevelFor mirrors the request-time level pick: the explicit option
// wins over the resolved default (state may switch levels mid-session).
func (r *ResolvedProvider) ThinkingLevelFor(option string) string {
	if option != "" {
		return option
	}
	return r.ThinkingLevel
}

// String renders a config error safely for logs.
func (c *PiConfig) String() string {
	return fmt.Sprintf("PiConfig{providers=%d agentDir=%s}", len(c.Providers), c.AgentDir)
}
