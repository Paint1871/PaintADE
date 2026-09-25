import { useEffect, useMemo } from "react";

/// VoiceDispatchTrailView parity: a small, non-interactive shooting-star
/// overlay for user-to-agent dispatch. The task text itself is typed into
/// the target terminal — this layer only communicates the hand-off
/// spatially, from the command dock to the card that received the work.
export type DispatchTrailSpec = {
  id: number;
  from: { x: number; y: number };
  to: { x: number; y: number };
};

/// Flight plan for one shooting star: a quadratic Bézier that bends off the
/// straight line by ~8% of the distance (clamped like Swift), flown in
/// 0.48–0.78s depending on how far the card sits from the dock.
export function dispatchTrailPlan(
  from: { x: number; y: number },
  to: { x: number; y: number },
): { d: string; duration: number } {
  const distance = Math.hypot(to.x - from.x, to.y - from.y);
  const midX = (from.x + to.x) / 2;
  const midY = (from.y + to.y) / 2;
  const bend = Math.min(Math.max(distance * 0.08, 28), 110);
  const normal =
    distance > 0
      ? { x: -(to.y - from.y) / distance, y: (to.x - from.x) / distance }
      : { x: 0, y: 1 };
  const control = { x: midX + normal.x * bend, y: midY + normal.y * bend };
  const duration = Math.min(Math.max(0.48 + distance / 2400, 0.48), 0.78);
  return {
    d: `M ${from.x} ${from.y} Q ${control.x} ${control.y} ${to.x} ${to.y}`,
    duration,
  };
}

function Trail({ spec, onDone }: { spec: DispatchTrailSpec; onDone: (id: number) => void }) {
  // SMIL does not observe `prefers-reduced-motion`, so the reduced branch
  // is taken in markup — Swift parity: no flight, the dot only flashes at
  // the destination.
  const reduceMotion = useMemo(
    () =>
      typeof window !== "undefined" &&
      typeof window.matchMedia === "function" &&
      window.matchMedia("(prefers-reduced-motion: reduce)").matches,
    [],
  );
  const { d, duration } = useMemo(
    () => dispatchTrailPlan(spec.from, spec.to),
    [spec.from, spec.to],
  );
  useEffect(() => {
    // Flight + arrival ring + fade tail — slightly longer than the longest
    // CSS phase so the element is gone before it could visibly freeze.
    const lifetime = reduceMotion ? 0.4 : duration + 0.5;
    const timer = window.setTimeout(() => onDone(spec.id), lifetime * 1000);
    return () => window.clearTimeout(timer);
  }, [spec.id, duration, reduceMotion, onDone]);
  const seconds = `${duration}s`;
  if (reduceMotion) {
    return (
      <g aria-hidden="true">
        <circle className="pa-trail-dot-glow pa-trail-flash" cx={spec.to.x} cy={spec.to.y} r={11} />
        <circle className="pa-trail-dot pa-trail-flash" cx={spec.to.x} cy={spec.to.y} r={4.5} />
      </g>
    );
  }
  return (
    <g aria-hidden="true">
      <path
        className="pa-trail-glow"
        d={d}
        pathLength={1}
        style={{ animationDuration: seconds }}
      />
      <path
        className="pa-trail-core"
        d={d}
        pathLength={1}
        style={{ animationDuration: seconds }}
      />
      <circle
        className="pa-trail-dot-glow"
        r={11}
        style={{ animationDuration: seconds }}
      >
        <animateMotion dur={seconds} fill="freeze" calcMode="paced" path={d} />
      </circle>
      <circle
        className="pa-trail-dot"
        r={4.5}
        style={{ animationDuration: seconds }}
      >
        <animateMotion dur={seconds} fill="freeze" calcMode="paced" path={d} />
      </circle>
      <circle
        className="pa-trail-ring"
        cx={spec.to.x}
        cy={spec.to.y}
        r={10}
        style={{ animationDelay: `${duration - 0.06}s` }}
      />
    </g>
  );
}

/// All in-flight shooting stars in one fixed, click-through SVG layer above
/// the world canvas and below menus. Coordinates are client pixels — the
/// same space card frames and the dock's bounding rect already live in.
export function DispatchTrails({
  trails,
  onDone,
}: {
  trails: DispatchTrailSpec[];
  onDone: (id: number) => void;
}) {
  if (trails.length === 0) return null;
  return (
    <svg className="pa-dispatch-trails" aria-hidden="true">
      {trails.map((trail) => (
        <Trail key={trail.id} spec={trail} onDone={onDone} />
      ))}
    </svg>
  );
}
