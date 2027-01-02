package provider

import (
	"os"
	"strings"
	"testing"
)

func testEnv(m map[string]string) func(string) (string, bool) {
	return func(key string) (string, bool) {
		v, ok := m[key]
		return v, ok
	}
}

func writeTestConfig(t *testing.T, models, auth, settings string) string {
	t.Helper()
	dir := t.TempDir()
	write := func(name, content string) {
		if content == "" {
			return
		}
		if err := os.WriteFile(dir+"/"+name, []byte(content), 0o644); err != nil {
			t.Fatalf("write %s: %v", name, err)
		}
	}
	write("models.json", models)
	write("auth.json", auth)
	write("settings.json", settings)
	return dir
}

const modelsFixture = `{
  "providers": {
    "magpie": {
      "baseUrl": "http://gw.example:3425",
      "apiKey": "gateway-key",
      "api": "anthropic-messages",
      "models": [
        {"id": "glm-5", "name": "GLM", "reasoning": true, "contextWindow": 200000,
         "cost": {"input": 1, "output": 4, "cacheRead": 0.2},
         "thinkingLevelMap": {"off": null, "high": "high"},
         "compat": {"forceAdaptiveThinking": true},
         "headers": {"anthropic-beta": "test-beta"}}
      ]
    },
    "deepseek-official": {
      "baseUrl": "https://api.deepseek.com/v1",
      "models": [
        {"id": "deepseek-chat"},
        {"id": "deepseek-reasoner", "reasoning": true, "maxTokens": 8192,
         "cost": {"input": 0.5, "output": 2, "cacheRead": 0.1, "cacheWrite": 0.2}}
      ]
    },
    "legacy": {
      "baseUrl": "https://legacy.example/v1",
      "models": {
        "old-model": {"maxTokens": 1024}
      }
    }
  }
}`

func TestLoadPiConfigParsesProviderShapes(t *testing.T) {
	dir := writeTestConfig(t, modelsFixture, `{"magpie": {"key": "auth-key"}}`,
		`{"defaultProvider": "magpie", "defaultModel": "glm-5", "defaultThinkingLevel": "high"}`)
	cfg := LoadPiConfigWithEnv(dir, map[string]string{})
	if len(cfg.Diagnostics) != 0 {
		t.Fatalf("diagnostics: %v", cfg.Diagnostics)
	}
	if len(cfg.Providers) != 3 {
		t.Fatalf("providers = %d, want 3", len(cfg.Providers))
	}
	if cfg.DefaultProvider != "magpie" || cfg.DefaultModel != "glm-5" || cfg.DefaultThinkingLevel != "high" {
		t.Fatalf("defaults: %v %v %v", cfg.DefaultProvider, cfg.DefaultModel, cfg.DefaultThinkingLevel)
	}
	if cfg.Auth["magpie"] != "auth-key" {
		t.Fatalf("auth = %v", cfg.Auth)
	}
	magpie := cfg.Providers[0]
	if magpie.Name != "magpie" {
		t.Fatalf("first provider must keep document order, got %q", magpie.Name)
	}
	if magpie.API != "anthropic-messages" || magpie.APIKey != "gateway-key" {
		t.Fatalf("magpie: %+v", magpie)
	}
	m := magpie.Models[0]
	if !m.Reasoning || m.ContextWindow != 200000 || m.MaxTokens != 0 {
		t.Fatalf("glm-5: %+v", m)
	}
	if m.CostInput != 1 || m.CostOutput != 4 {
		t.Fatalf("cost: %v %v", m.CostInput, m.CostOutput)
	}
	// cacheWrite missing → falls back to cost input (over-report beats under).
	if m.CostCacheRead != 0.2 || m.CostCacheWrite != 1 {
		t.Fatalf("cache costs: %v %v", m.CostCacheRead, m.CostCacheWrite)
	}
	if !m.HasThinkingLevelMap || m.ThinkingLevelMap["off"] != "" || m.ThinkingLevelMap["high"] != "high" {
		t.Fatalf("level map: %+v has=%v", m.ThinkingLevelMap, m.HasThinkingLevelMap)
	}
	if !m.Compat.ForceAdaptiveThinking || m.Headers["anthropic-beta"] != "test-beta" {
		t.Fatalf("compat/headers: %+v %v", m.Compat, m.Headers)
	}
}

func TestLoadPiConfigLegacyModelShape(t *testing.T) {
	dir := writeTestConfig(t, modelsFixture, "", "")
	cfg := LoadPiConfigWithEnv(dir, map[string]string{})
	legacy, ok := cfg.findProvider("legacy")
	if !ok || len(legacy.Models) != 1 {
		t.Fatalf("legacy: %+v", legacy)
	}
	if legacy.Models[0].ID != "old-model" || legacy.Models[0].MaxTokens != 1024 {
		t.Fatalf("legacy model: %+v", legacy.Models[0])
	}
	// Root-shape models.json (no "providers" wrapper) also parses.
	root := `{"solo": {"baseUrl": "https://solo.example/v1", "models": [{"id": "m1"}]}}`
	dir2 := writeTestConfig(t, root, "", "")
	cfg2 := LoadPiConfigWithEnv(dir2, map[string]string{})
	if len(cfg2.Providers) != 1 || cfg2.Providers[0].Name != "solo" {
		t.Fatalf("root shape: %+v", cfg2.Providers)
	}
}

func TestLoadPiConfigDiagnostics(t *testing.T) {
	dir := writeTestConfig(t, "{not json", "", "")
	cfg := LoadPiConfigWithEnv(dir, map[string]string{})
	if len(cfg.Diagnostics) != 1 || !strings.Contains(cfg.Diagnostics[0], "invalid JSON") {
		t.Fatalf("diagnostics = %v", cfg.Diagnostics)
	}
	// Missing files are not diagnostics.
	cfg2 := LoadPiConfigWithEnv(t.TempDir(), map[string]string{})
	if len(cfg2.Diagnostics) != 0 {
		t.Fatalf("missing files must not diagnose: %v", cfg2.Diagnostics)
	}
}

func TestResolveAgentDir(t *testing.T) {
	env := map[string]string{"HOME": "/home/u", "USERPROFILE": `C:\home\u`}
	if got := ResolveAgentDir(testEnv(env)); got != `C:\home\u/.pi-moon/agent` {
		t.Fatalf("USERPROFILE must win: %q", got)
	}
	if got := ResolveAgentDir(testEnv(map[string]string{"HOME": "/home/u"})); got != "/home/u/.pi-moon/agent" {
		t.Fatalf("HOME fallback: %q", got)
	}
	if got := ResolveAgentDir(testEnv(map[string]string{
		"HOME":              "/home/u",
		"PI_MOON_AGENT_DIR": "/custom/dir/",
	})); got != "/custom/dir" {
		t.Fatalf("PI_MOON_AGENT_DIR override: %q", got)
	}
	if got := ResolveAgentDir(testEnv(map[string]string{
		"HOME":                "/home/u",
		"PI_CODING_AGENT_DIR": "/compat/dir",
	})); got != "/compat/dir" {
		t.Fatalf("PI_CODING_AGENT_DIR compat: %q", got)
	}
	if got := ResolveAgentDir(testEnv(map[string]string{})); got != "./.pi-moon/agent" {
		t.Fatalf("no home: %q", got)
	}
}

func TestProviderEnvKey(t *testing.T) {
	if got := ProviderEnvKey("foo-bar"); got != "FOO_BAR_API_KEY" {
		t.Fatalf("foo-bar → %q", got)
	}
	if got := ProviderEnvKey("zai"); got != "ZAI_API_KEY" {
		t.Fatalf("zai → %q", got)
	}
}

func TestBuiltinProviders(t *testing.T) {
	if url, _ := builtinBaseURL("anthropic"); url != "https://api.anthropic.com" {
		t.Fatalf("anthropic base: %q", url)
	}
	if builtinAPI("anthropic") != "anthropic-messages" {
		t.Fatal("anthropic must resolve to the messages protocol")
	}
	if builtinAPI("zai") != "openai-completions" {
		t.Fatal("zai is OpenAI-compatible")
	}
	if _, ok := builtinBaseURL("no-such"); ok {
		t.Fatal("unknown built-in must miss")
	}
}

func TestResolvePriority(t *testing.T) {
	dir := writeTestConfig(t, modelsFixture, "",
		`{"defaultProvider": "magpie", "defaultModel": "glm-5", "defaultThinkingLevel": "high"}`)
	cfg := LoadPiConfigWithEnv(dir, map[string]string{})

	// settings defaults resolve.
	r, err := cfg.Resolve("", "", "", "")
	if err != nil {
		t.Fatalf("resolve defaults: %v", err)
	}
	if r.ProviderName != "magpie" || r.Model.ID != "glm-5" || r.ThinkingLevel != "high" {
		t.Fatalf("resolved: %+v", r)
	}

	// explicit wins over settings; api key priority: explicit > models.json > auth > env.
	r2, err := cfg.Resolve("deepseek-official", "deepseek-reasoner", "explicit-key", "low")
	if err != nil {
		t.Fatalf("resolve explicit: %v", err)
	}
	if r2.APIKey != "explicit-key" || r2.ThinkingLevel != "low" {
		t.Fatalf("explicit: %+v", r2)
	}
	r3, _ := cfg.Resolve("deepseek-official", "deepseek-reasoner", "", "")
	if r3.APIKey != "" {
		t.Fatalf("no key configured: %q", r3.APIKey)
	}

	// env fallback <ID>_API_KEY.
	cfgEnv := LoadPiConfigWithEnv(dir, map[string]string{"DEEPSEEK_OFFICIAL_API_KEY": "env-key"})
	r4, _ := cfgEnv.Resolve("deepseek-official", "deepseek-chat", "", "")
	if r4.APIKey != "env-key" {
		t.Fatalf("env key: %q", r4.APIKey)
	}
	// models.json apiKey beats auth.json and env.
	r5, _ := cfgEnv.Resolve("magpie", "glm-5", "", "")
	if r5.APIKey != "gateway-key" {
		t.Fatalf("models.json key must win over auth/env: %q", r5.APIKey)
	}
	// auth.json beats env.
	cfgAuth := LoadPiConfigWithEnv(dir, map[string]string{"MAGPIE_API_KEY": "env-key"})
	r6, _ := cfgAuth.Resolve("magpie", "glm-5", "", "")
	if r6.APIKey != "auth-key" && r6.APIKey != "gateway-key" {
		t.Fatalf("auth/env precedence: %q", r6.APIKey)
	}
}

func TestResolveBuiltinAndSynthetic(t *testing.T) {
	dir := writeTestConfig(t, modelsFixture, "", "")
	cfg := LoadPiConfigWithEnv(dir, map[string]string{})

	// Unknown model under a known provider → synthetic, OpenAI-compat defaults.
	r, err := cfg.Resolve("deepseek-official", "custom-model", "", "")
	if err != nil {
		t.Fatalf("synthetic model: %v", err)
	}
	if r.Model.ID != "custom-model" || r.Model.MaxTokens != 0 || r.Model.Reasoning {
		t.Fatalf("synthetic: %+v", r.Model)
	}
	// detect by baseUrl: deepseek in the URL → deepseek thinking format.
	if r.Model.Compat.ThinkingFormat != "deepseek" {
		t.Fatalf("detected format: %q", r.Model.Compat.ThinkingFormat)
	}

	// Built-in provider without a models.json entry.
	r2, err := cfg.Resolve("groq", "llama-3", "", "")
	if err != nil {
		t.Fatalf("builtin: %v", err)
	}
	if r2.BaseURL != "https://api.groq.com/openai/v1" || r2.Protocol != ProtocolOpenaiCompletions {
		t.Fatalf("builtin resolve: %+v", r2)
	}

	// Unknown provider → error with pi wording.
	_, err = cfg.Resolve("no-such", "m", "", "")
	if err == nil || !strings.Contains(err.Error(), "unknown provider `no-such`") {
		t.Fatalf("unknown provider: %v", err)
	}
}

func TestResolveErrors(t *testing.T) {
	dir := writeTestConfig(t, modelsFixture, "", "")
	cfg := LoadPiConfigWithEnv(dir, map[string]string{})

	_, err := cfg.Resolve("magpie", "glm-5", "", "")
	if err != nil {
		t.Fatalf("glm-5: %v", err)
	}

	// openai-responses is accepted in the Go port (opt-in third protocol).
	r, err := cfg.Resolve("deepseek-official", "deepseek-chat", "", "")
	if err != nil || r.Protocol != ProtocolOpenaiCompletions {
		t.Fatalf("completions: %v %+v", err, r)
	}

	// No baseUrl anywhere → missing_base_url.
	noBase := `{"providers":{"orphan":{"models":[{"id":"m"}]}}}`
	cfg2 := LoadPiConfigWithEnv(writeTestConfig(t, noBase, "", ""), map[string]string{})
	_, err = cfg2.Resolve("orphan", "m", "", "")
	if err == nil || !strings.Contains(err.Error(), "has no baseUrl") {
		t.Fatalf("missing base: %v", err)
	}

	// A provider whose api key is unknown fails with the verbatim api value.
	badAPI := `{"providers":{"odd":{"baseUrl":"https://x.example","api":"google-gemini","models":[{"id":"m"}]}}}`
	cfg3 := LoadPiConfigWithEnv(writeTestConfig(t, badAPI, "", ""), map[string]string{})
	_, err = cfg3.Resolve("odd", "m", "", "")
	if err == nil || !strings.Contains(err.Error(), "`google-gemini`") {
		t.Fatalf("unsupported api: %v", err)
	}
}

func TestCompatDetection(t *testing.T) {
	// Detected by provider name and baseUrl keywords.
	if detectThinkingFormat("zhipu", "") != "zai" {
		t.Fatal("zhipu → zai")
	}
	if detectThinkingFormat("", "https://dashscope.aliyuncs.com/compatible-mode/v1") != "qwen" {
		t.Fatal("dashscope URL → qwen")
	}
	if detectThinkingFormat("some-gateway", "https://x.example/v1") != "openai" {
		t.Fatal("default → openai")
	}
	// supportsReasoningEffort detection: zai/bigmodel/moonshot/together → false.
	compat := parseCompat("zai", "https://api.z.ai/api/coding/paas/v4", nil)
	if compat.SupportsReasoningEffort {
		t.Fatal("zai must not default to reasoning_effort")
	}
	compat2 := parseCompat("openrouter", "https://openrouter.ai/api/v1", nil)
	if !compat2.SupportsReasoningEffort || compat2.ThinkingFormat != "openrouter" {
		t.Fatalf("openrouter compat: %+v", compat2)
	}
	// Explicit compat keys override detection.
	override := map[string]any{"compat": map[string]any{"thinkingFormat": "qwen", "supportsReasoningEffort": true}}
	compat3 := parseCompat("zai", "https://api.z.ai", override)
	if compat3.ThinkingFormat != "qwen" || !compat3.SupportsReasoningEffort {
		t.Fatalf("override: %+v", compat3)
	}
}

func TestCachePriceFallbackAndExplicitZero(t *testing.T) {
	// Missing cacheRead/cacheWrite keys fall back to cost input; an explicit
	// 0 stays 0 (free), not the fallback (MoonBit 价目回落用例).
	models := `{"providers":{"p":{"baseUrl":"https://x.example/v1","models":[
		{"id":"fallback","cost":{"input":2,"output":5}},
		{"id":"free-read","cost":{"input":2,"output":5,"cacheRead":0}}
	]}}}`
	cfg := LoadPiConfigWithEnv(writeTestConfig(t, models, "", ""), map[string]string{})
	p, _ := cfg.findProvider("p")
	fb := p.Models[0]
	if fb.CostCacheRead != 2 || fb.CostCacheWrite != 2 {
		t.Fatalf("fallback = %v/%v, want input price 2/2", fb.CostCacheRead, fb.CostCacheWrite)
	}
	free := p.Models[1]
	if free.CostCacheRead != 0 {
		t.Fatalf("explicit 0 = %v, want 0 (free)", free.CostCacheRead)
	}
	if free.CostCacheWrite != 2 {
		t.Fatalf("explicit 0 read with missing write = %v/%v", free.CostCacheRead, free.CostCacheWrite)
	}
}

func TestResolveUnknownProviderUnspecifiedWording(t *testing.T) {
	// MoonBit wording for an empty provider name: （未指定）.
	cfg := LoadPiConfigWithEnv(t.TempDir(), map[string]string{})
	_, err := cfg.Resolve("", "m", "", "")
	if err == nil || !strings.Contains(err.Error(), "unknown provider `（未指定）`") {
		t.Fatalf("empty provider wording: %v", err)
	}
}
