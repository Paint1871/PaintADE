import { useEffect } from "react";

export type DockMenuEntry =
  | { type: "item"; id: string; label: string; checked?: boolean; dot?: string; disabled?: boolean }
  | { type: "separator" };

export type DockMenuProps = {
  entries: DockMenuEntry[];
  label: string;
  align?: "left" | "right";
  onSelect: (id: string) => void;
  onClose: () => void;
};

/// Upward-popping menu anchored inside a `.pa-dock-anchor` wrapper, mirroring
/// the macOS command bar's `popUp(positioning:at:)` menus.
export function DockMenu({ entries, label, align = "right", onSelect, onClose }: DockMenuProps) {
  useEffect(() => {
    const onKey = (event: globalThis.KeyboardEvent) => {
      if (event.key === "Escape") onClose();
    };
    window.addEventListener("keydown", onKey);
    return () => window.removeEventListener("keydown", onKey);
  }, [onClose]);

  return (
    <>
      <div
        className="pa-dock-menu-backdrop"
        aria-hidden="true"
        onMouseDown={(event) => {
          event.preventDefault();
          onClose();
        }}
      />
      <div className={`pa-dock-menu${align === "left" ? " is-left" : ""}`} role="menu" aria-label={label}>
        {entries.map((entry, index) =>
          entry.type === "separator" ? (
            <div className="pa-dock-menu-sep" role="separator" key={`sep-${index}`} />
          ) : (
            <button
              type="button"
              role="menuitem"
              key={entry.id}
              className="pa-dock-menu-item"
              disabled={entry.disabled}
              onClick={() => {
                onClose();
                onSelect(entry.id);
              }}
            >
              {entry.dot ? (
                <span className="pa-dock-menu-dot" style={{ background: entry.dot }} aria-hidden="true" />
              ) : null}
              <span className="pa-dock-menu-check" aria-hidden="true">{entry.checked ? "✓" : ""}</span>
              <span className="pa-dock-menu-label">{entry.label}</span>
            </button>
          ),
        )}
      </div>
    </>
  );
}
