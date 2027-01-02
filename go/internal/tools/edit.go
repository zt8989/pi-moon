// edit — the pi edit face: LF-normalized exact matching (with the NFKC
// fuzzy fallback), CRLF/BOM-preserving splice back into the original,
// uniqueness and overlap enforcement, and the display diff riding in the
// details face.
package tools

import (
	"context"
	"os"

	"github.com/zt8989/pi-moon/go/internal/message"
	"github.com/zt8989/pi-moon/go/internal/sys"
)

func executeEdit(ctx context.Context, cwd string, args map[string]any, _ Options) (Result, error) {
	if err := ctx.Err(); err != nil {
		return Result{}, errText("Operation aborted")
	}
	rawPath, _ := argString(args, "path")
	edits, invalid := argEdits(args, "edit")
	if invalid != nil {
		return *invalid, nil
	}
	if len(edits) == 0 {
		return Result{}, errText("Edit tool input is invalid. edits must contain at least one replacement.")
	}

	// Find the file; the messages name the spelling found.
	candidates := readCandidates(rawPath, cwd)
	lookup := findExisting(candidates, func(path string) error {
		if _, err := os.Stat(path); err != nil {
			return err
		}
		// Writable is part of the edit contract.
		f, err := os.OpenFile(path, os.O_WRONLY, 0) //nolint:gosec // the path comes from the tool call's arguments
		if err != nil {
			return err
		}
		f.Close()
		return nil
	})
	if lookup.err != nil {
		return Result{}, errText("Could not edit file: " + lookup.spelling + ". " + lookup.err.Error() + ".")
	}
	shown := lookup.spelling
	absolutePath := lookup.absolutePath

	rawContent, err := sys.ReadTextLossy(absolutePath)
	if err != nil {
		return Result{}, err
	}
	if err := ctx.Err(); err != nil {
		return Result{}, errText("Operation aborted")
	}

	// BOM and line endings normalize before matching; the write-back restores
	// both (the model never includes an invisible BOM in oldText, and CRLF
	// files keep their CRLF outside the touched lines).
	bom, withoutBom := SplitBom(rawContent)
	normalizedContent := NormalizeToLF(withoutBom)
	applied, err := ApplyEditsToNormalizedContent(normalizedContent, edits, shown)
	if err != nil {
		return Result{}, err
	}

	// Diff before writing: diff computation cannot fail after the write.
	diff := GenerateEditDiff(applied.BaseContent, applied.NewContent, applied.Replacements, 4)
	if err := ctx.Err(); err != nil {
		return Result{}, errText("Operation aborted")
	}

	// Splice into the original text so untouched lines keep their line
	// endings; without any CR the original is the normalized text.
	var finalContent string
	if withoutBom == normalizedContent {
		finalContent = bom + applied.NewContent
	} else {
		finalContent = bom + ApplyReplacementsToOriginal(withoutBom, applied.Replacements)
	}
	if err := sys.WriteText(absolutePath, finalContent); err != nil {
		return Result{}, err
	}
	plural := "block"
	if len(edits) != 1 {
		plural = "blocks"
	}
	return Result{
		Content:          []message.Content{message.TextContent("Successfully replaced " + itoa(len(edits)) + " " + plural + " in " + shown + ".")},
		Diff:             diff.Diff,
		Patch:            diff.Patch,
		FirstChangedLine: diff.FirstChangedLine,
	}, nil
}

// EditSnippetForModel is the W6 face the oppi plugin reuses: the changed
// lines a model sees after an edit (kept next to the edit implementation so
// the two faces share one diff source).
func EditSnippetForModel(diff string, limit int) string {
	if diff == "" {
		return ""
	}
	if limit <= 0 || len(diff) <= limit {
		return diff
	}
	return diff[:limit] + "\n[... diff cut; read the file to see the rest]"
}
