package provider

import (
	"testing"

	goaiprovider "github.com/zendev-sh/goai/provider"
)

func TestUsageFromGoaiSixFields(t *testing.T) {
	model := PiModelInfo{
		CostInput: 2, CostOutput: 8, CostCacheRead: 0.4, CostCacheWrite: 3,
	}
	g := goaiprovider.Usage{
		InputTokens: 100, OutputTokens: 50, ReasoningTokens: 20,
		CacheReadTokens: 30, CacheWriteTokens: 10,
		TotalTokens: 150, // goai's own total is not trusted
	}
	u := UsageFromGoai(g, model)
	if u.Input != 100 || u.CacheRead != 30 || u.CacheCreation != 10 || u.Output != 50 || u.Reasoning != 20 {
		t.Fatalf("six fields: %+v", u)
	}
	// total = input + cache_read + cache_creation + output, recomputed.
	if u.Total != 190 {
		t.Fatalf("total = %d, want 190", u.Total)
	}
	// cost = (100*2 + 30*0.4 + 10*3 + 50*8) / 1e6
	want := (200 + 12 + 30 + 400) / 1000000.0
	if u.Cost != want {
		t.Fatalf("cost = %v, want %v", u.Cost, want)
	}
}

func TestUsageGoldenAnthropicShape(t *testing.T) {
	// golden-mock has no cost table: cost stays 0 (usage.json "cost": null).
	model := PiModelInfo{}
	u := UsageFromGoai(goaiprovider.Usage{InputTokens: 321, OutputTokens: 42, ReasoningTokens: 9}, model)
	if u.Total != 363 || u.Cost != 0 {
		t.Fatalf("golden round-1 usage: %+v", u)
	}
}

func TestUsageAddSubZero(t *testing.T) {
	a := Usage{Input: 100, CacheRead: 10, CacheCreation: 5, Output: 50, Reasoning: 20, Total: 165, Cost: 1.5}
	b := Usage{Input: 40, CacheRead: 4, CacheCreation: 2, Output: 20, Reasoning: 8, Total: 66, Cost: 0.6}
	sum := AddUsage(a, b)
	if sum.Input != 140 || sum.Total != 231 || sum.Cost != 2.1 {
		t.Fatalf("add: %+v", sum)
	}
	diff := SubUsage(a, b)
	if diff.Input != 60 || diff.Total != 99 {
		t.Fatalf("sub: %+v", diff)
	}
	var zero Usage
	if !zero.IsZero() {
		t.Fatal("zero usage must report IsZero")
	}
	if a.IsZero() {
		t.Fatal("non-zero usage must not report IsZero")
	}
}
