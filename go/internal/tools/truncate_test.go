// Truncation face tests — pi truncate.ts's observable semantics (head / tail,
// two limits, no partial lines, the over-long-last-line exception).
package tools

import (
	"strings"
	"testing"
)

func TestTruncateHeadKeepsFirstLines(t *testing.T) {
	result := TruncateHead("1\n2\n3\n4\n5", 2, 1024)
	if !result.Truncated || result.Content != "1\n2" || result.TruncatedBy != "lines" {
		t.Fatalf("head = %+v", result)
	}
	tail := TruncateTail("1\n2\n3\n4\n5", 2, 1024)
	if tail.Content != "4\n5" {
		t.Fatalf("tail = %+v", tail)
	}
	bytesResult := TruncateHead("abcdefghij", 100, 4)
	if !bytesResult.Truncated || bytesResult.TruncatedBy != "bytes" {
		t.Fatalf("bytes = %+v", bytesResult)
	}
}

func TestTruncateTailOverLongLastLineKeepsItsEnd(t *testing.T) {
	// The bash edge case: the last line alone exceeds the byte limit and
	// nothing follows — keep the line's end, mark it partial.
	content := strings.Repeat("B", 100)
	result := TruncateTail(content, 2000, 50)
	if !result.Truncated || !result.LastLinePartial {
		t.Fatalf("result = %+v", result)
	}
	if result.Content != strings.Repeat("B", 50) {
		t.Fatalf("content = %d bytes", len(result.Content))
	}
}

func TestTruncateTailNotBlankOnly(t *testing.T) {
	// A long line followed by blank lines: the partial face keeps the end of
	// the real line, not just the blanks.
	content := strings.Repeat("A", 100) + "\n\n\n"
	result := TruncateTail(content, 2000, 60)
	if !result.LastLinePartial || !strings.HasPrefix(result.Content, strings.Repeat("A", 58)) {
		t.Fatalf("result = %+v (%q)", result, result.Content)
	}
}

func TestTruncateHeadFirstLineExceedsLimit(t *testing.T) {
	content := strings.Repeat("A", 200) + "\nsmall\n"
	result := TruncateHead(content, 2000, 50)
	if !result.FirstLineExceedsLimit || result.Content != "" {
		t.Fatalf("result = %+v", result)
	}
}

func TestTruncateNoTruncationWhenWithinLimits(t *testing.T) {
	result := TruncateHead("a\nb\nc", DefaultMaxLines, DefaultMaxBytes)
	if result.Truncated {
		t.Fatalf("result = %+v", result)
	}
}

func TestTruncateTailUTF8BoundarySafe(t *testing.T) {
	// é is two bytes; the cut must not split the character.
	content := strings.Repeat("é", 40)
	result := TruncateTail(content, 2000, 50)
	if len(result.Content) > 50 {
		t.Fatalf("content = %d bytes", len(result.Content))
	}
	if !strings.HasSuffix(result.Content, "é") {
		t.Fatalf("content ends mid-character: %q", result.Content)
	}
}

func TestFormatSize(t *testing.T) {
	cases := map[int]string{
		512:     "512B",
		1024:    "1.0KB",
		1536:    "1.5KB",
		1048576: "1.0MB",
		1610612: "1.5MB",
	}
	for input, want := range cases {
		if got := FormatSize(input); got != want {
			t.Fatalf("FormatSize(%d) = %q, want %q", input, got, want)
		}
	}
}

func TestTruncateLine(t *testing.T) {
	line := strings.Repeat("x", 600)
	capped, wasTruncated := TruncateLine(line, GrepMaxLineLength)
	if !wasTruncated || !strings.HasSuffix(capped, "... [truncated]") {
		t.Fatalf("capped = %+v", capped)
	}
	full, wasTruncated := TruncateLine("short", GrepMaxLineLength)
	if wasTruncated || full != "short" {
		t.Fatalf("full = %q", full)
	}
}
