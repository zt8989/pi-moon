// W4 — carriage-return folding (from oppi, r8 merged into the plugin): keep
// what a terminal would show, one line per line, last \r segment wins.
package oppi

import "strings"

// CollapseCarriageReturns folds progress-bar output: after \r\n → \n, each
// line keeps the text after its last non-empty \r segment.
func CollapseCarriageReturns(text string) string {
	if !strings.ContainsRune(text, '\r') {
		return text
	}
	text = strings.ReplaceAll(text, "\r\n", "\n")
	lines := strings.Split(text, "\n")
	for i, line := range lines {
		lines[i] = lastCarriageSegment(line)
	}
	return strings.Join(lines, "\n")
}

// lastCarriageSegment keeps what a terminal would show for one line: the
// text after the last \r that has content after it (oppi collapseCarriageReturns).
func lastCarriageSegment(line string) string {
	parts := strings.Split(line, "\r")
	for i := len(parts) - 1; i >= 0; i-- {
		if parts[i] != "" {
			return parts[i]
		}
	}
	return ""
}
