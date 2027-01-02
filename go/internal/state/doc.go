// Package state ports core/state: kernel state, changed only by actions;
// every field recomputable from "action sequence + initial state" — the
// reducer reads no clock, no environment. Transitions copy-on-write, so
// older states stay valid snapshots.
package state
