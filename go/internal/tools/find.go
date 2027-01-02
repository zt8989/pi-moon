// find — the pi find face: fd with --glob respecting .gitignore when fd is
// on PATH; otherwise a self-written traversal with doublestar glob semantics
// (X6: `*`/`?`/`**`/`[...]`, gitignore only honored on the fd face).
package tools

import (
	"context"
	"io/fs"
	"os"
	"path/filepath"
	"strings"
	"time"

	"github.com/bmatcuk/doublestar/v4"
	"github.com/zt8989/pi-moon/go/internal/message"
	"github.com/zt8989/pi-moon/go/internal/sys"
)

func executeFind(ctx context.Context, cwd string, args map[string]any, opts Options) (Result, error) {
	pattern, _ := argString(args, "pattern")
	searchDir, _ := argString(args, "path")
	limit, hasLimit := argNumber(args, "limit")

	candidates := readCandidates(searchDirOrDot(searchDir), cwd)
	lookup := findExisting(candidates, func(path string) error {
		if _, err := os.Stat(path); err != nil {
			return err
		}
		return nil
	})
	if lookup.err != nil {
		return Result{}, errText("Path not found: " + lookup.absolutePath)
	}
	searchPath := lookup.absolutePath

	effectiveLimit := 1000
	if hasLimit {
		effectiveLimit = maxInt(1, int(limit))
	}

	var results []string
	limitReached := false
	if fdPath, ok := sys.ExecutableOnPath("fd"); ok {
		results, limitReached = findWithFd(ctx, fdPath, pattern, searchPath, effectiveLimit, envOf(opts))
	} else {
		results, limitReached = findWithGlob(pattern, searchPath, effectiveLimit)
	}

	if len(results) == 0 {
		return Result{Content: []message.Content{message.TextContent("No files found matching pattern")}}, nil
	}

	rawOutput := strings.Join(results, "\n")
	truncation := TruncateHead(rawOutput, DefaultMaxLines, DefaultMaxBytes)
	output := truncation.Content
	var notices []string
	if limitReached {
		notices = append(notices, itoa(effectiveLimit)+" results limit reached. Use limit="+itoa(effectiveLimit*2)+" for more, or refine pattern")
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

// findWithFd runs fd the pi way: hidden files included, .gitignore honored
// inside git repos (and forced outside them via --no-require-git), smart
// case, path patterns anchored at the search root.
func findWithFd(ctx context.Context, fdPath, pattern, searchPath string, limit int, env []string) ([]string, bool) {
	fdArgs := []string{"--color=never", "--hidden"}

	// fd ignores .gitignore outside git repos by default; pi keeps git-aware
	// behavior inside repos so parent rules stop at nested boundaries
	// (pi #5960) and forces the rules outside.
	insideGitRepo := false
	for current := searchPath; ; {
		if sys.Exists(filepath.Join(current, ".git")) {
			insideGitRepo = true
			break
		}
		parent := filepath.Dir(current)
		if parent == current {
			break
		}
		current = parent
	}
	if !insideGitRepo {
		fdArgs = append(fdArgs, "--no-require-git")
	}

	effectivePattern := pattern
	if isWindowsHost() {
		effectivePattern = strings.ReplaceAll(effectivePattern, "\\", "/")
	}
	for strings.HasPrefix(effectivePattern, "./") {
		effectivePattern = strings.TrimPrefix(effectivePattern, "./")
	}
	isPathPattern := strings.Contains(effectivePattern, "/")
	fdArgs = append(fdArgs, "--base-directory", searchPath)
	fdPattern := effectivePattern
	if isPathPattern {
		fdArgs = append(fdArgs, "--full-path", "--type", "f")
		// fd lists every regular non-ignored file; anchor-filter below via
		// doublestar so relative path patterns ("src/**/*.ts", "src/*.ts")
		// match identically on Windows and Unix without fd version quirks.
		fdPattern = "*"
	}
	// Smart case: an all-lowercase pattern matches case-insensitively.
	if fdPattern == strings.ToLower(fdPattern) && !isPathPattern {
		fdArgs = append(fdArgs, "--ignore-case")
	}
	fdArgs = append(fdArgs, "--glob", fdPattern, "--", ".")

	run, err := sys.RunCapture(ctx, searchPath, env, fdPath, fdArgs, 60*time.Second)
	if err != nil {
		return findWithGlob(pattern, searchPath, limit)
	}
	var results []string
	limitReached := false
	for _, line := range strings.Split(run.Stdout, "\n") {
		line = strings.TrimSpace(line)
		if line == "" {
			continue
		}
		rel := relativizeFindResultPath(line, searchPath)
		if isPathPattern {
			// Strip a leading "./" if fd emitted one before matching.
			rel = strings.TrimPrefix(rel, "./")
			matched, matchErr := doublestar.Match(effectivePattern, rel)
			if matchErr != nil || !matched {
				continue
			}
		}
		if len(results) >= limit {
			limitReached = true
			break
		}
		results = append(results, rel)
	}
	return results, limitReached
}

// relativizeFindResultPath relativizes a result against the search root and
// normalizes to posix separators (pi relativizeFindResultPath).
func relativizeFindResultPath(resultPath, searchPath string) string {
	hadTrailingSeparator := strings.HasSuffix(resultPath, string(filepath.Separator)) ||
		(filepath.Separator == '\\' && strings.HasSuffix(resultPath, "/"))
	relative := resultPath
	if filepath.IsAbs(resultPath) {
		if rel, err := filepath.Rel(searchPath, resultPath); err == nil {
			relative = rel
		}
	}
	posixPath := filepath.ToSlash(relative)
	if hadTrailingSeparator && !strings.HasSuffix(posixPath, "/") {
		posixPath += "/"
	}
	return posixPath
}

func isWindowsHost() bool {
	return filepath.Separator == '\\'
}

// findWithGlob is the no-fd fallback (X6): doublestar over a self-written
// traversal; node_modules / .git stay excluded, .gitignore is not read.
func findWithGlob(pattern, searchPath string, limit int) ([]string, bool) {
	effective := pattern
	if !strings.Contains(effective, "/") {
		effective = "**/" + effective
	}
	if filepath.IsAbs(effective) {
		if rel, err := filepath.Rel(searchPath, effective); err == nil && !strings.HasPrefix(rel, "..") {
			effective = filepath.ToSlash(rel)
		}
	}
	var results []string
	limitHit := false
	_ = doublestar.GlobWalk(os.DirFS(searchPath), effective, func(path string, d os.DirEntry) error {
		if d.IsDir() {
			return nil
		}
		if isIgnoredFindPath(path) {
			return nil
		}
		if len(results) >= limit {
			limitHit = true
			return fs.SkipAll
		}
		results = append(results, filepath.ToSlash(path))
		return nil
	})
	return results, limitHit
}

// isIgnoredFindPath keeps the traversal out of dependency and VCS trees.
func isIgnoredFindPath(path string) bool {
	return strings.Contains(path, "node_modules/") ||
		strings.HasPrefix(path, "node_modules") ||
		strings.Contains(path, ".git/") ||
		strings.HasPrefix(path, ".git")
}
