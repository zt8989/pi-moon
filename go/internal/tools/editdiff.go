// Edit text machinery — the face of pi core/tools/edit-diff.ts: LF
// normalization, exact-then-fuzzy matching (NFKC + trailing-whitespace +
// quote/dash/space folding), CRLF-preserving splice back into the original,
// and the display diff / unified patch that ride in the edit tool's details.
package tools

import (
	"strings"
	"unicode"
	"unicode/utf8"

	"golang.org/x/text/unicode/norm"
)

// Edit is one targeted replacement.
type Edit struct {
	OldText string
	NewText string
}

// TextReplacement replaces matchLength characters at matchIndex with newText
// (offsets are into the content the replacement was matched against).
type TextReplacement struct {
	MatchIndex  int
	MatchLength int
	NewText     string
}

// NormalizeToLF folds CRLF and lone CR into LF (pi normalizeToLF).
func NormalizeToLF(text string) string {
	if !strings.ContainsRune(text, '\r') {
		return text
	}
	text = strings.ReplaceAll(text, "\r\n", "\n")
	return strings.ReplaceAll(text, "\r", "\n")
}

// SplitBom peels a leading BOM off (the model never includes one in oldText).
func SplitBom(text string) (bom, rest string) {
	if strings.HasPrefix(text, "\uFEFF") {
		return "\uFEFF", text[len("\uFEFF"):]
	}
	return "", text
}

// NormalizeForFuzzyMatch is pi normalizeForFuzzyMatch: NFKC, per-line
// trailing-whitespace strip, smart quotes/dashes/special spaces to ASCII.
func NormalizeForFuzzyMatch(text string) string {
	text = norm.NFKC.String(text)
	lines := strings.Split(text, "\n")
	for i, line := range lines {
		lines[i] = strings.TrimRight(line, " \t\v\f\u00A0\u2000\u2001\u2002\u2003\u2004\u2005\u2006\u2007\u2008\u2009\u200A\u202F\u205F\u3000")
	}
	text = strings.Join(lines, "\n")
	var b strings.Builder
	for _, r := range text {
		switch r {
		case '\u2018', '\u2019', '\u201A', '\u201B':
			b.WriteRune('\'')
		case '\u201C', '\u201D', '\u201E', '\u201F':
			b.WriteRune('"')
		case '\u2010', '\u2011', '\u2012', '\u2013', '\u2014', '\u2015', '\u2212':
			b.WriteRune('-')
		case '\u00A0', '\u2000', '\u2001', '\u2002', '\u2003', '\u2004', '\u2005', '\u2006', '\u2007', '\u2008', '\u2009', '\u200A', '\u202F', '\u205F', '\u3000':
			b.WriteRune(' ')
		default:
			if utf8.ValidRune(r) && r != utf8.RuneError || r == utf8.RuneError {
				b.WriteRune(r)
			} else {
				b.WriteRune(unicode.ReplacementChar)
			}
		}
	}
	return b.String()
}

type fuzzyMatchResult struct {
	Found                 bool
	Index                 int
	MatchLength           int
	UsedFuzzyMatch        bool
	ContentForReplacement string
}

// fuzzyFindText tries exact first, then the fuzzy-normalized space.
func fuzzyFindText(content, oldText string) fuzzyMatchResult {
	if index := strings.Index(content, oldText); index >= 0 {
		return fuzzyMatchResult{Found: true, Index: index, MatchLength: len(oldText), ContentForReplacement: content}
	}
	fuzzyContent := NormalizeForFuzzyMatch(content)
	fuzzyOldText := NormalizeForFuzzyMatch(oldText)
	index := strings.Index(fuzzyContent, fuzzyOldText)
	if index < 0 {
		return fuzzyMatchResult{ContentForReplacement: content}
	}
	return fuzzyMatchResult{
		Found: true, Index: index, MatchLength: len(fuzzyOldText),
		UsedFuzzyMatch: true, ContentForReplacement: fuzzyContent,
	}
}

func countOccurrences(content, oldText string) int {
	fuzzyContent := NormalizeForFuzzyMatch(content)
	fuzzyOldText := NormalizeForFuzzyMatch(oldText)
	return strings.Count(fuzzyContent, fuzzyOldText)
}

// Error message faces (pi edit-diff.ts, singular vs edits[] wording).
func notFoundError(path string, editIndex, totalEdits int) error {
	if totalEdits == 1 {
		return errText("Could not find the exact text in " + path + ". The old text must match exactly including all whitespace and newlines.")
	}
	return errText("Could not find edits[" + itoa(editIndex) + "] in " + path + ". The oldText must match exactly including all whitespace and newlines.")
}

func duplicateError(path string, editIndex, totalEdits, occurrences int) error {
	if totalEdits == 1 {
		return errText("Found " + itoa(occurrences) + " occurrences of the text in " + path + ". The text must be unique. Please provide more context to make it unique.")
	}
	return errText("Found " + itoa(occurrences) + " occurrences of edits[" + itoa(editIndex) + "] in " + path + ". Each oldText must be unique. Please provide more context to make it unique.")
}

func emptyOldTextError(path string, editIndex, totalEdits int) error {
	if totalEdits == 1 {
		return errText("oldText must not be empty in " + path + ".")
	}
	return errText("edits[" + itoa(editIndex) + "].oldText must not be empty in " + path + ".")
}

func noChangeError(path string, totalEdits int) error {
	if totalEdits == 1 {
		return errText("No changes made to " + path + ". The replacement produced identical content. This might indicate an issue with special characters or the text not existing as expected.")
	}
	return errText("No changes made to " + path + ". The replacements produced identical content.")
}

// AppliedEditsResult is the matched-and-applied edit set.
type AppliedEditsResult struct {
	BaseContent    string
	NewContent     string
	Replacements   []TextReplacement
	UsedFuzzyMatch bool
}

// ApplyEditsToNormalizedContent applies one or more exact-text replacements
// to LF-normalized content (pi applyEditsToNormalizedContent): every edit is
// matched against the same content, replacements are sorted and overlap-
// checked, and a fuzzy match rewrites the touched lines of the normalized
// content only.
func ApplyEditsToNormalizedContent(normalizedContent string, edits []Edit, path string) (AppliedEditsResult, error) {
	normalized := make([]Edit, len(edits))
	for i, edit := range edits {
		normalized[i] = Edit{OldText: NormalizeToLF(edit.OldText), NewText: NormalizeToLF(edit.NewText)}
	}
	for i := range normalized {
		if len(normalized[i].OldText) == 0 {
			return AppliedEditsResult{}, emptyOldTextError(path, i, len(normalized))
		}
	}

	initial := make([]fuzzyMatchResult, len(normalized))
	usedFuzzy := false
	for i, edit := range normalized {
		initial[i] = fuzzyFindText(normalizedContent, edit.OldText)
		if initial[i].UsedFuzzyMatch {
			usedFuzzy = true
		}
	}
	base := normalizedContent
	if usedFuzzy {
		base = NormalizeForFuzzyMatch(normalizedContent)
	}

	var matched []indexedReplacement
	for i, edit := range normalized {
		result := fuzzyFindText(base, edit.OldText)
		if !result.Found {
			return AppliedEditsResult{}, notFoundError(path, i, len(normalized))
		}
		if occurrences := countOccurrences(base, edit.OldText); occurrences > 1 {
			return AppliedEditsResult{}, duplicateError(path, i, len(normalized), occurrences)
		}
		matched = append(matched, indexedReplacement{
			editIndex:   i,
			replacement: TextReplacement{MatchIndex: result.Index, MatchLength: result.MatchLength, NewText: edit.NewText},
		})
	}

	sortReplacements(matched)
	for i := 1; i < len(matched); i++ {
		previous := matched[i-1].replacement
		current := matched[i].replacement
		if previous.MatchIndex+previous.MatchLength > current.MatchIndex {
			return AppliedEditsResult{}, errText("edits[" + itoa(matched[i-1].editIndex) + "] and edits[" + itoa(matched[i].editIndex) + "] overlap in " + path + ". Merge them into one edit or target disjoint regions.")
		}
	}

	replacements := make([]TextReplacement, len(matched))
	for i, m := range matched {
		replacements[i] = m.replacement
	}
	if usedFuzzy {
		replacements = widenReplacementsToLines(normalizedContent, base, replacements)
	}
	newContent := applyReplacements(normalizedContent, replacements)
	if normalizedContent == newContent {
		return AppliedEditsResult{}, noChangeError(path, len(normalized))
	}
	return AppliedEditsResult{
		BaseContent: normalizedContent, NewContent: newContent,
		Replacements: replacements, UsedFuzzyMatch: usedFuzzy,
	}, nil
}

type indexedReplacement struct {
	editIndex   int
	replacement TextReplacement
}

func sortReplacements(items []indexedReplacement) {
	for i := 1; i < len(items); i++ {
		for j := i; j > 0 && items[j].replacement.MatchIndex < items[j-1].replacement.MatchIndex; j-- {
			items[j], items[j-1] = items[j-1], items[j]
		}
	}
}

// applyReplacements folds replacements into content back-to-front (pi
// applyReplacements).
func applyReplacements(content string, replacements []TextReplacement) string {
	result := content
	for i := len(replacements) - 1; i >= 0; i-- {
		replacement := replacements[i]
		result = result[:replacement.MatchIndex] + replacement.NewText + result[replacement.MatchIndex+replacement.MatchLength:]
	}
	return result
}

// ApplyReplacementsToOriginal splices replacements matched against the
// normalized view back into the original bytes (pi
// applyReplacementsToOriginal): untouched text keeps its line endings, and
// new line breaks follow the line ending where the replacement starts.
func ApplyReplacementsToOriginal(originalContent string, replacements []TextReplacement) string {
	crlfBefore := 0
	nextCrlf := strings.Index(originalContent, "\r\n")
	toOriginal := func(offset int) int {
		for nextCrlf != -1 && nextCrlf-crlfBefore < offset {
			crlfBefore++
			nextCrlf = strings.Index(originalContent[nextCrlf+2:], "\r\n")
			if nextCrlf != -1 {
				nextCrlf += crlfBefore*0 + nextCrlf + 2 - nextCrlf // keep absolute position
			}
		}
		return offset + crlfBefore
	}
	// Simpler absolute tracking (the loop above must keep nextCrlf absolute):
	crlfBefore = 0
	nextCrlf = strings.Index(originalContent, "\r\n")
	toOriginal = func(offset int) int {
		for nextCrlf != -1 && nextCrlf-crlfBefore < offset {
			crlfBefore++
			absolute := nextCrlf + 2
			next := strings.Index(originalContent[absolute:], "\r\n")
			if next == -1 {
				nextCrlf = -1
			} else {
				nextCrlf = absolute + next
			}
		}
		return offset + crlfBefore
	}

	var parts []string
	endsWithCr := false
	push := func(part string) {
		if len(part) == 0 {
			return
		}
		if endsWithCr && strings.HasPrefix(part, "\n") {
			parts = append(parts, "\n")
		}
		parts = append(parts, part)
		endsWithCr = strings.HasSuffix(part, "\r")
	}
	position := 0
	for _, replacement := range replacements {
		start := toOriginal(replacement.MatchIndex)
		push(originalContent[position:start])
		ending := lineEndingAt(originalContent, start)
		if ending != "\n" {
			push(strings.ReplaceAll(replacement.NewText, "\n", ending))
		} else {
			push(replacement.NewText)
		}
		position = toOriginal(replacement.MatchIndex + replacement.MatchLength)
	}
	push(originalContent[position:])
	return strings.Join(parts, "")
}

// lineEndingAt is the line ending of the line containing offset: its own LF
// or CRLF, or the previous line's for an unterminated last line; a lone CR
// counts only in files without any LF (pi getLineEndingAt).
func lineEndingAt(content string, offset int) string {
	lineFeed := strings.Index(content[offset:], "\n")
	if lineFeed != -1 {
		lineFeed += offset
	} else {
		last := strings.LastIndex(content, "\n")
		if last == -1 {
			if strings.ContainsRune(content, '\r') {
				return "\r"
			}
			return "\n"
		}
		lineFeed = last
	}
	if lineFeed-1 >= 0 && content[lineFeed-1] == '\r' {
		return "\r\n"
	}
	return "\n"
}

// widenReplacementsToLines turns matched replacements of the fuzzy base into
// line-block replacements of the original, so unchanged lines keep their
// bytes (pi widenReplacementsToLines).
func widenReplacementsToLines(originalContent, baseContent string, replacements []TextReplacement) []TextReplacement {
	originalLines := lineSpans(originalContent)
	baseLines := lineSpans(baseContent)
	if len(originalLines) != len(baseLines) {
		// The invariant cannot hold for content that only differs in line
		// count after NFKC folding; fall back to the base-wide replacement.
		return []TextReplacement{{MatchIndex: 0, MatchLength: len(baseContent), NewText: applyReplacements(baseContent, replacements)}}
	}

	var groups []struct {
		startLine, endLine int
		replacements       []TextReplacement
	}
	sorted := append([]TextReplacement(nil), replacements...)
	for i := 1; i < len(sorted); i++ {
		for j := i; j > 0 && sorted[j].MatchIndex < sorted[j-1].MatchIndex; j-- {
			sorted[j], sorted[j-1] = sorted[j-1], sorted[j]
		}
	}
	for _, replacement := range sorted {
		startLine := -1
		for i, span := range baseLines {
			if replacement.MatchIndex >= span.start && replacement.MatchIndex < span.end {
				startLine = i
				break
			}
		}
		if startLine == -1 {
			continue
		}
		endLine := startLine
		for endLine < len(baseLines) && baseLines[endLine].end < replacement.MatchIndex+replacement.MatchLength {
			endLine++
		}
		if endLine >= len(baseLines) {
			endLine = len(baseLines) - 1
		}
		endLine++
		if current := len(groups) - 1; current >= 0 && startLine < groups[current].endLine {
			if endLine > groups[current].endLine {
				groups[current].endLine = endLine
			}
			groups[current].replacements = append(groups[current].replacements, replacement)
			continue
		}
		groups = append(groups, struct {
			startLine, endLine int
			replacements       []TextReplacement
		}{startLine, endLine, []TextReplacement{replacement}})
	}

	out := make([]TextReplacement, 0, len(groups))
	for _, group := range groups {
		groupStart := baseLines[group.startLine].start
		groupEnd := baseLines[group.endLine-1].end
		originalStart := originalLines[group.startLine].start
		out = append(out, TextReplacement{
			MatchIndex:  originalStart,
			MatchLength: originalLines[group.endLine-1].end - originalStart,
			NewText:     applyReplacements(baseContent[groupStart:groupEnd], shiftReplacements(group.replacements, groupStart)),
		})
	}
	return out
}

func shiftReplacements(replacements []TextReplacement, offset int) []TextReplacement {
	out := make([]TextReplacement, len(replacements))
	for i, replacement := range replacements {
		out[i] = TextReplacement{
			MatchIndex:  replacement.MatchIndex - offset,
			MatchLength: replacement.MatchLength,
			NewText:     replacement.NewText,
		}
	}
	return out
}

type lineSpan struct{ start, end int }

// lineSpans slices content into lines with their endings included
// (pi splitLinesWithEndings: /[^\n]*\n|[^\n]+/g).
func lineSpans(content string) []lineSpan {
	var spans []lineSpan
	offset := 0
	for offset < len(content) {
		newline := stringsIndexFrom(content, '\n', offset)
		if newline == -1 {
			spans = append(spans, lineSpan{offset, len(content)})
			break
		}
		spans = append(spans, lineSpan{offset, newline + 1})
		offset = newline + 1
	}
	return spans
}

func stringsIndexFrom(text string, needle byte, from int) int {
	for i := from; i < len(text); i++ {
		if text[i] == needle {
			return i
		}
	}
	return -1
}

// EditDiff is the display diff and unified patch of an edit (pi EditDiff).
type EditDiff struct {
	Diff             string
	Patch            string
	FirstChangedLine int // 1-based into the new file; 0 = no change line
}

// GenerateEditDiff renders the display diff (pi generateEditDiff's format:
// line diff, 4 context lines, line numbers) and the unified patch. pi diffs
// whole-line windows around each replacement for scale; the whole-file line
// diff shows the same hunks (jsdiff may align runs of repeated lines
// differently within a window — its own documented caveat).
func GenerateEditDiff(baseContent, newContent string, replacements []TextReplacement, contextLines int) EditDiff {
	if contextLines <= 0 {
		contextLines = 4
	}
	oldLines := splitKeepEndings(baseContent)
	newLines := splitKeepEndings(newContent)
	lineNumWidth := len(itoa(len(oldLines) + len(newLines)))
	shown := formatDisplayDiff(oldLines, newLines, 1, 1, lineNumWidth, contextLines)
	return EditDiff{
		Diff:             strings.Join(shown.output, "\n"),
		Patch:            GenerateUnifiedPatch(baseContent, newContent, contextLines),
		FirstChangedLine: shown.firstChangedLine,
	}
}

// diffPart is one run of equal, added, or removed lines (jsdiff's Change).
type diffPart struct {
	text    string
	added   bool
	removed bool
}

// diffLines is a whole-line LCS diff over the ending-kept lines, coalesced
// into runs (jsdiff diffLines' face).
func diffLines(oldLines, newLines []string) []diffPart {
	m, n := len(oldLines), len(newLines)
	// LCS table (tool-scale files; exact alignment like jsdiff's base case).
	lcs := make([][]int, m+1)
	for i := range lcs {
		lcs[i] = make([]int, n+1)
	}
	for i := m - 1; i >= 0; i-- {
		for j := n - 1; j >= 0; j-- {
			if oldLines[i] == newLines[j] {
				lcs[i][j] = lcs[i+1][j+1] + 1
			} else if lcs[i+1][j] >= lcs[i][j+1] {
				lcs[i][j] = lcs[i+1][j]
			} else {
				lcs[i][j] = lcs[i][j+1]
			}
		}
	}
	var parts []diffPart
	push := func(text string, added, removed bool) {
		if text == "" {
			return
		}
		if len(parts) > 0 && parts[len(parts)-1].added == added && parts[len(parts)-1].removed == removed {
			parts[len(parts)-1].text += text
			return
		}
		parts = append(parts, diffPart{text: text, added: added, removed: removed})
	}
	i, j := 0, 0
	var removedText, addedText strings.Builder
	flushChange := func() {
		if removedText.Len() > 0 || addedText.Len() > 0 {
			push(removedText.String(), false, true)
			push(addedText.String(), true, false)
			removedText.Reset()
			addedText.Reset()
		}
	}
	for i < m && j < n {
		switch {
		case oldLines[i] == newLines[j]:
			flushChange()
			push(oldLines[i], false, false)
			i++
			j++
		case lcs[i+1][j] >= lcs[i][j+1]:
			removedText.WriteString(oldLines[i])
			i++
		default:
			addedText.WriteString(newLines[j])
			j++
		}
	}
	for ; i < m; i++ {
		removedText.WriteString(oldLines[i])
	}
	for ; j < n; j++ {
		addedText.WriteString(newLines[j])
	}
	flushChange()
	return parts
}

// GenerateUnifiedPatch renders a standard unified patch with contextLines of
// context (pi generateUnifiedPatch face: @@ -a,b +c,d @@ hunks, file header
// suppressed).
func GenerateUnifiedPatch(oldContent, newContent string, contextLines int) string {
	if contextLines <= 0 {
		contextLines = 4
	}
	oldLines := splitKeepEndings(oldContent)
	newLines := splitKeepEndings(newContent)
	parts := diffLines(oldLines, newLines)

	// Expand parts back into per-line ops.
	type op struct {
		text             string
		kind             byte // ' ', '-', '+'
		oldLine, newLine int
	}
	var ops []op
	oldNum, newNum := 1, 1
	for _, part := range parts {
		lines := strings.Split(strings.TrimSuffix(part.text, "\n"), "\n")
		if part.text == "" {
			lines = nil
		}
		for _, line := range lines {
			switch {
			case part.added:
				ops = append(ops, op{text: line, kind: '+', newLine: newNum})
				newNum++
			case part.removed:
				ops = append(ops, op{text: line, kind: '-', oldLine: oldNum, newLine: newNum})
				oldNum++
			default:
				ops = append(ops, op{text: line, kind: ' ', oldLine: oldNum, newLine: newNum})
				oldNum++
				newNum++
			}
		}
	}
	if len(ops) == 0 {
		return ""
	}
	// Find changed op indexes.
	changed := make([]bool, len(ops))
	for i, o := range ops {
		changed[i] = o.kind != ' '
	}
	var hunks []string
	i := 0
	for i < len(ops) {
		if !changed[i] {
			i++
			continue
		}
		start := i
		end := i
		for end < len(ops) {
			if changed[end] {
				end++
				continue
			}
			// Look ahead: a run of >= 2*context equal ops ends the hunk
			// (only strictly fewer lines between two changes belong to one
			// merged hunk; the trailing contextLines are added below).
			run := 0
			for runEnd := end; runEnd < len(ops) && !changed[runEnd]; runEnd++ {
				run++
			}
			if run >= contextLines*2 {
				break
			}
			end += run
		}
		hunkStart := start - contextLines
		if hunkStart < 0 {
			hunkStart = 0
		}
		hunkEnd := end + contextLines
		if hunkEnd > len(ops) {
			hunkEnd = len(ops)
		}
		oldCount, newCount := 0, 0
		oldFirst, newFirst := 0, 0
		var body []string
		for k := hunkStart; k < hunkEnd; k++ {
			o := ops[k]
			body = append(body, string(o.kind)+stripTrailingNewline(o.text))
			if oldFirst == 0 {
				oldFirst = o.oldLine
			}
			if newFirst == 0 {
				newFirst = o.newLine
			}
			switch o.kind {
			case ' ':
				oldCount++
				newCount++
			case '-':
				oldCount++
			case '+':
				newCount++
			}
		}
		if oldFirst == 0 {
			oldFirst = 1
		}
		if newFirst == 0 {
			newFirst = 1
		}
		hunks = append(hunks, "@@ -"+itoa(oldFirst)+","+itoa(oldCount)+" +"+itoa(newFirst)+","+itoa(newCount)+" @@")
		hunks = append(hunks, body...)
		i = end
	}
	return strings.Join(hunks, "\n")
}

// splitKeepEndings slices text into lines keeping each "\n" (jsdiff
// diffLines' chunks).
func splitKeepEndings(text string) []string {
	if text == "" {
		return nil
	}
	var lines []string
	offset := 0
	for offset < len(text) {
		newline := stringsIndexFrom(text, '\n', offset)
		if newline == -1 {
			lines = append(lines, text[offset:])
			break
		}
		lines = append(lines, text[offset:newline+1])
		offset = newline + 1
	}
	return lines
}

func stripTrailingNewline(line string) string {
	return strings.TrimSuffix(line, "\n")
}

func padLeft(text string, width int) string {
	for len(text) < width {
		text = " " + text
	}
	return text
}

type displayDiff struct {
	output           []string
	firstChangedLine int
}

// formatDisplayDiff renders a line diff with line numbers and context
// folding (pi formatDisplayDiff's format: "+N line" / "-N line" / " N line"
// with " N-space ..." skip markers).
func formatDisplayDiff(oldLines, newLines []string, oldStartLine, newStartLine, lineNumWidth, contextLines int) displayDiff {
	parts := diffLines(oldLines, newLines)
	var output []string
	firstChangedLine := 0
	oldLineNum := oldStartLine
	newLineNum := newStartLine
	lastWasChange := false
	for i, part := range parts {
		raw := strings.Split(strings.TrimSuffix(part.text, "\n"), "\n")
		if part.text == "" {
			raw = nil
		}
		if part.added || part.removed {
			if firstChangedLine == 0 {
				firstChangedLine = newLineNum
			}
			for _, line := range raw {
				if part.added {
					output = append(output, "+"+padLeft(itoa(newLineNum), lineNumWidth)+" "+line)
					newLineNum++
				} else {
					output = append(output, "-"+padLeft(itoa(oldLineNum), lineNumWidth)+" "+line)
					oldLineNum++
				}
			}
			lastWasChange = true
			continue
		}
		nextPartIsChange := i < len(parts)-1 && (parts[i+1].added || parts[i+1].removed)
		hasLeadingChange := lastWasChange
		hasTrailingChange := nextPartIsChange
		switch {
		case hasLeadingChange && hasTrailingChange:
			if len(raw) <= contextLines*2 {
				for _, line := range raw {
					output = append(output, " "+padLeft(itoa(oldLineNum), lineNumWidth)+" "+line)
					oldLineNum++
					newLineNum++
				}
			} else {
				for _, line := range raw[:contextLines] {
					output = append(output, " "+padLeft(itoa(oldLineNum), lineNumWidth)+" "+line)
					oldLineNum++
					newLineNum++
				}
				output = append(output, " "+strings.Repeat(" ", lineNumWidth)+" ...")
				skipped := len(raw) - contextLines*2
				oldLineNum += skipped
				newLineNum += skipped
				for _, line := range raw[len(raw)-contextLines:] {
					output = append(output, " "+padLeft(itoa(oldLineNum), lineNumWidth)+" "+line)
					oldLineNum++
					newLineNum++
				}
			}
		case hasLeadingChange:
			shown := raw
			if len(shown) > contextLines {
				shown = shown[:contextLines]
			}
			for _, line := range shown {
				output = append(output, " "+padLeft(itoa(oldLineNum), lineNumWidth)+" "+line)
				oldLineNum++
				newLineNum++
			}
			if skipped := len(raw) - len(shown); skipped > 0 {
				output = append(output, " "+strings.Repeat(" ", lineNumWidth)+" ...")
				oldLineNum += skipped
				newLineNum += skipped
			}
		case hasTrailingChange:
			skipped := len(raw) - contextLines
			if skipped < 0 {
				skipped = 0
			}
			if skipped > 0 {
				output = append(output, " "+strings.Repeat(" ", lineNumWidth)+" ...")
				oldLineNum += skipped
				newLineNum += skipped
			}
			for _, line := range raw[skipped:] {
				output = append(output, " "+padLeft(itoa(oldLineNum), lineNumWidth)+" "+line)
				oldLineNum++
				newLineNum++
			}
		default:
			oldLineNum += len(raw)
			newLineNum += len(raw)
		}
		lastWasChange = false
	}
	return displayDiff{output: output, firstChangedLine: firstChangedLine}
}
