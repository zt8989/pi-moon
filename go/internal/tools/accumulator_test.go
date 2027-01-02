// OutputAccumulator face tests — the rolling buffer, the spill file, and the
// snapshot semantics pi output-accumulator.ts defines.
package tools

import (
	"os"
	"strings"
	"testing"
)

func TestAccumulatorSnapshotWithinLimits(t *testing.T) {
	acc := NewOutputAccumulator(OutputAccumulatorOptions{TempFilePrefix: "pi-test"})
	acc.Append([]byte("hello\nworld\n"))
	acc.Finish()
	snapshot := acc.Snapshot(false)
	if snapshot.Content != "hello\nworld\n" || snapshot.Truncation.Truncated {
		t.Fatalf("snapshot = %+v", snapshot)
	}
	if snapshot.FullOutput != nil {
		t.Fatalf("no file expected: %+v", snapshot.FullOutput)
	}
}

func TestAccumulatorSpillsToFileOverByteLimit(t *testing.T) {
	acc := NewOutputAccumulator(OutputAccumulatorOptions{MaxBytes: 64, TempFilePrefix: "pi-test"})
	acc.Append([]byte(strings.Repeat("A", 100) + "\n"))
	acc.Finish()
	snapshot := acc.Snapshot(true)
	if !snapshot.Truncation.Truncated {
		t.Fatalf("snapshot = %+v", snapshot)
	}
	if snapshot.FullOutput == nil || !snapshot.FullOutput.Saved {
		t.Fatalf("full output = %+v", snapshot.FullOutput)
	}
	path := snapshot.FullOutput.Path
	defer os.Remove(path)
	data, err := os.ReadFile(path)
	if err != nil || !strings.Contains(string(data), strings.Repeat("A", 100)) {
		t.Fatalf("spill file = %v %q", err, string(data))
	}
	acc.CloseTempFile()
}

func TestAccumulatorTailTruncationKeepsLastLines(t *testing.T) {
	acc := NewOutputAccumulator(OutputAccumulatorOptions{MaxLines: 5, MaxBytes: 1 << 20, TempFilePrefix: "pi-test"})
	acc.Append([]byte("1\n2\n3\n4\n5\n"))
	acc.Finish()
	snapshot := acc.Snapshot(true)
	if snapshot.Truncation.Truncated || snapshot.Content != "1\n2\n3\n4\n5\n" {
		t.Fatalf("within line limit: %+v", snapshot)
	}
	acc2 := NewOutputAccumulator(OutputAccumulatorOptions{MaxLines: 2, MaxBytes: 1 << 20, TempFilePrefix: "pi-test"})
	acc2.Append([]byte("1\n2\n3\n4\n5"))
	acc2.Finish()
	snapshot2 := acc2.Snapshot(true)
	if snapshot2.Content != "4\n5" || snapshot2.Truncation.TruncatedBy != "lines" {
		t.Fatalf("tail = %+v", snapshot2)
	}
	if snapshot2.FullOutput != nil {
		os.Remove(snapshot2.FullOutput.Path)
	}
}

func TestAccumulatorRollingTailDropsOldBytes(t *testing.T) {
	acc := NewOutputAccumulator(OutputAccumulatorOptions{MaxBytes: 1024, TempFilePrefix: "pi-test"})
	acc.Append([]byte(strings.Repeat("A", 4096) + "\nTAIL-MARKER\n"))
	acc.Finish()
	snapshot := acc.Snapshot(true)
	if !strings.Contains(snapshot.Content, "TAIL-MARKER") {
		t.Fatalf("tail lost: %q", snapshot.Content)
	}
	if snapshot.Truncation.Truncated {
		// total lines = 2, bytes = 4107 > 1024 → truncated with file.
		if snapshot.FullOutput == nil {
			t.Fatalf("spill expected: %+v", snapshot)
		}
		os.Remove(snapshot.FullOutput.Path)
	}
}

func TestAccumulatorReadFullOutputOmissionMarker(t *testing.T) {
	acc := NewOutputAccumulator(OutputAccumulatorOptions{MaxBytes: 8192, TempFilePrefix: "pi-test"})
	acc.Append([]byte(strings.Repeat("A", 10000)))
	acc.Finish()
	acc.CloseTempFile()
	full, truncated := acc.ReadFullOutput(1024)
	if !truncated || !strings.Contains(full, "bytes omitted ...") {
		t.Fatalf("full = %v, truncated = %v", len(full), truncated)
	}
}

func TestAccumulatorUTF8SplitAcrossChunks(t *testing.T) {
	acc := NewOutputAccumulator(OutputAccumulatorOptions{TempFilePrefix: "pi-test"})
	data := []byte("中文输出")
	acc.Append(data[:2]) // split inside the first multi-byte character
	acc.Append(data[2:])
	acc.Finish()
	snapshot := acc.Snapshot(false)
	if snapshot.Content != "中文输出" {
		t.Fatalf("content = %q", snapshot.Content)
	}
}
