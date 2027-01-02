// Package runtime ports core/runtime as the single-order driver: reductions
// happen under one lock in one total order (the Go shape of MoonBit's
// run-to-completion pump); effects run on their own goroutines against
// launch-time snapshots and answer through a rendezvous Dispatch.Send.
// Cancellation rides a context into every effect; AbortRequest mirrors into
// an atomic flag that ProviderHooks.should_abort polls. Includes the
// kernel-side effect wiring (RunAgent folding provider.RunChat outcomes,
// RunTools batch orchestration, the RunCompact placeholder).
package runtime
