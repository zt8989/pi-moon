package provider

import (
	goaiprovider "github.com/zendev-sh/goai/provider"
)

// Six-field token usage (core/message Usage): input EXCLUDES cache hits
// (gateways' ledgers count them separately), output includes reasoning,
// reasoning is its non-priced subset, and total = input + cache_read +
// cache_creation + output is the context footprint this call consumed.
//
// Both goai lines already deliver the pi-moon shape: the Anthropic line maps
// input_tokens verbatim, the Chat Completions line subtracts cache counters
// from prompt_tokens. Only TotalTokens differs (goai: input+output) and is
// recomputed here.
type Usage struct {
	Input         int64
	CacheRead     int64
	CacheCreation int64
	Output        int64
	Reasoning     int64
	Total         int64
	Cost          float64
}

// UsageFromGoai normalizes a goai usage against the model's cost table:
// total is recomputed (never trusted from the wire), cost follows the MoonBit
// formula — per-unit prices are USD per million tokens.
func UsageFromGoai(u goaiprovider.Usage, model PiModelInfo) Usage {
	cost := (float64(u.InputTokens)*model.CostInput +
		float64(u.CacheReadTokens)*model.CostCacheRead +
		float64(u.CacheWriteTokens)*model.CostCacheWrite +
		float64(u.OutputTokens)*model.CostOutput) / 1000000.0
	in := int64(u.InputTokens)
	cr := int64(u.CacheReadTokens)
	cc := int64(u.CacheWriteTokens)
	out := int64(u.OutputTokens)
	return Usage{
		Input:         in,
		CacheRead:     cr,
		CacheCreation: cc,
		Output:        out,
		Reasoning:     int64(u.ReasoningTokens),
		Total:         in + cr + cc + out,
		Cost:          cost,
	}
}

// IsZero reports the all-zero usage (keepalive empty packets).
func (u Usage) IsZero() bool {
	return u.Input == 0 && u.CacheRead == 0 && u.CacheCreation == 0 &&
		u.Output == 0 && u.Reasoning == 0 && u.Total == 0 && u.Cost == 0
}

// AddUsage sums two usages component-wise: session accumulation and summary
// merging (core/message add_usage).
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
// guarantees b is a prefix of a (core/message sub_usage).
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
