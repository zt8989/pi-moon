// Package tools implements the pi-shaped default tool layer (plan §0.4 D10 / X13):
// read / bash / edit / write exposed by default, powershell / grep / find / ls
// built-in and opt-in via defaultTools or -t; no default shell timeout, rolling
// OutputAccumulator with spill file, tail truncation (2000 lines / 50KB),
// normalized edit matching, image resize, and fd-backed find.
package tools
