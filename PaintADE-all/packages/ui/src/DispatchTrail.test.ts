import { describe, expect, it } from "vitest";
import { dispatchTrailPlan } from "./DispatchTrail";

// VoiceDispatchTrailView parity: the flight is a quadratic Bézier whose
// control point sits off the midpoint by ~8% of the distance (clamped to
// 28–110px), and the duration tracks distance inside 0.48–0.78s.
describe("dispatchTrailPlan", () => {
  it("builds a quadratic path from source to destination", () => {
    const { d } = dispatchTrailPlan({ x: 100, y: 700 }, { x: 500, y: 300 });
    expect(d.startsWith("M 100 700 Q ")).toBe(true);
    expect(d.endsWith(" 500 300")).toBe(true);
  });

  it("clamps duration between 0.48s and 0.78s", () => {
    expect(dispatchTrailPlan({ x: 0, y: 0 }, { x: 0, y: 0 }).duration).toBe(0.48);
    expect(dispatchTrailPlan({ x: 0, y: 0 }, { x: 1, y: 0 }).duration).toBeCloseTo(0.48, 2);
    expect(dispatchTrailPlan({ x: 0, y: 0 }, { x: 10000, y: 0 }).duration).toBe(0.78);
  });

  it("bends perpendicular to the flight line", () => {
    // A horizontal hop bends purely in y; the control point must sit off
    // the midpoint and outside a straight line.
    const { d } = dispatchTrailPlan({ x: 0, y: 400 }, { x: 800, y: 400 });
    const parts = d.split(" ");
    const controlX = Number(parts[4]);
    const controlY = Number(parts[5]);
    expect(controlX).toBeCloseTo(400, 5);
    expect(Math.abs(controlY - 400)).toBeCloseTo(64, 5); // 8% of 800
  });

  it("clamps the bend for very short and very long hops", () => {
    const short = dispatchTrailPlan({ x: 0, y: 0 }, { x: 0, y: 100 });
    expect(Math.abs(Number(short.d.split(" ")[4]))).toBeCloseTo(28, 5); // min bend
    const long = dispatchTrailPlan({ x: 0, y: 0 }, { x: 3000, y: 0 });
    expect(Number(long.d.split(" ")[5])).toBeCloseTo(110, 5); // max bend, y-offset
  });

  it("degenerates safely when source and target coincide", () => {
    const { d, duration } = dispatchTrailPlan({ x: 50, y: 50 }, { x: 50, y: 50 });
    expect(d).toContain("Q");
    expect(duration).toBe(0.48);
  });
});
