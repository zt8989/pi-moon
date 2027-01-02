// read — the pi read face: text files with offset/limit and the truncation
// continuation notices, images scaled to the inline limits with a naming
// note, and the over-long-first-line sed hint.
package tools

import (
	"context"
	"math"
	"os"
	"strconv"
	"strings"

	"github.com/zt8989/pi-moon/go/internal/message"
	"github.com/zt8989/pi-moon/go/internal/sys"
	"golang.org/x/text/unicode/norm"
)

func executeRead(ctx context.Context, cwd string, args map[string]any, opts Options) (Result, error) {
	rawPath, _ := argString(args, "path")
	candidates := readCandidates(rawPath, cwd)
	lookup := findExisting(candidates, func(path string) error {
		if _, err := os.Stat(path); err != nil {
			return err
		}
		return nil
	})
	if lookup.err != nil {
		return Result{}, lookup.err
	}
	absolutePath := lookup.absolutePath
	spelling := lookup.spelling

	if err := ctx.Err(); err != nil {
		return Result{}, errText("Operation aborted")
	}

	// Images: scale to the inline limits; the note names the file (after
	// several reads the model cannot otherwise tell which image is which).
	if mimeType := DetectImageMimeType(absolutePath); mimeType != "" {
		data, err := os.ReadFile(absolutePath)
		if err != nil {
			return Result{}, err
		}
		processed := ProcessImage(data, mimeType)
		if !processed.Ok {
			return Result{Content: []message.Content{
				message.TextContent("Read image file " + spelling + " [" + mimeType + "]\n" + processed.Message),
			}}, nil
		}
		note := "Read image file " + spelling + " [" + processed.MimeType + "]"
		if len(processed.Hints) > 0 {
			note += "\n" + strings.Join(processed.Hints, "\n")
		}
		return Result{Content: []message.Content{
			message.TextContent(note),
			message.ImageContent("data:" + processed.MimeType + ";base64," + processed.Data),
		}}, nil
	}

	// Text face (pi read.ts: allLines = text.split("\n"); offset is
	// 1-indexed; past-the-end is an error).
	text, err := sys.ReadTextLossy(absolutePath)
	if err != nil {
		return Result{}, err
	}
	if err := ctx.Err(); err != nil {
		return Result{}, errText("Operation aborted")
	}
	allLines := strings.Split(text, "\n")
	totalFileLines := len(allLines)

	offset, hasOffset := argNumber(args, "offset")
	limit, hasLimit := argNumber(args, "limit")
	// pi: offset is 1-indexed; past-the-end is an error. Guard against extreme
	// values overflowing int before bounds-checking.
	startLine := 0
	if hasOffset && !math.IsNaN(offset) && !math.IsInf(offset, 0) {
		if offset >= float64(totalFileLines+1) {
			startLine = totalFileLines
		} else if offset >= 1 {
			startLine = int(offset) - 1
		}
	}
	if startLine >= totalFileLines {
		return Result{}, errText("Offset " + formatNumber(offset) + " is beyond end of file (" + itoa(totalFileLines) + " lines total)")
	}
	startLineDisplay := startLine + 1

	// Mirror pi read.ts (JS Array.prototype.slice(startLine, endLine)):
	// endLine = min(startLine + limit, totalFileLines); when endLine < 0, JS
	// resolves it relative to totalFileLines (e.g. limit=-1 selects all lines
	// except the last), then clamps the slice end into [startLine, totalFileLines].
	sliceEnd := totalFileLines
	var rawUserLimitedLines int
	hasRawUserLimit := false
	if hasLimit && !math.IsNaN(limit) && !math.IsInf(limit, 0) {
		var rawEnd int
		switch {
		case limit < 0:
			// Keep rawEnd = startLine + limit (clamped only to avoid int
			// overflow when limit <= -1e9); JS slice then maps end < 0 to
			// max(totalFileLines + end, 0) -> empty before startLine.
			if limit <= -1e9 {
				rawEnd = -1_000_000_000
			} else {
				rawEnd = startLine + int(limit)
			}
		case limit >= float64(totalFileLines-startLine):
			rawEnd = totalFileLines
		default:
			rawEnd = startLine + int(limit)
		}
		resolvedEnd := rawEnd
		if resolvedEnd < 0 {
			resolvedEnd = totalFileLines + resolvedEnd
		}
		sliceEnd = resolvedEnd
		if sliceEnd < startLine {
			sliceEnd = startLine
		}
		if sliceEnd > totalFileLines {
			sliceEnd = totalFileLines
		}
		rawUserLimitedLines = rawEnd - startLine
		hasRawUserLimit = true
	}
	selected := strings.Join(allLines[startLine:sliceEnd], "\n")

	truncation := TruncateHead(selected, DefaultMaxLines, DefaultMaxBytes)
	var outputText string
	switch {
	case truncation.FirstLineExceedsLimit:
		// First line alone over the byte limit: point the model at bash.
		firstLineSize := FormatSize(len(allLines[startLine]))
		outputText = "[Line " + itoa(startLineDisplay) + " is " + firstLineSize +
			", exceeds " + FormatSize(DefaultMaxBytes) + " limit. Use bash: sed -n '" +
			itoa(startLineDisplay) + "p' " + spelling + " | head -c " + itoa(DefaultMaxBytes) + "]"
	case truncation.Truncated:
		endLineDisplay := startLineDisplay + truncation.OutputLines - 1
		nextOffset := endLineDisplay + 1
		outputText = truncation.Content
		if truncation.TruncatedBy == "lines" {
			outputText += "\n\n[Showing lines " + itoa(startLineDisplay) + "-" + itoa(endLineDisplay) +
				" of " + itoa(totalFileLines) + ". Use offset=" + itoa(nextOffset) + " to continue.]"
		} else {
			outputText += "\n\n[Showing lines " + itoa(startLineDisplay) + "-" + itoa(endLineDisplay) +
				" of " + itoa(totalFileLines) + " (" + FormatSize(DefaultMaxBytes) + " limit). Use offset=" +
				itoa(nextOffset) + " to continue.]"
		}
	case hasRawUserLimit && startLine+rawUserLimitedLines < totalFileLines:
		// A user-specified limit stopped early; the file still has content.
		remaining := totalFileLines - (startLine + rawUserLimitedLines)
		nextOffset := startLine + rawUserLimitedLines + 1
		outputText = truncation.Content + "\n\n[" + itoa(remaining) +
			" more lines in file. Use offset=" + itoa(nextOffset) + " to continue.]"
	default:
		outputText = truncation.Content
	}
	result := Result{Content: []message.Content{message.TextContent(outputText)}}
	if truncation.Truncated {
		result.Truncation = &truncation
	}
	return result, nil
}

// formatNumber renders a JSON-decoded float matching JS String(n).
func formatNumber(value float64) string {
	if !math.IsNaN(value) && !math.IsInf(value, 0) && value == float64(int64(value)) {
		return strconv.FormatInt(int64(value), 10)
	}
	return strconv.FormatFloat(value, 'f', -1, 64)
}

func minInt(a, b int) int {
	if a < b {
		return a
	}
	return b
}

// pathCandidate is one spelling of a path a tool was given (pi
// PathCandidate): the spelling as written plus its recovery variants.
type pathCandidate struct {
	Spelling     string
	AbsolutePath string
}

// readCandidates lists where a tool path may name a file, in try order: as
// written, then the NFC/NFD spellings, then the Unicode-space-normalized
// spelling and its NFD face (pi readCandidates' pragmatic core: a model that
// typed a plain space where the name holds U+202F — or the reverse — still
// finds the file).
func readCandidates(filePath, cwd string) []pathCandidate {
	var spellings []string
	add := func(spelling string) {
		for _, existing := range spellings {
			if existing == spelling {
				return
			}
		}
		spellings = append(spellings, spelling)
	}
	add(filePath)
	add(nfcString(filePath))
	add(nfdString(filePath))
	normalized := unicodeSpaceFold(filePath)
	add(normalized)
	add(nfdString(normalized))

	var candidates []pathCandidate
	seen := map[string]bool{}
	for _, spelling := range spellings {
		absolute := sys.ResolvePath(spelling, cwd)
		if !seen[absolute] {
			seen[absolute] = true
			candidates = append(candidates, pathCandidate{Spelling: spelling, AbsolutePath: absolute})
		}
	}
	return candidates
}

// findExisting tries candidates in order with the access probe (pi
// findFile): the first candidate that names something wins.
type lookupResult struct {
	spelling     string
	absolutePath string
	err          error
}

func findExisting(candidates []pathCandidate, access func(string) error) lookupResult {
	var lastErr error
	for _, candidate := range candidates {
		err := access(candidate.AbsolutePath)
		if err == nil {
			return lookupResult{spelling: candidate.Spelling, absolutePath: candidate.AbsolutePath}
		}
		lastErr = err
	}
	if len(candidates) == 0 {
		return lookupResult{err: errText("Path not found")}
	}
	return lookupResult{
		spelling:     candidates[0].Spelling,
		absolutePath: candidates[0].AbsolutePath,
		err:          errText(lastErr.Error()),
	}
}

// unicodeSpaceFold maps the special Unicode spaces models emit for plain
// ones (pi UNICODE_SPACES).
func unicodeSpaceFold(text string) string {
	fold := func(r rune) rune {
		switch r {
		case '\u00A0', '\u2000', '\u2001', '\u2002', '\u2003', '\u2004', '\u2005', '\u2006', '\u2007', '\u2008', '\u2009', '\u200A', '\u202F', '\u205F', '\u3000':
			return ' '
		}
		return r
	}
	return strings.Map(fold, text)
}

// nfcString / nfdString — Unicode normalization for path recovery.
var (
	nfcNorm = norm.NFC
	nfdNorm = norm.NFD
)

func nfcString(text string) string { return nfcNorm.String(text) }
func nfdString(text string) string { return nfdNorm.String(text) }
