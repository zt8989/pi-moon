// ls — the pi ls face: entries sorted case-insensitively, "/" suffix for
// directories, dotfiles included, entry limit and byte cap with notices.
package tools

import (
	"context"
	"os"
	"path/filepath"
	"sort"
	"strings"

	"github.com/zt8989/pi-moon/go/internal/message"
	"github.com/zt8989/pi-moon/go/internal/sys"
)

func executeLs(ctx context.Context, cwd string, args map[string]any, opts Options) (Result, error) {
	if err := ctx.Err(); err != nil {
		return Result{}, errText("Operation aborted")
	}
	rawPath, _ := argString(args, "path")
	limit, hasLimit := argNumber(args, "limit")

	candidates := readCandidates(searchDirOrDot(rawPath), cwd)
	lookup := findExisting(candidates, func(path string) error {
		if _, err := os.Stat(path); err != nil {
			return err
		}
		return nil
	})
	if lookup.err != nil {
		return Result{}, errText("Path not found: " + lookup.absolutePath)
	}
	dirPath := lookup.absolutePath

	kind, err := sys.KindOf(dirPath)
	if err != nil {
		return Result{}, errText("Path not found: " + dirPath)
	}
	if kind != sys.KindDirectory {
		return Result{}, errText("Not a directory: " + dirPath)
	}

	effectiveLimit := 500
	if hasLimit {
		effectiveLimit = maxInt(1, int(limit))
	}

	entries, err := sys.ReadDir(dirPath)
	if err != nil {
		return Result{}, errText("Cannot read directory: " + err.Error())
	}
	sort.Slice(entries, func(i, j int) bool {
		return strings.ToLower(entries[i]) < strings.ToLower(entries[j])
	})

	var results []string
	entryLimitReached := false
	for _, entry := range entries {
		if len(results) >= effectiveLimit {
			entryLimitReached = true
			break
		}
		fullPath := filepath.Join(dirPath, entry)
		entryKind, err := sys.KindOf(fullPath)
		if err != nil {
			continue // skip entries we cannot stat
		}
		suffix := ""
		if entryKind == sys.KindDirectory {
			suffix = "/"
		}
		results = append(results, entry+suffix)
	}

	if len(results) == 0 {
		return Result{Content: []message.Content{message.TextContent("(empty directory)")}}, nil
	}

	rawOutput := strings.Join(results, "\n")
	truncation := TruncateHead(rawOutput, DefaultMaxLines, DefaultMaxBytes)
	output := truncation.Content
	var notices []string
	if entryLimitReached {
		notices = append(notices, itoa(effectiveLimit)+" entries limit reached. Use limit="+itoa(effectiveLimit*2)+" for more")
	}
	if truncation.Truncated {
		notices = append(notices, FormatSize(DefaultMaxBytes)+" limit reached")
	}
	if len(notices) > 0 {
		output += "\n\n[" + strings.Join(notices, ". ") + "]"
	}
	result := Result{Content: []message.Content{message.TextContent(output)}}
	if truncation.Truncated {
		result.Truncation = &truncation
	}
	return result, nil
}
