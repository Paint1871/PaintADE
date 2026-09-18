import { useEffect, useRef, useState, type PointerEvent } from "react";
import { defaultKeymap, history, historyKeymap, indentWithTab } from "@codemirror/commands";
import { javascript } from "@codemirror/lang-javascript";
import { EditorState } from "@codemirror/state";
import { drawSelection, EditorView as CodeMirrorView, highlightActiveLine, keymap, lineNumbers } from "@codemirror/view";
import type { EditorCard, WorldFrame } from "@paintade/protocol";
import { closeEditor, writeEditor } from "./pty";

const MIN_WIDTH = 320;
const MIN_HEIGHT = 220;

type Props = { editor: EditorCard; onClosed: () => void; onFeedback: (text: string) => void; onFrameChange: (id: string, frame: WorldFrame) => void };

type DragState = {
  kind: "move" | "resize";
  pointerId: number;
  startX: number;
  startY: number;
  origin: WorldFrame;
};

/** Session-only workspace editor.  The host owns file validation and writes. */
export function EditorView({ editor, onClosed, onFeedback, onFrameChange }: Props) {
  const hostRef = useRef<HTMLDivElement>(null);
  const viewRef = useRef<CodeMirrorView | null>(null);
  const drag = useRef<DragState | null>(null);
  const [dirty, setDirty] = useState(false);
  const [dragging, setDragging] = useState(false);
  const frame = editor.frame;

  useEffect(() => {
    const host = hostRef.current;
    if (!host) return;
    const path = editor.path ?? "";
    const lowerPath = path.toLocaleLowerCase();
    const codeLanguage = /\.(c|m)?js|jsx|ts|tsx|json|jsonc$/.test(lowerPath)
      ? javascript({ jsx: /jsx|tsx$/.test(lowerPath), typescript: /tsx?|jsonc?$/.test(lowerPath) })
      : [];
    const state = EditorState.create({
      doc: editor.content,
      extensions: [
        lineNumbers(),
        highlightActiveLine(),
        drawSelection(),
        history(),
        keymap.of([...defaultKeymap, ...historyKeymap, indentWithTab]),
        codeLanguage,
        CodeMirrorView.updateListener.of((update) => {
          if (update.docChanged) setDirty(true);
        }),
      ],
    });
    const view = new CodeMirrorView({ state, parent: host });
    viewRef.current = view;
    return () => {
      view.destroy();
      viewRef.current = null;
    };
  }, [editor.id]);

  const beginDrag = (event: PointerEvent<HTMLElement>, kind: DragState["kind"]) => {
    if (event.button !== 0) return;
    event.preventDefault();
    event.stopPropagation();
    event.currentTarget.setPointerCapture(event.pointerId);
    drag.current = {
      kind,
      pointerId: event.pointerId,
      startX: event.clientX,
      startY: event.clientY,
      origin: frame,
    };
    setDragging(true);
  };

  const onPointerMove = (event: PointerEvent<HTMLElement>) => {
    const state = drag.current;
    if (!state || state.pointerId !== event.pointerId) return;
    const dx = event.clientX - state.startX;
    const dy = event.clientY - state.startY;
    onFrameChange(editor.id, state.kind === "move"
      ? { ...state.origin, x: state.origin.x + dx, y: state.origin.y + dy }
      : {
          ...state.origin,
          width: Math.max(MIN_WIDTH, state.origin.width + dx),
          height: Math.max(MIN_HEIGHT, state.origin.height + dy),
        });
  };

  const endDrag = (event: PointerEvent<HTMLElement>) => {
    if (!drag.current || drag.current.pointerId !== event.pointerId) return;
    drag.current = null;
    setDragging(false);
    if (event.currentTarget.hasPointerCapture(event.pointerId)) {
      event.currentTarget.releasePointerCapture(event.pointerId);
    }
  };

  const save = () => {
    const content = viewRef.current?.state.doc.toString() ?? "";
    void writeEditor(editor.id, content)
      .then(() => { setDirty(false); onFeedback("Editor saved."); })
      .catch((error: unknown) => onFeedback(`ERROR · ${String(error)}`));
  };

  return <section
    className={`editor-card${dragging ? " is-dragging" : ""}`}
    style={{ left: frame.x, top: frame.y, width: frame.width, height: frame.height }}
    aria-label={editor.title}
  >
    <header
      onPointerDown={(event) => beginDrag(event, "move")}
      onPointerMove={onPointerMove}
      onPointerUp={endDrag}
      onPointerCancel={endDrag}
    >
      <strong>{editor.title}</strong>
      <span className="editor-state">{dirty ? "Unsaved" : "Saved"}</span>
      <button
        type="button"
        onPointerDown={(event) => event.stopPropagation()}
        onClick={() => void closeEditor(editor.id).then(onClosed)}
      >×</button>
    </header>
    <p>Session only — this editor card will not come back after you restart PaintADE. Sticky text is saved; the window is not.</p>
    <div ref={hostRef} className="editor-surface" aria-label="Editor content" />
    <footer><button type="button" onClick={save} disabled={!dirty}>Save</button></footer>
    <button
      type="button"
      className="editor-card-resize"
      aria-label={`Resize ${editor.title}`}
      onPointerDown={(event) => beginDrag(event, "resize")}
      onPointerMove={onPointerMove}
      onPointerUp={endDrag}
      onPointerCancel={endDrag}
    >
      <svg viewBox="0 0 12 12" aria-hidden="true"><path d="M0 12 L12 0 M5 12 L12 5" fill="none" stroke="currentColor" strokeWidth="1.2" /></svg>
    </button>
  </section>;
}
