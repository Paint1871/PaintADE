// @vitest-environment jsdom
import { act, cleanup, fireEvent, render, screen } from "@testing-library/react";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";

vi.mock("./pty", () => ({
  isTauri: () => true,
  mediaWatch: vi.fn(() => Promise.resolve()),
  mediaNowPlaying: vi.fn(() => Promise.resolve(null)),
  listenNowPlaying: vi.fn(() => Promise.resolve(() => {})),
  mediaControl: vi.fn(() => Promise.resolve()),
  mediaOpenPlayer: vi.fn(() => Promise.resolve()),
}));

import * as pty from "./pty";
import { NowPlayingChip } from "./NowPlayingChip";

const TRACK = {
  player: "Spotify",
  artist: "Autechre",
  title: "Bloc",
  playing: true,
  position_secs: 42,
  duration_secs: 213,
  artwork_url: "https://i.scdn.co/image/bloc",
};

const mockedNowPlaying = vi.mocked(pty.mediaNowPlaying);
const mockedControl = vi.mocked(pty.mediaControl);
const mockedListen = vi.mocked(pty.listenNowPlaying);
const mockedOpenPlayer = vi.mocked(pty.mediaOpenPlayer);

const rect = { left: 0, top: 0, right: 100, bottom: 4, width: 100, height: 4, x: 0, y: 0, toJSON: () => ({}) } as DOMRect;

const seekCalls = () => mockedControl.mock.calls.filter(([, action]) => action === "seek").map(([, , secs]) => secs as number);

afterEach(cleanup);

beforeEach(() => {
  vi.clearAllMocks();
  mockedNowPlaying.mockResolvedValue(TRACK);
  // jsdom has no PointerEvent or capture — alias it to MouseEvent so
  // clientX flows through fireEvent, and stub the capture calls.
  const globalWindow = window as Window & { PointerEvent?: unknown };
  globalWindow.PointerEvent ??= window.MouseEvent;
  HTMLElement.prototype.setPointerCapture = () => {};
  HTMLElement.prototype.releasePointerCapture = () => {};
});

describe("NowPlayingChip", () => {
  it("stays hidden while no player reports a track", async () => {
    mockedNowPlaying.mockResolvedValue(null);
    const { container } = render(<NowPlayingChip enabled />);
    await act(async () => {});
    expect(container.firstChild).toBeNull();
  });

  it("stays hidden when the chip is disabled", async () => {
    const { container } = render(<NowPlayingChip enabled={false} />);
    await act(async () => {});
    expect(container.firstChild).toBeNull();
    expect(mockedNowPlaying).not.toHaveBeenCalled();
  });

  it("renders the track, player tag and artwork", async () => {
    render(<NowPlayingChip enabled />);
    expect(await screen.findByText("Autechre — Bloc")).not.toBeNull();
    expect(screen.getByText("Spotify")).not.toBeNull();
    expect(document.querySelector("img")?.getAttribute("src")).toBe(TRACK.artwork_url);
  });

  it("falls back to the equalizer bars when artwork fails to decode", async () => {
    render(<NowPlayingChip enabled />);
    await screen.findByText("Autechre — Bloc");
    const img = document.querySelector("img");
    expect(img).not.toBeNull();
    fireEvent.error(img!);
    expect(document.querySelector("img")).toBeNull();
    expect(document.querySelector(".now-playing-bars")).not.toBeNull();
  });

  it("opens the player app from the artwork click", async () => {
    render(<NowPlayingChip enabled />);
    fireEvent.click(await screen.findByRole("button", { name: "Open Spotify" }));
    expect(mockedOpenPlayer).toHaveBeenCalledWith("Spotify");
  });

  it("keeps the open-player affordance when no artwork exists", async () => {
    mockedNowPlaying.mockResolvedValue({ ...TRACK, artwork_url: "" });
    render(<NowPlayingChip enabled />);
    await screen.findByText("Autechre — Bloc");
    expect(document.querySelector("img")).toBeNull();
    fireEvent.click(screen.getByRole("button", { name: "Open Spotify" }));
    expect(mockedOpenPlayer).toHaveBeenCalledWith("Spotify");
  });

  it("toggles play/pause optimistically and calls the transport", async () => {
    render(<NowPlayingChip enabled />);
    const pause = await screen.findByRole("button", { name: "Pause" });
    fireEvent.click(pause);
    expect(mockedControl).toHaveBeenCalledWith("Spotify", "toggle", undefined);
    expect(await screen.findByRole("button", { name: "Play" })).not.toBeNull();
  });

  it("sends next/previous through the transport", async () => {
    render(<NowPlayingChip enabled />);
    fireEvent.click(await screen.findByRole("button", { name: "Next track" }));
    fireEvent.click(screen.getByRole("button", { name: "Previous track" }));
    expect(mockedControl).toHaveBeenCalledWith("Spotify", "next", undefined);
    expect(mockedControl).toHaveBeenCalledWith("Spotify", "previous", undefined);
  });

  it("keyboard: arrows step ±5s, Home/End jump to the edges", async () => {
    render(<NowPlayingChip enabled />);
    const slider = await screen.findByRole("slider");
    fireEvent.keyDown(slider, { key: "ArrowRight" });
    fireEvent.keyDown(slider, { key: "ArrowLeft" });
    fireEvent.keyDown(slider, { key: "End" });
    fireEvent.keyDown(slider, { key: "Home" });
    const seeks = seekCalls();
    // Each seek updates the chip's position optimistically, so ArrowLeft
    // steps from the committed ~47 rather than the original 42 — allow a
    // 1s interpolation drift window on both.
    expect(Math.abs(seeks[0] - 47)).toBeLessThanOrEqual(1);
    expect(Math.abs(seeks[1] - 42)).toBeLessThanOrEqual(1);
    expect(seeks[2]).toBe(TRACK.duration_secs);
    expect(seeks[3]).toBe(0);
  });

  it("pointer scrub previews locally and commits only on release", async () => {
    render(<NowPlayingChip enabled />);
    const slider = await screen.findByRole("slider");
    vi.spyOn(slider, "getBoundingClientRect").mockReturnValue(rect);
    fireEvent.pointerDown(slider, { clientX: 50, pointerId: 1 });
    fireEvent.pointerMove(slider, { clientX: 75, pointerId: 1 });
    // Preview only — nothing sent to the player yet.
    expect(seekCalls()).toHaveLength(0);
    expect(slider.getAttribute("aria-valuetext")).toBe("2:40 of 3:33");
    fireEvent.pointerUp(slider, { clientX: 75, pointerId: 1 });
    expect(seekCalls()).toEqual([160]);
  });

  it("pointer cancel drops the scrub without seeking", async () => {
    render(<NowPlayingChip enabled />);
    const slider = await screen.findByRole("slider");
    vi.spyOn(slider, "getBoundingClientRect").mockReturnValue(rect);
    fireEvent.pointerDown(slider, { clientX: 50, pointerId: 1 });
    fireEvent.pointerCancel(slider, { pointerId: 1 });
    fireEvent.pointerUp(slider, { clientX: 90, pointerId: 1 });
    expect(seekCalls()).toHaveLength(0);
  });

  it("hides the seek bar when the duration is unknown (live streams)", async () => {
    mockedNowPlaying.mockResolvedValue({ ...TRACK, duration_secs: 0, artwork_url: "" });
    render(<NowPlayingChip enabled />);
    await screen.findByText("Autechre — Bloc");
    expect(screen.queryByRole("slider")).toBeNull();
  });

  it("applies host watcher events over the last probe", async () => {
    let push: (info: pty.NowPlaying | null) => void = () => {};
    mockedListen.mockImplementation((handler) => {
      push = handler;
      return Promise.resolve(() => {});
    });
    render(<NowPlayingChip enabled />);
    await screen.findByText("Autechre — Bloc");
    act(() => push({ ...TRACK, title: "Elseq", playing: false }));
    expect(screen.getByText("Autechre — Elseq")).not.toBeNull();
    expect(screen.getByRole("button", { name: "Play" })).not.toBeNull();
    act(() => push(null));
    expect(screen.queryByText(/Elseq/)).toBeNull();
  });
});
