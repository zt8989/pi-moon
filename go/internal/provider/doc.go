// Package provider will port core/provider: pi-shaped config, protocol
// seams, the goai wrapper, compat injection, stream accumulation, usage
// accounting and error classification (plan §1.2, phase 1). Phase 0 only
// pins the goai dependency behind DependencyProbe so a bad tag upgrade fails
// here instead of inside wrapper code.
package provider
