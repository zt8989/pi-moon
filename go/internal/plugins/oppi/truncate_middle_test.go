// truncate_middle tests — direct ports of MoonBit tools_wbtest's P3 cases:
// T6 (1/3 : 2/3 line budgets + marker), T7 (single over-long line & UTF-8
// boundary), F1 (last line alone over budget keeps suffix; first line over
// budget + many lines reports both omissions), T8 (within limits).
package oppi

import (
	"strings"
	"testing"
)

func repeat(text string, times int) string {
	return strings.Repeat(text, times)
}

func TestTruncateMiddleT6LineBudgetsAndMarker(t *testing.T) {
	var lines []string
	for i := 1; i <= 30; i++ {
		if i < 10 {
			lines = append(lines, "L0"+itoa(i))
		} else {
			lines = append(lines, "L"+itoa(i))
		}
	}
	result := TruncateMiddle(strings.Join(lines, "\n"), 9, DefaultMaxBytes, "/tmp/full.log", "")
	if !result.Truncated || result.InLineCut {
		t.Fatalf("result = %+v", result)
	}
	if !strings.HasPrefix(result.Content, "L01\nL02\nL03\n") {
		t.Fatalf("head = %q", result.Content[:40])
	}
	if !strings.HasSuffix(result.Content, "L25\nL26\nL27\nL28\nL29\nL30") {
		t.Fatalf("tail = %q", result.Content[len(result.Content)-40:])
	}
	marker := result.Marker
	for _, needle := range []string{
		"21 lines omitted",
		"lines 4-24 of 30",
		"sed -n '4,24p' /tmp/full.log",
		"grep -n '<pattern>' /tmp/full.log",
		"full output",
	} {
		if !strings.Contains(marker, needle) {
			t.Fatalf("marker missing %q: %q", needle, marker)
		}
	}
	if FindTruncationMarker(result.Content) != marker {
		t.Fatalf("FindTruncationMarker mismatch: got %q want %q", FindTruncationMarker(result.Content), marker)
	}
}

func TestTruncateMiddleT7SingleLineAndUTF8(t *testing.T) {
	longLine := repeat("A", 150) + repeat("B", 150)
	result := TruncateMiddle(longLine, DefaultMaxLines, 90, "", "")
	if !result.Truncated || !result.InLineCut {
		t.Fatalf("result = %+v", result)
	}
	if !strings.HasPrefix(result.Content, repeat("A", 30)+"\n") {
		t.Fatalf("head = %q", result.Content[:40])
	}
	if !strings.HasSuffix(result.Content, "\n"+repeat("B", 60)) {
		t.Fatalf("tail = %q", result.Content[len(result.Content)-70:])
	}
	if !strings.Contains(result.Marker, "210 bytes omitted inside line 1 of 1") {
		t.Fatalf("marker = %q", result.Marker)
	}
	// é is two bytes: head 20 bytes = 10 runes, tail 40 bytes = 20 runes.
	accented := repeat("é", 100)
	cut := TruncateMiddle(accented, DefaultMaxLines, 60, "", "")
	if !cut.InLineCut {
		t.Fatalf("cut = %+v", cut)
	}
	if !strings.HasPrefix(cut.Content, repeat("é", 10)+"\n") || !strings.HasSuffix(cut.Content, "\n"+repeat("é", 20)) {
		t.Fatalf("UTF-8 boundary split: head/tail = %q", cut.Content)
	}
}

func TestTruncateMiddleF1LastLineOverBudgetKeepsSuffix(t *testing.T) {
	text := "a\n" + repeat("B", 300)
	result := TruncateMiddle(text, DefaultMaxLines, 90, "/tmp/f1.log", "")
	if !result.Truncated || !result.LastLinePartial || result.InLineCut {
		t.Fatalf("result = %+v", result)
	}
	if !strings.HasSuffix(result.Content, "\n"+repeat("B", 60)) {
		t.Fatalf("tail suffix lost: %q", result.Content)
	}
	if !strings.HasPrefix(result.Content, "a\n") {
		t.Fatalf("head lost: %q", result.Content)
	}
	for _, needle := range []string{
		"241 bytes omitted inside line 2 of 2",
		"grep -n '<pattern>' /tmp/f1.log",
		"sed -n '2p' /tmp/f1.log",
	} {
		if !strings.Contains(result.Marker, needle) {
			t.Fatalf("marker missing %q: %q", needle, result.Marker)
		}
	}
	if FindTruncationMarker(result.Content) != result.Marker {
		t.Fatalf("FindTruncationMarker mismatch")
	}
}

func TestTruncateMiddleF1FirstLineOverBudgetWithManyLines(t *testing.T) {
	lines := []string{repeat("A", 20000)}
	for i := 1; i <= 3000; i++ {
		switch {
		case i < 10:
			lines = append(lines, "L000"+itoa(i))
		case i < 100:
			lines = append(lines, "L00"+itoa(i))
		case i < 1000:
			lines = append(lines, "L0"+itoa(i))
		default:
			lines = append(lines, "L"+itoa(i))
		}
	}
	result := TruncateMiddle(strings.Join(lines, "\n"), DefaultMaxLines, DefaultMaxBytes, "/tmp/f1b.log", "")
	if !result.Truncated || !result.InLineCut || result.LastLinePartial {
		t.Fatalf("flags = %+v", result)
	}
	if !strings.HasPrefix(result.Content, repeat("A", 17066)+"\n") {
		t.Fatalf("head length wrong: first line = %d bytes", strings.IndexByte(result.Content, '\n'))
	}
	if !strings.HasSuffix(result.Content, "\nL3000") {
		t.Fatalf("tail = %q", result.Content[len(result.Content)-20:])
	}
	for _, needle := range []string{
		"bytes omitted inside line 1",
		"lines 2-1667 of 3001 omitted",
		"grep -n '<pattern>' /tmp/f1b.log",
		"sed -n '2,1667p' /tmp/f1b.log",
	} {
		if !strings.Contains(result.Marker, needle) {
			t.Fatalf("marker missing %q: %q", needle, result.Marker)
		}
	}
	if result.OmittedFirstLine != 2 || result.OmittedLastLine != 1667 {
		t.Fatalf("range = %d..%d", result.OmittedFirstLine, result.OmittedLastLine)
	}
}

func TestTruncateMiddleT8WithinLimits(t *testing.T) {
	text := "a\nb\nc"
	result := TruncateMiddle(text, DefaultMaxLines, DefaultMaxBytes, "", "")
	if result.Truncated || result.Content != text || result.Marker != "" {
		t.Fatalf("result = %+v", result)
	}
	if FindTruncationMarker(text) != "" {
		t.Fatalf("unexpected marker: %q", FindTruncationMarker(text))
	}
}
