// write — the pi write face: create-or-overwrite, parents created.
package tools

import (
	"context"
	"path/filepath"

	"github.com/zt8989/pi-moon/go/internal/message"
	"github.com/zt8989/pi-moon/go/internal/sys"
)

func executeWrite(ctx context.Context, cwd string, args map[string]any, _ Options) (Result, error) {
	if err := ctx.Err(); err != nil {
		return Result{}, errText("Operation aborted")
	}
	rawPath, _ := argString(args, "path")
	content, _ := argString(args, "content")
	absolutePath := sys.ResolvePath(rawPath, cwd)
	directory := filepath.Dir(absolutePath)
	if !sys.Exists(directory) {
		if err := sys.MkdirAll(directory); err != nil {
			return Result{}, errText("Could not create directory: " + err.Error())
		}
	}
	if err := sys.WriteText(absolutePath, content); err != nil {
		return Result{}, err
	}
	return Result{Content: []message.Content{message.TextContent("Successfully wrote to " + rawPath)}}, nil
}
