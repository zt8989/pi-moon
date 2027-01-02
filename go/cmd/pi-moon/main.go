// Command pi-moon is the Go tree's entry point. Phase 0 ships the build
// skeleton only: flags, subcommands, banner and exit codes arrive with
// phase 7 (docs/plans/go-full-migration.md §3.1).
package main

import (
	"fmt"
	"os"
)

func main() {
	fmt.Fprintln(os.Stderr, "pi-moon-go: phase 0 skeleton, no CLI yet")
	os.Exit(1)
}
