// Truncation utilities — the face of pi core/tools/truncate.ts. Two
// independent limits (lines, bytes), whichever is hit first wins; partial
// lines are never returned, with one exception: tail truncation keeps the
// end of an over-long last line instead of showing nothing.
package tools

import (
	"strings"
	"unicode/utf8"
)

// Truncation limits (pi DEFAULT_MAX_LINES / DEFAULT_MAX_BYTES).
const (
	DefaultMaxLines = 2000
	DefaultMaxBytes = 50 * 1024
	// GrepMaxLineLength caps one grep match line.
	GrepMaxLineLength = 500
)

// TruncationResult describes one truncation pass (pi truncate.ts shape).
type TruncationResult struct {
	Content               string
	Truncated             bool
	TruncatedBy           string // "lines" / "bytes" / "" (not truncated)
	TotalLines            int
	TotalBytes            int
	OutputLines           int
	OutputBytes           int
	LastLinePartial       bool // tail truncation kept the end of an over-long line
	FirstLineExceedsLimit bool // head truncation: the first line alone is over the byte limit
	MaxLines              int
	MaxBytes              int
}

// FormatSize renders a byte count as pi formatSize: "123B" / "12.3KB" / "1.2MB".
func FormatSize(bytes int) string {
	switch {
	case bytes < 1024:
		return itoa(bytes) + "B"
	case bytes < 1024*1024:
		return oneDecimal(float64(bytes)/1024) + "KB"
	default:
		return oneDecimal(float64(bytes)/(1024*1024)) + "MB"
	}
}

func itoa(value int) string {
	if value == 0 {
		return "0"
	}
	negative := value < 0
	if negative {
		value = -value
	}
	digits := ""
	for value > 0 {
		digits = string(rune('0'+value%10)) + digits
		value /= 10
	}
	if negative {
		return "-" + digits
	}
	return digits
}

// oneDecimal is pi's toFixed(1).
func oneDecimal(value float64) string {
	scaled := int(value*10 + 0.5)
	whole := scaled / 10
	fraction := scaled % 10
	return itoa(whole) + "." + itoa(fraction)
}

// splitLinesForCounting mirrors JS split("\n") with the trailing empty line
// dropped (empty content = 0 lines).
func splitLinesForCounting(content string) []string {
	if len(content) == 0 {
		return nil
	}
	lines := strings.Split(content, "\n")
	if strings.HasSuffix(content, "\n") {
		lines = lines[:len(lines)-1]
	}
	return lines
}

func isBlankLine(line string) bool { return strings.TrimSpace(line) == "" }

// TruncateHead keeps the first lines/bytes (read / grep / find / ls face).
func TruncateHead(content string, maxLines, maxBytes int) TruncationResult {
	if maxLines <= 0 {
		maxLines = DefaultMaxLines
	}
	if maxBytes <= 0 {
		maxBytes = DefaultMaxBytes
	}
	lines := splitLinesForCounting(content)
	totalLines := len(lines)
	totalBytes := len(content) // byte length; content is a Go string (UTF-8)

	if totalLines <= maxLines && totalBytes <= maxBytes {
		return TruncationResult{
			Content: content, Truncated: false, TruncatedBy: "",
			TotalLines: totalLines, TotalBytes: totalBytes,
			OutputLines: totalLines, OutputBytes: totalBytes,
			MaxLines: maxLines, MaxBytes: maxBytes,
		}
	}

	// A first line over the byte limit: nothing can be shown (never a
	// partial line on the head face; the read tool turns this into a sed hint).
	if totalLines > 0 && len(lines[0]) > maxBytes {
		return TruncationResult{
			Content: "", Truncated: true, TruncatedBy: "bytes",
			TotalLines: totalLines, TotalBytes: totalBytes,
			FirstLineExceedsLimit: true,
			MaxLines:              maxLines, MaxBytes: maxBytes,
		}
	}

	var kept []string
	outputBytes := 0
	truncatedBy := "lines"
	for i := 0; i < len(lines) && i < maxLines; i++ {
		lineBytes := len(lines[i])
		if i > 0 {
			lineBytes++ // the newline joining it to the previous line
		}
		if outputBytes+lineBytes > maxBytes {
			truncatedBy = "bytes"
			break
		}
		kept = append(kept, lines[i])
		outputBytes += lineBytes
	}
	if len(kept) >= maxLines && outputBytes <= maxBytes {
		truncatedBy = "lines"
	}
	output := strings.Join(kept, "\n")
	return TruncationResult{
		Content: output, Truncated: true, TruncatedBy: truncatedBy,
		TotalLines: totalLines, TotalBytes: totalBytes,
		OutputLines: len(kept), OutputBytes: len(output),
		MaxLines: maxLines, MaxBytes: maxBytes,
	}
}

// TruncateTail keeps the last lines/bytes (bash face: errors and final
// results live at the end). May return a partial first line when the last
// line of the original content alone exceeds the byte limit.
func TruncateTail(content string, maxLines, maxBytes int) TruncationResult {
	if maxLines <= 0 {
		maxLines = DefaultMaxLines
	}
	if maxBytes <= 0 {
		maxBytes = DefaultMaxBytes
	}
	lines := splitLinesForCounting(content)
	totalLines := len(lines)
	totalBytes := len(content)

	if totalLines <= maxLines && totalBytes <= maxBytes {
		return TruncationResult{
			Content: content, Truncated: false, TruncatedBy: "",
			TotalLines: totalLines, TotalBytes: totalBytes,
			OutputLines: totalLines, OutputBytes: totalBytes,
			MaxLines: maxLines, MaxBytes: maxBytes,
		}
	}

	var kept []string
	outputBytes := 0
	truncatedBy := "lines"
	lastLinePartial := false
	for i := len(lines) - 1; i >= 0 && len(kept) < maxLines; i-- {
		line := lines[i]
		lineBytes := len(line)
		if len(kept) > 0 {
			lineBytes++
		}
		if outputBytes+lineBytes > maxBytes {
			truncatedBy = "bytes"
			// Edge case: this line exceeds the limit and only blank lines
			// (or nothing) follow — keep the end of the line so the output
			// is not just blank lines (pi truncateTail).
			remaining := maxBytes - outputBytes
			if len(kept) > 0 {
				remaining-- // the newline joining it
			}
			if len(kept) == 0 || (!isBlankLine(line) && allBlank(kept) && remaining > 0) {
				truncatedLine := truncateStringToBytesFromEnd(line, remaining)
				kept = append([]string{truncatedLine}, kept...)
				outputBytes += len(truncatedLine)
				if len(kept) > 1 {
					outputBytes++ // the newline joining it to the rest
				}
				lastLinePartial = true
			}
			break
		}
		kept = append([]string{line}, kept...)
		outputBytes += lineBytes
	}
	if len(kept) >= maxLines && outputBytes <= maxBytes {
		truncatedBy = "lines"
	}
	output := strings.Join(kept, "\n")
	return TruncationResult{
		Content: output, Truncated: true, TruncatedBy: truncatedBy,
		TotalLines: totalLines, TotalBytes: totalBytes,
		OutputLines: len(kept), OutputBytes: len(output),
		LastLinePartial: lastLinePartial,
		MaxLines:        maxLines, MaxBytes: maxBytes,
	}
}

func allBlank(lines []string) bool {
	for _, line := range lines {
		if !isBlankLine(line) {
			return false
		}
	}
	return true
}

// truncateStringToBytesFromEnd keeps at most maxBytes trailing bytes of a
// line, cut at a UTF-8 boundary (pi truncateStringToBytesFromEnd).
func truncateStringToBytesFromEnd(line string, maxBytes int) string {
	if maxBytes <= 0 {
		return ""
	}
	if len(line) <= maxBytes {
		return line
	}
	start := len(line) - maxBytes
	for start < len(line) && isContinuation(line[start]) {
		start++
	}
	return line[start:]
}

func isContinuation(b byte) bool { return b&0xC0 == 0x80 }

// TruncateLine caps one line at maxChars, suffixing "... [truncated]"
// (grep face). Character counting follows JS string.length semantics; the
// Go equivalent used here counts runes, so an astral character keeps its
// pair together instead of splitting a surrogate (appendix C, improvement 2).
func TruncateLine(line string, maxChars int) (string, bool) {
	if maxChars <= 0 {
		maxChars = GrepMaxLineLength
	}
	if utf8.RuneCountInString(line) <= maxChars {
		return line, false
	}
	runes := []rune(line)
	return string(runes[:maxChars]) + "... [truncated]", true
}
