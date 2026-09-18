import { describe, expect, it } from "vitest";
import { agentVisibleInProject, normalizeProjectPath } from "./projectScope";

describe("agentVisibleInProject (ProjectWindowScope parity)", () => {
  it("shows every card on the projectless default page", () => {
    expect(agentVisibleInProject(undefined, null)).toBe(true);
    expect(agentVisibleInProject("/tmp/work", null)).toBe(true);
  });

  it("shows only the selected project's cards on a project page", () => {
    expect(agentVisibleInProject("/tmp/work", "/tmp/work")).toBe(true);
    expect(agentVisibleInProject("/tmp/other", "/tmp/work")).toBe(false);
    expect(agentVisibleInProject(undefined, "/tmp/work")).toBe(false);
  });

  it("normalizes separators, trailing slashes and case like the host", () => {
    expect(normalizeProjectPath("/Tmp/Work/")).toBe("/tmp/work");
    expect(normalizeProjectPath("C:\\Users\\Paintade\\")).toBe("c:/users/paintade");
    expect(agentVisibleInProject("/tmp/work/", "/tmp/work")).toBe(true);
    expect(agentVisibleInProject("/tmp/WORK", "/tmp/work")).toBe(true);
  });
});
