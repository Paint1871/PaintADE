import { describe, expect, it } from "vitest";
import { FAILURE_KINDS, LAUNCH_STATES, PEER_MESSAGE_STATUSES } from "./index";

// These arrays are the wire contract the Rust host serializes into Tauri
// events — a rename here silently breaks every consumer. Pin them.
describe("wire contract constants", () => {
  it("pins the peer message status machine", () => {
    expect(PEER_MESSAGE_STATUSES).toEqual([
      "queued",
      "delivered",
      "processing",
      "complete",
      "failed",
    ]);
  });

  it("pins launch states and failure kinds", () => {
    expect(LAUNCH_STATES).toEqual(["created", "ready", "failed"]);
    expect(FAILURE_KINDS).toEqual([
      "cli-missing",
      "workspace-unavailable",
      "launch-timeout",
      "process-exited",
      "unknown",
    ]);
  });
});
