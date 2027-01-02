// Package provider ports core/provider (phase 1, complete): pi-shaped
// config, the protocol enum and URL seam, the goai wrapper, compat
// injection, the guarded stream loop, usage accounting and error
// classification. DependencyProbe stays as a compile-time lock on the
// pinned goai surface so a bad tag upgrade fails here instead of inside
// wrapper code.
package provider
