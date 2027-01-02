// truncate_middle — the MoonBit P3 face (the plugin state's norm, R8): head
// 1/3 + tail 2/3 on line boundaries, 2000 lines / 50KB, byte-counted, with a
// single-source marker between them: what was omitted, where the full output
// lives, and ready-made grep / sed entry points.
package oppi

import "strings"

const (
	// DefaultMaxLines / DefaultMaxBytes are the plugin truncation limits
	// (MoonBit P3: same numbers as the pi tail truncation, middle-cut).
	DefaultMaxLines = 2000
	DefaultMaxBytes = 50 * 1024
)

// TruncatedMiddle is one middle-truncation pass (MoonBit TruncatedMiddle).
type TruncatedMiddle struct {
	// Content is "head + marker + tail"; Marker is also given on its own —
	// the Web card's tail excerpt needs to re-prepend it (P3 Web face).
	Content   string
	Marker    string
	Truncated bool
	// TruncatedBy: "lines" / "bytes" / "" (not truncated).
	TruncatedBy string
	TotalLines  int
	TotalBytes  int
	// OmittedFirstLine / OmittedLastLine: the omitted whole-line range,
	// 1-indexed inclusive; 0/0 when only an in-line cut happened.
	OmittedFirstLine int
	OmittedLastLine  int
	OmittedBytes     int
	// InLineCut: line 1 alone over the head budget → the head is its prefix.
	InLineCut bool
	// LastLinePartial: the last line alone over the tail budget → the tail
	// is its suffix (same face as a tail truncation).
	LastLinePartial bool
}

// splitLines counts lines the way JS split("\n") does with the trailing
// empty line dropped (empty content = 0 lines).
func splitLines(content string) []string {
	if content == "" {
		return nil
	}
	lines := strings.Split(content, "\n")
	if strings.HasSuffix(content, "\n") {
		lines = lines[:len(lines)-1]
	}
	return lines
}

// TruncateMiddle cuts content to the 1/3 : 2/3 budgets on line boundaries
// and inserts the marker. fullOutputPath non-empty names the file with the
// complete output; tailNote non-empty (the 8MB retention cap hit) appends
// the honest sentence that the shown tail ends at the retention prefix.
func TruncateMiddle(content string, maxLines, maxBytes int, fullPath, tailNote string) TruncatedMiddle {
	if maxLines <= 0 {
		maxLines = DefaultMaxLines
	}
	if maxBytes <= 0 {
		maxBytes = DefaultMaxBytes
	}
	lines := splitLines(content)
	totalLines := len(lines)
	totalBytes := len(content)
	if totalLines <= maxLines && totalBytes <= maxBytes {
		return TruncatedMiddle{
			Content: content, Truncated: false, TruncatedBy: "",
			TotalLines: totalLines, TotalBytes: totalBytes,
		}
	}
	truncatedBy := "bytes"
	if totalLines > maxLines {
		truncatedBy = "lines"
	}
	headLines := maxLines / 3
	if headLines < 1 {
		headLines = 1
	}
	tailLines := maxLines - headLines
	if tailLines < 1 {
		tailLines = 1
	}
	headBytesBudget := maxBytes / 3
	if headBytesBudget < 1 {
		headBytesBudget = 1
	}
	tailBytesBudget := maxBytes - headBytesBudget
	if tailBytesBudget < 1 {
		tailBytesBudget = 1
	}

	// Head: whole lines; line 1 alone over the budget → in-line prefix cut
	// on a UTF-8 boundary.
	var headParts []string
	headUsed, headCount := 0, 0
	inLineCut := false
	headText := ""
	for index := 0; index < len(lines); index++ {
		if headCount >= headLines {
			break
		}
		line := lines[index]
		lineBytes := len(line)
		if headCount > 0 {
			lineBytes++
		}
		if headCount == 0 && lineBytes > headBytesBudget {
			headText = truncateToBytes(line, headBytesBudget)
			headUsed = len(headText)
			headCount = 1
			inLineCut = true
			break
		}
		if headUsed+lineBytes > headBytesBudget {
			break
		}
		headParts = append(headParts, line)
		headUsed += lineBytes
		headCount++
	}
	if !inLineCut {
		headText = strings.Join(headParts, "\n")
	}

	// Tail: whole lines from the end; the last line alone over the budget →
	// keep only its suffix (never dropped by the shrink pass below).
	var tailParts []string
	tailUsed, tailCount := 0, 0
	tailText := ""
	lastLinePartial := false
	index := len(lines) - 1
	for index >= 0 && tailCount < tailLines {
		line := lines[index]
		lineBytes := len(line)
		if tailCount > 0 {
			lineBytes++
		}
		if tailCount == 0 && lineBytes > tailBytesBudget {
			partial := truncateToBytesFromEnd(line, tailBytesBudget)
			tailText = partial
			tailUsed = len(partial)
			lastLinePartial = true
			index--
			break
		}
		if tailUsed+lineBytes > tailBytesBudget {
			break
		}
		tailParts = append(tailParts, line)
		tailUsed += lineBytes
		tailCount++
		index--
	}
	if !lastLinePartial {
		// tailParts came in backwards.
		for i, j := 0, len(tailParts)-1; i < j; i, j = i+1, j-1 {
			tailParts[i], tailParts[j] = tailParts[j], tailParts[i]
		}
		tailText = strings.Join(tailParts, "\n")
	}
	// At least one line must remain in the omitted range: when head and tail
	// cover every line (pure byte trigger with all lines fitting), shrink the
	// whole-line tail; in-line cuts and the last-line partial never move.
	if !inLineCut && !lastLinePartial && headCount+tailCount >= totalLines {
		shrink := headCount + tailCount - (totalLines - 1)
		tailCount -= shrink
		kept := lines[len(lines)-tailCount:]
		tailText = strings.Join(kept, "\n")
		tailUsed = len(tailText)
	}

	// Whole-line omitted range: the first omitted line after the head through
	// the last whole line before the tail (a partial last line is not a kept
	// whole line — the range stops one short of it).
	rangeFirst := headCount + 1
	rangeLast := totalLines - tailCount
	if lastLinePartial {
		rangeLast--
	}
	hasRange := rangeFirst <= rangeLast
	omittedBytes := totalBytes - headUsed - tailUsed
	if omittedBytes < 0 {
		omittedBytes = 0
	}
	pathHead := ""
	pathSearch := ""
	if fullPath != "" {
		pathHead = "; full output (up to the moment the command exited; later background output may follow): " + fullPath
		pathSearch = "; search: grep -n '<pattern>' " + fullPath
	}
	var marker string
	switch {
	case !inLineCut && !lastLinePartial:
		text := "[... " + itoa(rangeLast-rangeFirst+1) + " lines omitted (" + formatSizeBytes(omittedBytes) + "), lines " +
			itoa(rangeFirst) + "-" + itoa(rangeLast) + " of " + itoa(totalLines)
		text += pathHead
		if fullPath != "" {
			text += pathSearch
			text += "; view: sed -n '" + itoa(rangeFirst) + "," + itoa(rangeLast) + "p' " + fullPath
		}
		text += tailNote + "]"
		marker = text
	case inLineCut && !hasRange:
		// Pure line-1 in-line cut (no whole lines omitted alongside).
		marker = "[... " + itoa(omittedBytes) + " bytes omitted inside line 1 of " + itoa(totalLines) +
			pathHead + pathSearch + tailNote + "]"
	case lastLinePartial && !hasRange && !inLineCut:
		// Pure last-line suffix cut: what is omitted is the line's start.
		text := "[... " + itoa(omittedBytes) + " bytes omitted inside line " + itoa(totalLines) + " of " + itoa(totalLines) +
			pathHead + pathSearch
		if fullPath != "" {
			text += "; view: sed -n '" + itoa(totalLines) + "p' " + fullPath
		}
		text += tailNote + "]"
		marker = text
	default:
		// In-line cut / last-line partial alongside whole-line omissions:
		// both omissions stated, sed takes the whole-line range.
		var text string
		if inLineCut {
			text = "[... " + itoa(omittedBytes) + " bytes omitted inside line 1"
		} else {
			text = "[... " + itoa(omittedBytes) + " bytes omitted"
		}
		if hasRange {
			text += ", lines " + itoa(rangeFirst) + "-" + itoa(rangeLast) + " of " + itoa(totalLines)
			if lastLinePartial {
				text += " and the start of line " + itoa(totalLines)
			}
			text += " omitted"
		} else if lastLinePartial {
			text += " and the start of line " + itoa(totalLines) + " omitted"
		}
		if pathHead != "" {
			text += ";" + pathHead[1:]
		}
		if fullPath != "" && hasRange {
			text += pathSearch
			text += "; view: sed -n '" + itoa(rangeFirst) + "," + itoa(rangeLast) + "p' " + fullPath
		}
		text += tailNote + "]"
		marker = text
	}
	contentOut := headText + "\n" + marker + "\n" + tailText
	result := TruncatedMiddle{
		Content: contentOut, Marker: marker, Truncated: true, TruncatedBy: truncatedBy,
		TotalLines: totalLines, TotalBytes: totalBytes,
		OmittedBytes: omittedBytes, InLineCut: inLineCut, LastLinePartial: lastLinePartial,
	}
	if hasRange {
		result.OmittedFirstLine = rangeFirst
		result.OmittedLastLine = rangeLast
	}
	return result
}

// FindTruncationMarker returns the marker line: the first line starting with
// "[... " and containing " omitted" (the Web card / result face asks "does
// this text omit anything"); "" when there is none.
func FindTruncationMarker(text string) string {
	for _, line := range splitLines(text) {
		if strings.HasPrefix(line, "[... ") && strings.Contains(line, " omitted") {
			return line
		}
	}
	return ""
}

// truncateToBytes keeps the first maxBytes of a line on a UTF-8 boundary.
func truncateToBytes(text string, maxBytes int) string {
	if len(text) <= maxBytes {
		return text
	}
	end := maxBytes
	for end > 0 && isContinuationByte(text[end]) {
		end--
	}
	return text[:end]
}

// truncateToBytesFromEnd keeps the last maxBytes of a line on a UTF-8 boundary.
func truncateToBytesFromEnd(text string, maxBytes int) string {
	if len(text) <= maxBytes {
		return text
	}
	start := len(text) - maxBytes
	for start < len(text) && isContinuationByte(text[start]) {
		start++
	}
	return text[start:]
}

func isContinuationByte(b byte) bool { return b&0xC0 == 0x80 }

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

// formatSizeBytes is pi formatSize (the marker's byte counts).
func formatSizeBytes(bytes int) string {
	switch {
	case bytes < 1024:
		return itoa(bytes) + "B"
	case bytes < 1024*1024:
		return oneDecimal(float64(bytes)/1024) + "KB"
	default:
		return oneDecimal(float64(bytes)/(1024*1024)) + "MB"
	}
}

func oneDecimal(value float64) string {
	scaled := int(value*10 + 0.5)
	whole := scaled / 10
	fraction := scaled % 10
	return itoa(whole) + "." + itoa(fraction)
}

// TailTruncateResult is one tail-truncation pass (progress snapshot face).
type TailTruncateResult struct {
	Content     string
	Truncated   bool
	TruncatedBy string // "lines" / "bytes" / ""
	TotalLines  int
	OutputLines int
	OutputBytes int
}

// TailTruncate keeps the last lines/bytes (the progress snapshot face: the
// snapshot is a tail-truncated view of the output so far).
func TailTruncate(content string, maxLines, maxBytes int) TailTruncateResult {
	if maxLines <= 0 {
		maxLines = DefaultMaxLines
	}
	if maxBytes <= 0 {
		maxBytes = DefaultMaxBytes
	}
	lines := splitLines(content)
	totalLines := len(lines)
	if totalLines <= maxLines && len(content) <= maxBytes {
		return TailTruncateResult{content, false, "", totalLines, totalLines, len(content)}
	}
	var kept []string
	outputBytes := 0
	truncatedBy := "lines"
	for i := len(lines) - 1; i >= 0 && len(kept) < maxLines; i-- {
		lineBytes := len(lines[i])
		if len(kept) > 0 {
			lineBytes++
		}
		if outputBytes+lineBytes > maxBytes {
			truncatedBy = "bytes"
			break
		}
		kept = append([]string{lines[i]}, kept...)
		outputBytes += lineBytes
	}
	output := strings.Join(kept, "\n")
	return TailTruncateResult{output, true, truncatedBy, totalLines, len(kept), len(output)}
}
