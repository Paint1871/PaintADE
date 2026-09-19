import { useEffect, useRef, useState } from "react";
import {
  isTauri,
  listenNowPlaying,
  mediaControl,
  mediaNowPlaying,
  mediaOpenPlayer,
  mediaWatch,
  type MediaAction,
  type NowPlaying,
} from "./pty";

/// Ambient "now playing" pill in the canvas corner. The host pushes
/// `media://now-playing` on every probe change (2s while a track plays, 3s
/// paused, 8s idle), and the chip hides itself entirely while no player has
/// a loaded track. Hover or keyboard focus grows it into a mini-player:
/// previous / play-pause / next plus a scrub-to-seek progress bar that keeps
/// interpolating smoothly between events.
const fmtSecs = (secs: number) => {
  const total = Math.max(0, Math.round(secs));
  return `${Math.floor(total / 60)}:${`${total % 60}`.padStart(2, "0")}`;
};

const fractionAt = (element: HTMLElement, clientX: number) => {
  const rect = element.getBoundingClientRect();
  return Math.min(1, Math.max(0, (clientX - rect.left) / rect.width));
};

export function NowPlayingChip({ enabled }: { enabled: boolean }) {
  const [track, setTrack] = useState<NowPlaying | null>(null);
  const [measuredAt, setMeasuredAt] = useState(0);
  // `badArt` remembers which artwork URL failed to decode so a broken or
  // unreachable cover falls back to the equalizer bars without retry loops.
  const [badArt, setBadArt] = useState<string | null>(null);
  // While the pointer is down on the progress bar we show the scrub target
  // immediately; the real seek fires on release.
  const [scrubSecs, setScrubSecs] = useState<number | null>(null);
  // Ref, not state: pointermove can fire before the pointerdown state update
  // has rendered, and the guard must see the press immediately.
  const scrubbingRef = useRef(false);

  useEffect(() => {
    if (!enabled || !isTauri()) {
      setTrack(null);
      return;
    }
    let disposed = false;
    let unlisten: (() => void) | undefined;
    let fallbackPoll: number | undefined;
    const apply = (info: NowPlaying | null) => {
      if (!disposed) {
        setTrack(info);
        setMeasuredAt(Date.now());
      }
    };
    void mediaWatch(true).catch(() => {
      // Watcher could not start (poisoned state, older host) — fall back to
      // a plain 9s probe so the chip still tracks the player.
      const probe = () => {
        void mediaNowPlaying().then(apply).catch(() => apply(null));
      };
      fallbackPoll = window.setInterval(probe, 9000);
    });
    void mediaNowPlaying().then(apply).catch(() => apply(null));
    void listenNowPlaying(apply).then((fn) => {
      if (disposed) fn();
      else unlisten = fn;
    }).catch(() => undefined);
    return () => {
      disposed = true;
      unlisten?.();
      if (fallbackPoll !== undefined) window.clearInterval(fallbackPoll);
      void mediaWatch(false).catch(() => undefined);
    };
  }, [enabled]);

  // Smooth progress between events — one re-render per half second while a
  // track plays; paused tracks need no ticker (the bar stands still).
  const [, setTick] = useState(0);
  useEffect(() => {
    if (!track?.playing) return;
    const timer = window.setInterval(() => setTick((tick) => tick + 1), 500);
    return () => window.clearInterval(timer);
  }, [track?.playing, track?.player, track?.artist, track?.title]);

  if (!track) return null;
  const reported = Math.max(0, track.position_secs + (track.playing ? (Date.now() - measuredAt) / 1000 : 0));
  const position = Math.min(
    track.duration_secs > 0 ? track.duration_secs : Number.MAX_SAFE_INTEGER,
    reported,
  );
  const shownSecs = scrubSecs ?? position;
  const progress = track.duration_secs > 0 ? Math.min(1, shownSecs / track.duration_secs) : 0;

  const refresh = () => {
    void mediaNowPlaying()
      .then((info) => {
        setTrack(info);
        setMeasuredAt(Date.now());
      })
      .catch(() => setTrack(null));
  };
  const act = (action: MediaAction, positionSecs?: number) => {
    // Optimistic updates keep the controls honest while the player catches
    // up; the delayed re-poll (plus the watcher) then reads settled state.
    if (action === "toggle") {
      setTrack((current) => (current ? { ...current, playing: !current.playing } : current));
    }
    if (action === "seek" && positionSecs !== undefined) {
      setTrack((current) => (current ? { ...current, position_secs: positionSecs } : current));
      setMeasuredAt(Date.now());
    }
    void mediaControl(track.player, action, positionSecs)
      .then(() => window.setTimeout(refresh, 220))
      .catch(refresh);
  };
  const seekTo = (fraction: number) => {
    if (track.duration_secs <= 0) return;
    act("seek", Math.round(Math.min(1, Math.max(0, fraction)) * track.duration_secs));
  };
  const text = `${track.artist ? `${track.artist} — ` : ""}${track.title}`;
  const artwork = track.artwork_url && track.artwork_url !== badArt ? track.artwork_url : null;
  return (
    <div className="now-playing" role="group" aria-label={`Now playing on ${track.player}: ${text}`}>
      <div className="now-playing-main" title={`${track.player} · ${text}`}>
        {artwork ? (
          <button
            type="button"
            className="now-playing-art-btn"
            title={`Open ${track.player}`}
            aria-label={`Open ${track.player}`}
            onClick={() => void mediaOpenPlayer(track.player).catch(() => undefined)}
          >
            <img
              className={`now-playing-art${track.playing ? "" : " is-paused"}`}
              src={artwork}
              alt=""
              onError={() => setBadArt(track.artwork_url)}
            />
          </button>
        ) : (
          <span className={`now-playing-bars${track.playing ? "" : " is-paused"}`} aria-hidden="true"><i /><i /><i /></span>
        )}
        <span className="now-playing-text">{text}</span>
        <span className="now-playing-player">{track.player}</span>
      </div>
      <div className="now-playing-extra">
        <div className="now-playing-extra-inner">
          <div className="now-playing-buttons">
            <button type="button" aria-label="Previous track" title="Previous" onClick={() => act("previous")}>⏮</button>
            <button type="button" aria-label={track.playing ? "Pause" : "Play"} title={track.playing ? "Pause" : "Play"} onClick={() => act("toggle")}>{track.playing ? "⏸" : "▶"}</button>
            <button type="button" aria-label="Next track" title="Next" onClick={() => act("next")}>⏭</button>
          </div>
          {track.duration_secs > 0 ? (
            <>
              <div
                className="now-playing-progress"
                role="slider"
                aria-label="Seek"
                aria-orientation="horizontal"
                aria-valuemin={0}
                aria-valuemax={Math.round(track.duration_secs)}
                aria-valuenow={Math.round(shownSecs)}
                aria-valuetext={`${fmtSecs(shownSecs)} of ${fmtSecs(track.duration_secs)}`}
                tabIndex={0}
                onPointerDown={(event) => {
                  event.currentTarget.setPointerCapture(event.pointerId);
                  scrubbingRef.current = true;
                  setScrubSecs(fractionAt(event.currentTarget, event.clientX) * track.duration_secs);
                }}
                onPointerMove={(event) => {
                  if (!scrubbingRef.current) return;
                  setScrubSecs(fractionAt(event.currentTarget, event.clientX) * track.duration_secs);
                }}
                onPointerUp={(event) => {
                  if (!scrubbingRef.current) return;
                  scrubbingRef.current = false;
                  seekTo(fractionAt(event.currentTarget, event.clientX));
                  setScrubSecs(null);
                }}
                onPointerCancel={() => { scrubbingRef.current = false; setScrubSecs(null); }}
                onKeyDown={(event) => {
                  if (event.key === "ArrowLeft" || event.key === "ArrowDown") { event.preventDefault(); seekTo((position - 5) / track.duration_secs); }
                  if (event.key === "ArrowRight" || event.key === "ArrowUp") { event.preventDefault(); seekTo((position + 5) / track.duration_secs); }
                  if (event.key === "Home") { event.preventDefault(); seekTo(0); }
                  if (event.key === "End") { event.preventDefault(); seekTo(1); }
                }}
              >
                <i style={{ width: `${progress * 100}%` }} />
              </div>
              <span className="now-playing-time">{fmtSecs(shownSecs)} / {fmtSecs(track.duration_secs)}</span>
            </>
          ) : null}
        </div>
      </div>
    </div>
  );
}
