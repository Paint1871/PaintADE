import type { WorldFrame } from "@paintade/protocol";

// WindowManager.focusCanvas parity — the same canvas the host
// `arrange_canvas` lays out against: a 32px layout margin and an 88px bottom
// inset that keeps the dock clear.
export const FOCUS_CANVAS_MARGIN = 32;
export const FOCUS_CANVAS_BOTTOM = 88;
// FocusLayout.metrics parity: the focus layout insets the canvas by 22 and
// separates the primary card from the rail by the 22px layout gap.
export const FOCUS_INSET = 22;
export const FOCUS_GAP = 22;
const MIN_WIDTH = 380;
const MIN_HEIGHT = 260;

export type FocusFrames = {
  primary: WorldFrame;
  rail: WorldFrame | null;
};

/// `FocusLayout.metrics` parity: one card centres at 76%×88% of the usable
/// canvas; with peers the primary fills the canvas left of a capped rail
/// (Swift returns `rail: .zero` for a single card, so the rail stays hidden).
export function focusFrames(
  count: number,
  viewportWidth: number,
  viewportHeight: number,
): FocusFrames | null {
  if (count <= 0) return null;
  const canvas = {
    x: FOCUS_CANVAS_MARGIN,
    y: FOCUS_CANVAS_MARGIN,
    width: Math.max(MIN_WIDTH, viewportWidth - FOCUS_CANVAS_MARGIN * 2),
    height: Math.max(
      MIN_HEIGHT,
      viewportHeight - FOCUS_CANVAS_BOTTOM - FOCUS_CANVAS_MARGIN,
    ),
  };
  const usable = {
    x: canvas.x + FOCUS_INSET,
    y: canvas.y + FOCUS_INSET,
    width: Math.max(1, canvas.width - FOCUS_INSET * 2),
    height: Math.max(1, canvas.height - FOCUS_INSET * 2),
  };
  if (count === 1) {
    const width = Math.min(usable.width, Math.max(MIN_WIDTH, usable.width * 0.76));
    const height = Math.min(usable.height, Math.max(MIN_HEIGHT, usable.height * 0.88));
    return {
      primary: {
        x: usable.x + (usable.width - width) / 2,
        y: usable.y + (usable.height - height) / 2,
        width,
        height,
      },
      rail: null,
    };
  }
  const railWidth = Math.min(
    Math.max(1, usable.width - FOCUS_GAP - 160),
    Math.min(320, Math.max(236, usable.width * 0.22)),
  );
  const primary: WorldFrame = {
    x: usable.x,
    y: usable.y,
    width: Math.max(1, usable.width - railWidth - FOCUS_GAP),
    height: usable.height,
  };
  return {
    primary,
    rail: {
      x: usable.x + primary.width + FOCUS_GAP,
      y: usable.y,
      width: railWidth,
      height: usable.height,
    },
  };
}
