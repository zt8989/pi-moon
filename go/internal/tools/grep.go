// grep — the pi grep face: ripgrep JSON events rendered as
// "path:line: text" matches with "-" context lines, the match limit kept
// with its trailing-context window, long lines capped, and the notices
// appended as one bracketed block.
package tools

import (
	"context"
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"time"

	"github.com/zt8989/pi-moon/go/internal/message"
	"github.com/zt8989/pi-moon/go/internal/sys"
)

func executeGrep(ctx context.Context, cwd string, args map[string]any, opts Options) (Result, error) {
	pattern, _ := argString(args, "pattern")
	searchDir, _ := argString(args, "path")
	glob, _ := argString(args, "glob")
	ignoreCase, _ := argBool(args, "ignoreCase")
	literal, _ := argBool(args, "literal")
	context, _ := argNumber(args, "context")
	limit, hasLimit := argNumber(args, "limit")

	rgPath, ok := sys.ExecutableOnPath("rg")
	if !ok {
		return Result{}, errText("ripgrep (rg) is not available and could not be downloaded")
	}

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
	kind, err := sys.KindOf(searchPath)
	if err != nil {
		return Result{}, errText("Path not found: " + searchPath)
	}
	isDirectory := kind == sys.KindDirectory

	effectiveLimit := 100
	if hasLimit {
		effectiveLimit = maxInt(1, int(limit))
	}
	contextValue := 0
	if context > 0 {
		contextValue = int(context)
	}

	// --no-config: the tool contract must not depend on ambient user config
	// (RIPGREP_CONFIG_PATH). rg roots --glob at its own cwd, so a directory
	// search runs inside searchPath searching "." (pi #11807).
	rgArgs := []string{"--no-config", "--json", "--line-number", "--color=never", "--hidden"}
	if ignoreCase {
		rgArgs = append(rgArgs, "--ignore-case")
	}
	if literal {
		rgArgs = append(rgArgs, "--fixed-strings")
	}
	if glob != "" {
		// rg never matches a leading "./"; drop it ("!" negation preserved).
		trimmed := glob
		for strings.HasPrefix(trimmed, "./") {
			trimmed = trimmed[2:]
		}
		if strings.HasPrefix(trimmed, "!./") {
			trimmed = "!" + strings.TrimPrefix(trimmed[1:], "./")
		}
		rgArgs = append(rgArgs, "--glob", trimmed)
	}
	if contextValue > 0 {
		rgArgs = append(rgArgs, "--context", itoa(contextValue))
	}
	target := searchPath
	runCwd := ""
	if isDirectory {
		target = "."
		runCwd = searchPath
	}
	rgArgs = append(rgArgs, "--", pattern, target)

	run, err := sys.RunCapture(ctx, runCwd, envOf(opts), rgPath, rgArgs, 60*time.Second)
	if err != nil {
		return Result{}, errText("Failed to run ripgrep: " + err.Error())
	}
	if run.ExitCode != 0 && run.ExitCode != 1 {
		messageText := strings.TrimSpace(run.Stderr)
		if messageText == "" {
			messageText = "ripgrep exited with code " + itoa(run.ExitCode)
		}
		return Result{}, errText(messageText)
	}

	formatPath := func(filePath string) string {
		if isDirectory {
			absolute := filePath
			if !filepath.IsAbs(absolute) {
				absolute = filepath.Join(searchPath, absolute)
			}
			relative, relErr := filepath.Rel(searchPath, absolute)
			if relErr == nil && relative != "" && !strings.HasPrefix(relative, "..") {
				return filepath.ToSlash(relative)
			}
		}
		return filepath.Base(filePath)
	}

	type renderedLine struct {
		path    string
		line    int
		text    string
		isMatch bool
	}
	var outputLines []string
	matchCount := 0
	matchLimitReached := false
	linesTruncated := false
	limitHit := false
	trailingContextEnd := 0
	var lastFile string
	outputBytes := 0
	outputLineCount := 0

	pushLine := func(filePath string, lineNumber int, lineText string, isMatch bool) {
		lastFile = filePath
		relativePath := formatPath(filePath)
		sanitized := strings.TrimRight(lineText, "\r\n")
		capped, wasTruncated := TruncateLine(sanitized, GrepMaxLineLength)
		if wasTruncated {
			linesTruncated = true
		}
		var line string
		if isMatch {
			line = relativePath + ":" + itoa(lineNumber) + ": " + capped
		} else {
			line = relativePath + "-" + itoa(lineNumber) + "- " + capped
		}
		// Byte truncation below drops everything past the cap; keep counting
		// but stop storing (pi #9276).
		if outputBytes-1 <= DefaultMaxBytes {
			outputLines = append(outputLines, line)
		}
		outputBytes += len(line) + 1
		outputLineCount++
	}

	for _, line := range strings.Split(run.Stdout, "\n") {
		if limitHit && matchLimitReached && contextValue == 0 {
			break
		}
		trimmed := strings.TrimSpace(line)
		if trimmed == "" {
			continue
		}
		var event struct {
			Type string `json:"type"`
			Data struct {
				Path struct {
					Text string `json:"text"`
				} `json:"path"`
				LineNumber int `json:"line_number"`
				Lines      struct {
					Text string `json:"text"`
				} `json:"lines"`
			} `json:"data"`
		}
		if err := json.Unmarshal([]byte(trimmed), &event); err != nil {
			continue
		}
		isMatch := event.Type == "match"
		if !isMatch && event.Type != "context" {
			continue
		}
		if event.Data.Path.Text == "" || event.Data.LineNumber == 0 {
			continue
		}
		if !limitHit {
			pushLine(event.Data.Path.Text, event.Data.LineNumber, event.Data.Lines.Text, isMatch)
			if !isMatch {
				continue
			}
			matchCount++
			if matchCount >= effectiveLimit {
				limitHit = true
				trailingContextEnd = event.Data.LineNumber + contextValue
			}
			continue
		}
		inWindow := event.Data.Path.Text == lastFile && event.Data.LineNumber <= trailingContextEnd
		// A match inside the last match's trailing context shows as context.
		if inWindow {
			pushLine(event.Data.Path.Text, event.Data.LineNumber, event.Data.Lines.Text, false)
		}
		// Only another match proves the limit cut results off.
		if isMatch {
			matchLimitReached = true
		}
		if matchLimitReached && !(inWindow && event.Data.LineNumber < trailingContextEnd) {
			break
		}
	}

	if matchCount == 0 {
		return Result{Content: []message.Content{message.TextContent("No matches found")}}, nil
	}

	rawOutput := strings.Join(outputLines, "\n")
	truncation := TruncateHead(rawOutput, DefaultMaxLines, DefaultMaxBytes)
	truncation.TotalLines = outputLineCount
	truncation.TotalBytes = outputBytes - 1
	output := truncation.Content
	var notices []string
	if matchLimitReached {
		notices = append(notices, itoa(effectiveLimit)+" matches limit reached. Use limit="+itoa(effectiveLimit*2)+" for more, or refine pattern")
	}
	if truncation.Truncated {
		notices = append(notices, FormatSize(DefaultMaxBytes)+" limit reached")
	}
	if linesTruncated {
		notices = append(notices, "Some lines truncated to "+itoa(GrepMaxLineLength)+" chars. Use read tool to see full lines")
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

func searchDirOrDot(searchDir string) string {
	if searchDir == "" {
		return "."
	}
	return searchDir
}

func maxInt(a, b int) int {
	if a > b {
		return a
	}
	return b
}
