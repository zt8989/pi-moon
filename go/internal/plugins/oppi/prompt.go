// The P4 system prompt — the slim composition (MoonBit build_system_prompt
// face): persona, working directory, the exposed tools with one-line
// snippets, guidance at two lines per tool, the project context files, and
// the <available_skills> block. The per-turn unattended note is not part of
// the head: it rides at the request tail via the provider's hooks.Unattended
// (T23), so head and history stay byte-stable.
package oppi

import "strings"

// SlimPromptGuidelines are the P4 guidance lines per tool (MoonBit
// prompt_guidelines' slim face; details live in the session skill's text,
// never duplicated in the prompt).
func SlimPromptGuidelines(name string) []string {
	switch name {
	case "bash":
		return []string{
			"You can inspect PI_* environment variables for current model and session details.",
			"PI_MOON_SESSION points at this conversation's session file (JSONL) and PI_MOON_BIN at the pi-moon binary. To inspect or edit the session, first read the `session` skill under <available_skills>: it has the exact session get / session patch usage, the --jsonpath subset and the patch JSON shape — never guess them.",
		}
	case "powershell":
		return []string{
			"You can inspect PI_* environment variables for current model and session details.",
			"PI_MOON_SESSION points at this conversation's session file and $env:PI_MOON_BIN at the pi-moon binary. To inspect or edit the session, first read the `session` skill listed under <available_skills>: it has the exact session get / session patch usage — never guess them.",
		}
	default:
		return nil
	}
}

// PromptSnippet is the system prompt one-liner (MoonBit prompt_snippet).
func PromptSnippet(name string) (string, bool) {
	switch name {
	case "read":
		return "Read file contents", true
	case "write":
		return "Create or overwrite files", true
	case "edit":
		return "Make precise file edits with exact text replacement, including multiple disjoint edits in one call", true
	case "bash":
		return "Execute bash commands (ls, grep, find, etc.)", true
	default:
		return "", false
	}
}

// RenderSkillsPrompt is MoonBit render_skills_prompt: the skills block with
// its three explanation lines. readTool names the tool to load a skill with
// ("read" here; "bash" when read is not exposed).
func RenderSkillsPrompt(skills []SkillEntry, readTool string) string {
	if len(skills) == 0 {
		return ""
	}
	lines := []string{
		"The following skills provide specialized instructions for specific tasks.",
		"Use the " + readTool + " tool to load a skill's file when the task matches its description.",
		"When a skill file references a relative path, resolve it against the skill directory (parent of SKILL.md / dirname of the path) and use that absolute path in tool commands.",
		"",
		"<available_skills>",
	}
	for _, skill := range skills {
		lines = append(lines,
			"  <skill>",
			"    <name>"+escapeXML(skill.Name)+"</name>",
			"    <description>"+escapeXML(skill.Description)+"</description>",
			"    <location>"+escapeXML(skill.Location)+"</location>",
			"  </skill>",
		)
	}
	lines = append(lines, "</available_skills>")
	return strings.Join(lines, "\n")
}

func escapeXML(text string) string {
	replacer := strings.NewReplacer("&", "&amp;", "<", "&lt;", ">", "&gt;")
	return replacer.Replace(text)
}

// SystemPrompt composes the P4 slim system prompt for the plugin's exposed
// tools (MoonBit build_system_prompt over the four-tool face).
func (p *Plugin) SystemPrompt() string {
	toolsList := p.ExposedToolNames()
	lines := []string{
		"You are pi-moon, a concise coding assistant running in a terminal.",
		"Answer in the user's language.",
		"",
		"Current working directory: " + p.Cwd,
	}
	if len(toolsList) > 0 {
		lines = append(lines, "", "Available tools:")
		for _, name := range toolsList {
			if snippet, ok := PromptSnippet(name); ok {
				lines = append(lines, "- "+name+": "+snippet)
			}
		}
		var guidelines []string
		for _, name := range toolsList {
			guidelines = append(guidelines, SlimPromptGuidelines(name)...)
		}
		if len(guidelines) > 0 {
			lines = append(lines, "", "Tool guidelines:")
			lines = append(lines, guidelines...)
		}
	}
	for _, file := range p.ContextFiles {
		lines = append(lines, "", "Instructions from "+file.Path+":", file.Content)
	}
	readTool := "bash"
	for _, name := range toolsList {
		if name == "read" {
			readTool = "read"
			break
		}
	}
	if skillsPrompt := RenderSkillsPrompt(p.Skills, readTool); skillsPrompt != "" {
		lines = append(lines, "", skillsPrompt)
	}
	return strings.Join(lines, "\n")
}
