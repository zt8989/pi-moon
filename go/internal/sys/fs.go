// Package sys ports the parts of core/sys the tools consume: filesystem
// primitives and process execution (process groups / Windows job objects,
// output capture). Terminal setup and TCP land with later phases; nothing
// here knows about tools.
//
// Error texts follow the frozen MoonBit sys package where tools surface them
// verbatim in results ("Path not found: …" style messages come from the
// tools layer, not here).
package sys

import (
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"unicode/utf8"
)

// Kind is what a filesystem path names (core/sys kind()).
type Kind int

const (
	KindFile Kind = iota
	KindDirectory
	KindOther
)

// Exists reports whether the path names something.
func Exists(path string) bool {
	_, err := os.Stat(path)
	return err == nil
}

// KindOf resolves what a path names. A missing path is an error.
func KindOf(path string) (Kind, error) {
	info, err := os.Stat(path)
	if err != nil {
		return 0, err
	}
	switch {
	case info.IsDir():
		return KindDirectory, nil
	case info.Mode().IsRegular():
		return KindFile, nil
	default:
		return KindOther, nil
	}
}

// ReadTextLossy reads a file as UTF-8 with invalid bytes replaced (the U+FFFD
// face of @sys.read_text_lossy): tools must not fail on non-UTF-8 text files.
func ReadTextLossy(path string) (string, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return "", err
	}
	return DecodeLossy(data), nil
}

// DecodeLossy decodes UTF-8 with invalid sequences replaced per rune.
func DecodeLossy(data []byte) string {
	if utf8.Valid(data) {
		return string(data)
	}
	var b strings.Builder
	for len(data) > 0 {
		r, size := utf8.DecodeRune(data)
		if r == utf8.RuneError && size <= 1 {
			b.WriteRune(0xFFFD)
			data = data[1:]
			continue
		}
		b.WriteString(string(data[:size]))
		data = data[size:]
	}
	return b.String()
}

// WriteText writes a file as UTF-8 (no BOM games: callers own encoding).
func WriteText(path, content string) error {
	return os.WriteFile(path, []byte(content), 0o644)
}

// MkdirAll creates a directory tree.
func MkdirAll(path string) error {
	return os.MkdirAll(path, 0o755)
}

// ReadDir lists entry names, including hidden ones (core/sys readdir).
func ReadDir(path string) ([]string, error) {
	entries, err := os.ReadDir(path)
	if err != nil {
		return nil, err
	}
	names := make([]string, 0, len(entries))
	for _, entry := range entries {
		names = append(names, entry.Name())
	}
	return names, nil
}

// Remove deletes a file, best effort (the caller decides whether a failure
// matters; the shell output retention rules treat removal failure as "leave
// it", never as a tool error).
func Remove(path string) {
	_ = os.Remove(path)
}

// Mkdtemp creates a fresh directory under the OS temp dir. The prefix join
// matches MoonBit's mkdtemp(prefix + '-'): "<prefix>-<random>".
func Mkdtemp(prefix string) (string, error) {
	return os.MkdirTemp("", prefix+"-")
}

// ParentDir is the directory part of a path ("" when there is none).
func ParentDir(path string) string {
	dir := filepath.Dir(path)
	if dir == path {
		return ""
	}
	return dir
}

// ResolvePath joins a (possibly relative) tool path onto cwd, mirroring
// resolveToCwd: absolute paths pass through unchanged.
func ResolvePath(path, cwd string) string {
	if IsAbsolute(path) {
		return filepath.Clean(path)
	}
	return filepath.Join(cwd, path)
}

// IsAbsolute reports whether the path is absolute on the current platform
// (Windows drive letters and UNC included).
func IsAbsolute(path string) bool {
	return filepath.IsAbs(path)
}

// FileSize returns a regular file's byte size.
func FileSize(path string) (int64, error) {
	info, err := os.Stat(path)
	if err != nil {
		return 0, err
	}
	return info.Size(), nil
}

// UserHome is os.UserHome with the error folded into the value: callers only
// use it as a display fallback.
func UserHome() string {
	home, err := os.UserHomeDir()
	if err != nil {
		return ""
	}
	return home
}

// FormatErrText folds an error into a one-line message (err.Error face).
func FormatErrText(err error) string {
	if err == nil {
		return ""
	}
	return fmt.Sprint(err)
}
