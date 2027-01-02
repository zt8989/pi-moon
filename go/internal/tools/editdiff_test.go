// Edit machinery tests — normalizeToLF matching, the fuzzy fallback, CRLF /
// BOM preservation, uniqueness and overlap enforcement, and the diff faces
// (pi edit.ts / edit-diff.ts observable semantics).
package tools

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func editFixtureIn(t *testing.T, dir, content string) string {
	t.Helper()
	path := filepath.Join(dir, "fixture.txt")
	if err := os.WriteFile(path, []byte(content), 0o644); err != nil {
		t.Fatal(err)
	}
	return path
}

func runEdit(t *testing.T, cwd, args string) Result {
	t.Helper()
	return Execute(t.Context(), cwd, toolCall("edit", args), Options{})
}

func TestEditNormalizedMatchingSplicesCRLFBack(t *testing.T) {
	dir := t.TempDir()
	path := editFixtureIn(t, dir, "one\r\ntwo\r\nthree\r\n")
	result := runEdit(t, dir, `{"path":"`+filepath.ToSlash(fixtureRel(dir, path))+`","edits":[{"oldText":"two","newText":"TWO"}]}`)
	if result.IsError {
		t.Fatalf("edit failed: %v", result.Content)
	}
	data, _ := os.ReadFile(path)
	// Untouched lines keep CRLF; the written result keeps the whole face.
	if string(data) != "one\r\nTWO\r\nthree\r\n" {
		t.Fatalf("content = %q", string(data))
	}
	if result.Diff == "" || !strings.Contains(result.Diff, "+") {
		t.Fatalf("diff = %q", result.Diff)
	}
}

func fixtureRel(dir, path string) string {
	rel, err := filepath.Rel(dir, path)
	if err != nil {
		return path
	}
	return rel
}

func TestEditPreservesBOM(t *testing.T) {
	dir := t.TempDir()
	editFixtureIn(t, dir, "\uFEFFone\ntwo\n")
	result := runEdit(t, dir, `{"path":"fixture.txt","edits":[{"oldText":"two","newText":"TWO"}]}`)
	if result.IsError {
		t.Fatalf("edit failed: %v", result.Content)
	}
	data, _ := os.ReadFile(filepath.Join(dir, "fixture.txt"))
	if string(data) != "\uFEFFone\nTWO\n" {
		t.Fatalf("content = %q", string(data))
	}
}

func TestEditDuplicateOldTextRejected(t *testing.T) {
	dir := t.TempDir()
	editFixtureIn(t, dir, "a\nb\na\n")
	result := runEdit(t, dir, `{"path":"fixture.txt","edits":[{"oldText":"a","newText":"z"}]}`)
	if !result.IsError {
		t.Fatal("duplicate oldText must fail")
	}
	if !strings.Contains(result.Content[0].Text, "occurrences of the text") {
		t.Fatalf("message = %v", result.Content[0].Text)
	}
}

func TestEditNotFoundMessage(t *testing.T) {
	dir := t.TempDir()
	editFixtureIn(t, dir, "alpha\nbeta\n")
	result := runEdit(t, dir, `{"path":"fixture.txt","edits":[{"oldText":"gamma","newText":"z"}]}`)
	if !result.IsError || !strings.Contains(result.Content[0].Text, "Could not find the exact text") {
		t.Fatalf("message = %v", result.Content[0].Text)
	}
}

func TestEditMultiEditOverlapRejected(t *testing.T) {
	dir := t.TempDir()
	editFixtureIn(t, dir, "alpha beta gamma\n")
	result := runEdit(t, dir, `{"path":"fixture.txt","edits":[{"oldText":"alpha","newText":"A"},{"oldText":"beta","newText":"B"}]}`)
	if result.IsError {
		t.Fatalf("disjoint edits must pass: %v", result.Content[0].Text)
	}
	overlapping := runEdit(t, dir, `{"path":"fixture.txt","edits":[{"oldText":"A B","newText":"X"},{"oldText":"B","newText":"Y"}]}`)
	if !overlapping.IsError || !strings.Contains(overlapping.Content[0].Text, "overlap") {
		t.Fatalf("overlap message = %v", overlapping.Content[0].Text)
	}
}

func TestEditFuzzyMatchTrailingWhitespace(t *testing.T) {
	dir := t.TempDir()
	editFixtureIn(t, dir, "function f() {   \n  return 1;\n}\n")
	result := runEdit(t, dir, `{"path":"fixture.txt","edits":[{"oldText":"function f() {\n  return 1;\n}","newText":"function f() {\n  return 2;\n}"}]}`)
	if result.IsError {
		t.Fatalf("fuzzy edit failed: %v", result.Content[0].Text)
	}
	data, _ := os.ReadFile(filepath.Join(dir, "fixture.txt"))
	if !strings.Contains(string(data), "return 2;") {
		t.Fatalf("content = %q", string(data))
	}
}

func TestEditLegacySingleEditArgumentsFold(t *testing.T) {
	dir := t.TempDir()
	editFixtureIn(t, dir, "one\ntwo\n")
	result := runEdit(t, dir, `{"path":"fixture.txt","oldText":"two","newText":"TWO"}`)
	if result.IsError {
		t.Fatalf("legacy edit failed: %v", result.Content[0].Text)
	}
	data, _ := os.ReadFile(filepath.Join(dir, "fixture.txt"))
	if string(data) != "one\nTWO\n" {
		t.Fatalf("content = %q", string(data))
	}
}

// F12: when both edits[] and legacy top-level oldText/newText are supplied,
// pi edit.ts appends the legacy pair as the trailing entry.
func TestEditLegacyAndEditsCombinedAppendsLegacy(t *testing.T) {
	dir := t.TempDir()
	editFixtureIn(t, dir, "one\ntwo\n")
	result := runEdit(t, dir, `{"path":"fixture.txt","edits":[{"oldText":"one","newText":"ONE"}],"oldText":"two","newText":"TWO"}`)
	if result.IsError {
		t.Fatalf("combined edit failed: %v", result.Content[0].Text)
	}
	if got := result.Content[0].Text; got != "Successfully replaced 2 block(s) in fixture.txt." {
		t.Fatalf("message = %q", got)
	}
	data, _ := os.ReadFile(filepath.Join(dir, "fixture.txt"))
	if string(data) != "ONE\nTWO\n" {
		t.Fatalf("content = %q", string(data))
	}
}

func TestEditEmptyEditsRejected(t *testing.T) {
	dir := t.TempDir()
	result := runEdit(t, dir, `{"path":"fixture.txt","edits":[]}`)
	if !result.IsError || !strings.Contains(result.Content[0].Text, "at least one replacement") {
		t.Fatalf("message = %v", result.Content[0].Text)
	}
}

func TestNormalizeForFuzzyMatchFolds(t *testing.T) {
	normalized := NormalizeForFuzzyMatch("smart \u2018quotes\u2019 and \u2014 dash \u00A0 space")
	if strings.ContainsAny(normalized, "‘’“”— ") {
		t.Fatalf("folds left smart characters: %q", normalized)
	}
}

func TestApplyReplacementsToOriginalKeepsCRLFOutside(t *testing.T) {
	original := "a\r\nb\r\nc\r\n"
	normalized := NormalizeToLF(original)
	applied, err := ApplyEditsToNormalizedContent(normalized, []Edit{{OldText: "b", NewText: "x\ny"}}, "f.txt")
	if err != nil {
		t.Fatal(err)
	}
	final := ApplyReplacementsToOriginal(original, applied.Replacements)
	if final != "a\r\nx\r\ny\r\nc\r\n" {
		t.Fatalf("final = %q", final)
	}
}

func TestGenerateUnifiedPatchShape(t *testing.T) {
	base := "one\ntwo\nthree\nfour\nfive\n"
	next := "one\ntwo\nTHREE\nfour\nfive\n"
	patch := GenerateUnifiedPatch(base, next, 1)
	if !strings.Contains(patch, "@@ -2,3 +2,3 @@") {
		t.Fatalf("patch = %q", patch)
	}
	if !strings.Contains(patch, "-three") || !strings.Contains(patch, "+THREE") {
		t.Fatalf("patch = %q", patch)
	}
}
