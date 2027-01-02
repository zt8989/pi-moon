// W5 — argument aliases and the loud missing-argument face (from oppi,
// r8 merged into the plugin): what models from other harnesses send is
// aliased onto the pi spellings; anything still missing fails with a message
// listing every parameter, not just the first one.
package oppi

import (
	"encoding/json"
	"fmt"
	"sort"
	"strings"
)

// AliasPair is one ordered alias mapping (from → to). Ordered slices keep
// alias precedence deterministic when two aliases for the same canonical key
// appear together (matching JS Object.entries declaration order, F11).
type AliasPair struct {
	From string
	To   string
}

// Alias renames keys per map (from → to), never overwriting a canonical key
// already present (oppi alias).
func Alias(args map[string]any, aliases map[string]string) map[string]any {
	if args == nil {
		return args
	}
	keys := make([]string, 0, len(aliases))
	for from := range aliases {
		keys = append(keys, from)
	}
	sort.Strings(keys)
	ordered := make([]AliasPair, len(keys))
	for i, from := range keys {
		ordered[i] = AliasPair{From: from, To: aliases[from]}
	}
	return AliasOrdered(args, ordered)
}

// AliasOrdered applies aliases in exact declaration order (F11).
func AliasOrdered(args map[string]any, aliases []AliasPair) map[string]any {
	if args == nil {
		return args
	}
	out := make(map[string]any, len(args))
	for key, value := range args {
		out[key] = value
	}
	for _, pair := range aliases {
		if value, present := out[pair.From]; present {
			if _, canonicalExists := out[pair.To]; !canonicalExists {
				out[pair.To] = value
			}
			delete(out, pair.From)
		}
	}
	return out
}

// AliasEdits applies an ordered alias list to every edits[] entry (the edit
// tool's old_string → oldText face).
func AliasEdits(args map[string]any, aliases []AliasPair) map[string]any {
	edits, ok := args["edits"].([]any)
	if !ok {
		return args
	}
	aliased := make([]any, len(edits))
	for i, item := range edits {
		if entry, entryOk := item.(map[string]any); entryOk {
			aliased[i] = AliasOrdered(entry, aliases)
		} else {
			aliased[i] = item
		}
	}
	args["edits"] = aliased
	return args
}

// ParamDoc is one parameter's expected spelling and type (the requireArgs
// table).
type ParamDoc struct {
	Name     string
	Type     string
	Required bool
}

// RequireArgs fails loudly with the full parameter table when a required
// argument is still missing after aliasing (oppi requireArgs). Unknown keys
// are named when present — the model should learn its argument was dropped.
func RequireArgs(tool string, args map[string]any, params []ParamDoc) error {
	var missing []string
	for _, param := range params {
		if param.Required {
			if _, present := args[param.Name]; !present {
				missing = append(missing, param.Name)
			}
		}
	}
	if len(missing) == 0 {
		return nil
	}
	var unknown []string
	known := map[string]bool{}
	for _, param := range params {
		known[param.Name] = true
	}
	for key := range args {
		if !known[key] {
			unknown = append(unknown, key)
		}
	}
	sort.Strings(unknown)
	message := fmt.Sprintf(`%s: missing required argument %s.`, tool, quoteList(missing))
	if len(unknown) > 0 {
		message += fmt.Sprintf(" Unknown argument %s.", quoteList(unknown))
	}
	message += fmt.Sprintf(" %s takes: %s.", tool, paramTable(params))
	return fmt.Errorf("%s", message)
}

func quoteList(names []string) string {
	quoted := make([]string, len(names))
	for i, name := range names {
		quoted[i] = `"` + name + `"`
	}
	return strings.Join(quoted, ", ")
}

func paramTable(params []ParamDoc) string {
	parts := make([]string, len(params))
	for i, param := range params {
		requiredTag := ", optional"
		if param.Required {
			requiredTag = ", required"
		}
		parts[i] = param.Name + " (" + param.Type + requiredTag + ")"
	}
	return strings.Join(parts, ", ")
}

// CoerceNumber folds numeric strings onto numbers (models send "10" for a
// timeout); non-numeric strings stay.
func CoerceNumber(args map[string]any, key string) map[string]any {
	if value, present := args[key]; present {
		if text, isText := value.(string); isText {
			var number float64
			if err := json.Unmarshal([]byte(strings.TrimSpace(text)), &number); err == nil {
				args[key] = number
			}
		}
	}
	return args
}
