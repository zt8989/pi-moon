// Shared error plumbing: tool failures are values, never panics — every
// call must produce a result (an is_error one on failure).
package tools

import "errors"

// toolError is a predictable failure (missing argument, path not found, …).
type toolError struct{ message string }

func (e *toolError) Error() string { return e.message }

func errText(message string) error { return &toolError{message: message} }

// errorResultText folds any error into the text of an error result.
func errorResultText(err error) string {
	var tool *toolError
	if errors.As(err, &tool) {
		return tool.message
	}
	return err.Error()
}
