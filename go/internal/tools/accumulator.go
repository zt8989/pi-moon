// OutputAccumulator — the face of pi core/tools/output-accumulator.ts:
// bounded-memory streaming output. It keeps a decoded tail (capped at twice
// the display limits) for snapshots, spills to a temp file in the OS temp
// directory once the output can no longer fit, and answers tail-truncated
// snapshots while the process is still running.
package tools

import (
	"bytes"
	cryptorand "crypto/rand"
	"os"
	"path/filepath"
	"sync"
	"time"
	"unicode/utf8"
)

// OutputFileResult is where full output went: a file, or why it could not be
// saved (pi OutputFileResult).
type OutputFileResult struct {
	// Saved is false when the file could not be kept; then Error says why.
	Saved bool
	Path  string
	Error string
}

// OutputSnapshot is one display-shaped view of the accumulated output.
type OutputSnapshot struct {
	Content       string
	Truncation    TruncationResult
	FullOutput    *OutputFileResult
	LastLineBytes int
}

// OutputAccumulatorOptions tune the limits and the temp file naming.
type OutputAccumulatorOptions struct {
	MaxLines       int
	MaxBytes       int
	TempFilePrefix string // default "pi-output"
}

// OutputAccumulator tracks streaming output with bounded memory.
type OutputAccumulator struct {
	maxLines       int
	maxBytes       int
	maxRolling     int
	tempFilePrefix string

	mu                       sync.Mutex
	rawChunks                [][]byte
	tailText                 string
	tailStartsAtLineBoundary bool
	totalRawBytes            int
	totalDecodedBytes        int
	completedLines           int
	totalLines               int
	currentLineBytes         int
	hasOpenLine              bool
	finished                 bool
	file                     *outputFile
	decoder                  streamDecoder
}

// outputFile is the spilled face of the full output.
type outputFile struct {
	result OutputFileResult
	f      *os.File
}

// NewOutputAccumulator builds an accumulator with the display limits.
func NewOutputAccumulator(opts OutputAccumulatorOptions) *OutputAccumulator {
	if opts.MaxLines <= 0 {
		opts.MaxLines = DefaultMaxLines
	}
	if opts.MaxBytes <= 0 {
		opts.MaxBytes = DefaultMaxBytes
	}
	if opts.TempFilePrefix == "" {
		opts.TempFilePrefix = "pi-output"
	}
	return &OutputAccumulator{
		maxLines:                 opts.MaxLines,
		maxBytes:                 opts.MaxBytes,
		maxRolling:               max(opts.MaxBytes*2, 1),
		tempFilePrefix:           opts.TempFilePrefix,
		tailStartsAtLineBoundary: true,
	}
}

// Append feeds one raw output chunk.
func (a *OutputAccumulator) Append(data []byte) {
	a.mu.Lock()
	defer a.mu.Unlock()
	if a.finished {
		return
	}
	a.totalRawBytes += len(data)
	a.appendDecodedText(a.decoder.decode(data))

	useFile := a.file != nil || a.shouldUseTempFile()
	if useFile {
		a.ensureTempFileLocked()
		a.file.write(data)
	} else if len(data) > 0 {
		a.rawChunks = append(a.rawChunks, append([]byte(nil), data...))
	}
}

// Finish marks the stream complete (flushes the streaming decoder).
func (a *OutputAccumulator) Finish() {
	a.mu.Lock()
	defer a.mu.Unlock()
	if a.finished {
		return
	}
	a.finished = true
	a.appendDecodedText(a.decoder.flush())
	if a.shouldUseTempFile() {
		a.ensureTempFileLocked()
	}
}

// Snapshot returns the tail-truncated display view. With persist set, a
// truncated snapshot also makes sure the full output is being written to a
// file (pi persistIfTruncated).
func (a *OutputAccumulator) Snapshot(persist bool) OutputSnapshot {
	a.mu.Lock()
	defer a.mu.Unlock()
	tail := TruncateTail(a.retainedText(), a.maxLines, a.maxBytes)
	truncated := a.totalLines > a.maxLines || a.totalDecodedBytes > a.maxBytes
	truncatedBy := ""
	if truncated {
		truncatedBy = tail.TruncatedBy
		if truncatedBy == "" {
			if a.totalDecodedBytes > a.maxBytes {
				truncatedBy = "bytes"
			} else {
				truncatedBy = "lines"
			}
		}
	}
	truncation := tail
	truncation.Truncated = truncated
	truncation.TruncatedBy = truncatedBy
	truncation.TotalLines = a.totalLines
	truncation.TotalBytes = a.totalDecodedBytes
	truncation.MaxLines = a.maxLines
	truncation.MaxBytes = a.maxBytes
	if persist && truncation.Truncated {
		a.ensureTempFileLocked()
	}
	snapshot := OutputSnapshot{
		Content:       truncation.Content,
		Truncation:    truncation,
		LastLineBytes: a.currentLineBytes,
	}
	if a.file != nil {
		file := a.file.result
		snapshot.FullOutput = &file
	}
	return snapshot
}

// CloseTempFile flushes and closes the spill file. A failed file shows up as
// failed in later snapshots, never as an error here (pi closeTempFile).
func (a *OutputAccumulator) CloseTempFile() {
	a.mu.Lock()
	defer a.mu.Unlock()
	a.closeTempFileLocked()
}

func (a *OutputAccumulator) closeTempFileLocked() {
	if a.file == nil {
		return
	}
	a.file.close()
}

// ReadFullOutput returns the complete output for callers that can take more
// than the display snapshot (pi readFullOutput): output past maxBytes keeps
// its first and last maxBytes/2 bytes around an omission marker. Call after
// Finish and CloseTempFile.
func (a *OutputAccumulator) ReadFullOutput(maxBytes int) (string, bool) {
	a.mu.Lock()
	defer a.mu.Unlock()
	if a.file == nil {
		var buf bytes.Buffer
		for _, chunk := range a.rawChunks {
			buf.Write(chunk)
		}
		return buf.String(), false
	}
	if !a.file.result.Saved {
		return a.readRetainedOutput(maxBytes)
	}
	data, err := os.ReadFile(a.file.result.Path)
	if err != nil {
		return a.readRetainedOutput(maxBytes)
	}
	if len(data) <= maxBytes {
		return string(data), false
	}
	headBytes := maxBytes / 2
	tailBytes := maxBytes - headBytes
	head := string(data[:cutValidPrefix(data, headBytes)])
	tailData := data[len(data)-tailBytes:]
	start := 0
	for start < len(tailData) && isContinuation(tailData[start]) {
		start++
	}
	omitted := len(data) - headBytes - tailBytes
	return head + "\n\n[... " + itoa(omitted) + " bytes omitted ...]\n\n" + string(tailData[start:]), true
}

// LastLineBytes is the byte size of the line currently being read (pi
// getLastLineBytes, for the partial-line truncation notice).
func (a *OutputAccumulator) LastLineBytes() int {
	a.mu.Lock()
	defer a.mu.Unlock()
	return a.currentLineBytes
}

// TempDir is where spill files go (the OS temp directory; pi output-files.ts).
func (a *OutputAccumulator) tempPath() string {
	return filepath.Join(os.TempDir(), a.tempFilePrefix+"-"+randomHex()+".log")
}

func (a *OutputAccumulator) appendDecodedText(text string) {
	if text == "" {
		return
	}
	bytesCount := len(text)
	a.totalDecodedBytes += bytesCount
	a.tailText += text
	if len(a.tailText) > a.maxRolling*2 {
		a.trimTail()
	}
	newlines := stringsCount(text, '\n')
	if newlines == 0 {
		a.currentLineBytes += bytesCount
		a.hasOpenLine = true
	} else {
		a.completedLines += newlines
		lastNewline := stringsLastIndex(text, '\n')
		rest := text[lastNewline+1:]
		a.currentLineBytes = len(rest)
		a.hasOpenLine = len(rest) > 0
	}
	a.totalLines = a.completedLines
	if a.hasOpenLine {
		a.totalLines++
	}
}

func (a *OutputAccumulator) trimTail() {
	text := a.tailText
	if len(text) <= a.maxRolling {
		return
	}
	start := len(text) - a.maxRolling
	for start < len(text) && isContinuation(text[start]) {
		start++
	}
	if start > 0 {
		a.tailStartsAtLineBoundary = text[start-1] == '\n'
	}
	a.tailText = text[start:]
}

// retainedText is the tail clipped to a line boundary for display; when only
// the end of one over-long line (plus blanks) remains, the unclipped tail
// wins so the line's end still shows (pi getRetainedText).
func (a *OutputAccumulator) retainedText() string {
	clipped := a.snapshotText()
	if clipped == "" || isBlankLine(clipped) {
		return a.tailText
	}
	return clipped
}

func (a *OutputAccumulator) snapshotText() string {
	if a.tailStartsAtLineBoundary {
		return a.tailText
	}
	firstNewline := stringsIndex(a.tailText, '\n')
	if firstNewline == -1 {
		return a.tailText
	}
	return a.tailText[firstNewline+1:]
}

func (a *OutputAccumulator) readRetainedOutput(maxBytes int) (string, bool) {
	text := a.retainedText()
	if len(text) > maxBytes {
		start := len(text) - maxBytes
		for start < len(text) && isContinuation(text[start]) {
			start++
		}
		text = text[start:]
	}
	omitted := a.totalDecodedBytes - len(text)
	if omitted <= 0 {
		return text, false
	}
	return "[... " + itoa(omitted) + " bytes omitted ...]\n\n" + text, true
}

func (a *OutputAccumulator) shouldUseTempFile() bool {
	return a.totalRawBytes > a.maxBytes || a.totalDecodedBytes > a.maxBytes || a.totalLines > a.maxLines
}

func (a *OutputAccumulator) ensureTempFileLocked() {
	if a.file != nil {
		return
	}
	path := a.tempPath()
	f, err := os.OpenFile(path, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0o600)
	if err != nil {
		a.file = &outputFile{result: OutputFileResult{Saved: false, Error: err.Error()}}
		return
	}
	a.file = &outputFile{
		result: OutputFileResult{Saved: true, Path: path},
		f:      f,
	}
	for _, chunk := range a.rawChunks {
		a.file.write(chunk)
	}
	a.rawChunks = nil
}

func (o *outputFile) write(data []byte) {
	if o.f == nil || !o.result.Saved {
		return
	}
	if _, err := o.f.Write(data); err != nil {
		o.fail(err.Error())
	}
}

func (o *outputFile) close() {
	if o.f == nil {
		return
	}
	if err := o.f.Close(); err != nil && o.result.Saved {
		o.fail(err.Error())
		return
	}
	o.f = nil
}

func (o *outputFile) fail(message string) {
	if !o.result.Saved {
		return
	}
	o.result = OutputFileResult{Saved: false, Error: message}
	// A partial file would pass for the full output; remove it.
	if o.f != nil {
		_ = o.f.Close()
		o.f = nil
	}
	if o.result.Path != "" {
		_ = os.Remove(o.result.Path)
	}
}

// streamDecoder decodes chunked UTF-8 the way TextDecoder({stream:true})
// does: an incomplete trailing sequence is held back for the next chunk.
type streamDecoder struct {
	pending []byte
}

func (d *streamDecoder) decode(data []byte) string {
	if len(d.pending) > 0 {
		data = append(append([]byte(nil), d.pending...), data...)
		d.pending = nil
	}
	// Find the longest prefix that is valid UTF-8; hold back an incomplete
	// trailing sequence.
	end := len(data)
	for end > 0 {
		if utf8.Valid(data[:end]) {
			break
		}
		// The invalid byte is the start of a truncated trailing sequence;
		// back up to it.
		start := end - 1
		for start > 0 && isContinuation(data[start]) {
			start--
		}
		d.pending = append([]byte(nil), data[start:]...)
		end = start
		break
	}
	return string(data[:end])
}

// Flush decodes any held-back bytes when the stream ends (bad bytes become
// U+FFFD, the lossy face).
func (d *streamDecoder) flush() string {
	if len(d.pending) == 0 {
		return ""
	}
	out := string(d.pending)
	d.pending = nil
	return out
}

// cutValidPrefix returns the length of the longest valid-UTF-8 prefix of
// data not past limit (pi's TextDecoder({stream:true}) face for file cuts).
func cutValidPrefix(data []byte, limit int) int {
	end := limit
	if end > len(data) {
		end = len(data)
	}
	for end > 0 && end < len(data) && isContinuation(data[end]) {
		end--
	}
	if end > 0 {
		start := end - 1
		for start > 0 && isContinuation(data[start]) {
			start--
		}
		if size := utf8SequenceSize(data[start]); size > 0 && end-start < size {
			end = start
		}
	}
	return end
}

func utf8SequenceSize(lead byte) int {
	switch {
	case lead&0x80 == 0:
		return 1
	case lead&0xE0 == 0xC0:
		return 2
	case lead&0xF0 == 0xE0:
		return 3
	case lead&0xF8 == 0xF0:
		return 4
	default:
		return 0
	}
}

func stringsCount(text string, needle byte) int {
	count := 0
	for i := 0; i < len(text); i++ {
		if text[i] == needle {
			count++
		}
	}
	return count
}

func stringsIndex(text string, needle byte) int {
	for i := 0; i < len(text); i++ {
		if text[i] == needle {
			return i
		}
	}
	return -1
}

func stringsLastIndex(text string, needle byte) int {
	for i := len(text) - 1; i >= 0; i-- {
		if text[i] == needle {
			return i
		}
	}
	return -1
}

// randomHex produces 16 hex chars (crypto/rand; os temp collisions fail the
// O_EXCL open, which the accumulator reports as a failed file, exactly like
// pi's wx flag).
func randomHex() string {
	var buf [8]byte
	if _, err := cryptorand.Read(buf[:]); err != nil {
		// Fall back to time-based uniqueness; the O_EXCL open still guards.
		nanos := time.Now().UnixNano()
		for i := range buf {
			buf[i] = byte(nanos >> (uint(i%8) * 8))
		}
	}
	const hexDigits = "0123456789abcdef"
	out := make([]byte, 16)
	for i, b := range buf {
		out[i*2] = hexDigits[b>>4]
		out[i*2+1] = hexDigits[b&0x0F]
	}
	return string(out)
}
