import type { AgentActivity } from "@paintade/protocol";

/// One badge projection shared by the card header, the attention inbox and
/// the focus rail: host-derived activity never badges a plain shell
/// terminal — quiet at a `$` prompt is just a shell, not a provider
/// waiting for input. (The host reports `waiting` for every live PTY whose
/// last line looks prompt-like, shells included.)
export function providerShowsActivity(provider: string): boolean {
  return provider !== "terminal";
}

/// The `waiting` badge specifically: a provider card sitting silent at a
/// prompt. Plain shells stay quiet — see `providerShowsActivity`.
export function showsWaiting(
  provider: string,
  activity: AgentActivity | undefined,
): boolean {
  return providerShowsActivity(provider) && activity === "waiting";
}
