import { describe, expect, it } from "vitest";
import { pushAttention, type AttentionItem } from "./attention";

const item = (partial: Partial<AttentionItem>): AttentionItem => ({
  id: "id",
  agentId: "a1",
  agentName: "Keno",
  title: "",
  body: "done",
  time: 1_000,
  ...partial,
});

describe("pushAttention", () => {
  it("prepends newest first", () => {
    const list = pushAttention([item({ id: "old" })], item({ id: "new", body: "other", time: 2_000 }));
    expect(list.map((entry) => entry.id)).toEqual(["new", "old"]);
  });

  it("collapses identical agent+body inside the dedupe window", () => {
    const first = item({ id: "a", time: 1_000 });
    const second = item({ id: "b", time: 3_000 });
    const list = pushAttention([first], second);
    expect(list).toHaveLength(1);
    expect(list[0].id).toBe("b");
  });

  it("keeps repeats outside the dedupe window", () => {
    const list = pushAttention([item({ id: "a", time: 1_000 })], item({ id: "b", time: 20_000 }));
    expect(list).toHaveLength(2);
  });

  it("does not dedupe different agents or bodies", () => {
    const list = pushAttention(
      [item({ id: "a" })],
      item({ id: "b", agentId: "a2", time: 1_500 }),
    );
    expect(list).toHaveLength(2);
    const other = pushAttention([item({ id: "a" })], item({ id: "b", body: "other", time: 1_500 }));
    expect(other).toHaveLength(2);
  });

  it("caps the list", () => {
    let list: AttentionItem[] = [];
    for (let index = 0; index < 30; index += 1) {
      list = pushAttention(list, item({ id: `i${index}`, body: `n${index}`, time: index }));
    }
    expect(list).toHaveLength(20);
    expect(list[0].id).toBe("i29");
    expect(list[list.length - 1]?.id).toBe("i10");
  });
});
