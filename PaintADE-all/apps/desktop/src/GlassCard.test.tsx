// @vitest-environment jsdom
import { cleanup, createEvent, fireEvent, render, screen } from "@testing-library/react";
import { afterEach, describe, expect, it, vi } from "vitest";
import { GlassCard } from "@paintade/ui";

const FRAME = { x: 0, y: 0, width: 480, height: 320 };

function renderCard(openedAt?: number) {
  return render(
    <GlassCard
      id="a1"
      name="Keno"
      provider="codex"
      capability="native-mcp"
      permission="default"
      lifecycle="AGENT · READY"
      accent="#8ab"
      frame={FRAME}
      zIndex={2}
      openedAt={openedAt}
      onActivate={() => {}}
      onFrameChange={() => {}}
    />,
  );
}

afterEach(cleanup);

describe("GlassCard session age", () => {
  it("renders no age chip without a stamp", () => {
    const { container } = renderCard();
    expect(container.querySelector(".pa-t-age")).toBeNull();
  });

  it("renders the age in the header's compact units", () => {
    const now = Date.now();
    const cases: Array<[number, string]> = [
      [now - 42_000, "age 42s"],
      [now - 7 * 60_000, "age 7m"],
      [now - (2 * 60 + 15) * 60_000, "age 2h 15m"],
      [now - 3 * 60 * 60_000, "age 3h"],
    ];
    for (const [openedAt, expected] of cases) {
      const { container, unmount } = renderCard(openedAt);
      expect(container.querySelector(".pa-t-age")?.textContent).toBe(expected);
      unmount();
    }
  });

  it("clamps a future stamp to 0s instead of going negative", () => {
    const { container } = renderCard(Date.now() + 60_000);
    expect(container.querySelector(".pa-t-age")?.textContent).toBe("age 0s");
  });

  it("exposes the age on the card's accessible label", () => {
    renderCard(Date.now() - 90_000);
    expect(screen.getByRole("group").getAttribute("aria-label")).toContain("session age 1m");
  });
});

describe("GlassCard context menu", () => {
  it("opens from the header only — every other card surface suppresses the webview default", () => {
    const onContextMenu = vi.fn();
    const { container } = render(
      <GlassCard
        id="a1"
        name="Keno"
        provider="codex"
        capability="native-mcp"
        permission="default"
        lifecycle="AGENT · READY"
        accent="#8ab"
        frame={FRAME}
        zIndex={2}
        onActivate={() => {}}
        onFrameChange={() => {}}
        onContextMenu={onContextMenu}
      />,
    );
    const header = container.querySelector(".pa-card-header");
    expect(header).not.toBeNull();
    const headerEvent = createEvent.contextMenu(header!);
    fireEvent(header!, headerEvent);
    expect(onContextMenu).toHaveBeenCalledTimes(1);
    expect(headerEvent.defaultPrevented).toBe(true);

    // The card body (terminal surface): default suppressed, no card menu.
    const card = screen.getByRole("group");
    const bodyEvent = createEvent.contextMenu(card);
    fireEvent(card, bodyEvent);
    expect(bodyEvent.defaultPrevented).toBe(true);
    expect(onContextMenu).toHaveBeenCalledTimes(1);
  });
});
