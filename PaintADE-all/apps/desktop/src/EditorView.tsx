import { useEffect, useRef, useState, type PointerEvent } from "react";
import { defaultKeymap, history, historyKeymap, indentWithTab } from "@codemirror/commands";
import { javascript } from "@codemirror/lang-javascript";
import { EditorState } from "@codemirror/state";
import { drawSelection, EditorView as CodeMirrorView, highlightActiveLine, keymap, lineNumbers } from "@codemirror/view";
import type { EditorCard, WorldFrame } from "@paintade/protocol";
import { closeEditor, loadEditor, writeEditor } from "./pty";

const MIN_WIDTH = 320;
const MIN_HEIGHT = 220;
const DISCARD_ARM_MS = 3200;

/// Syntax mode by file extension — JS-family languages get CodeMirror's
/// javascript pack, everything else stays plain text.
function codeLanguageFor(path: string) {
  const lower = path.toLocaleLowerCase();
  return /\.(c|m)?js|jsx|ts|tsx|json|jsonc$/.test(lower)
    ? javascript({ jsx: /jsx|tsx$/.test(lower), typescript: /tsx?|jsonc?$/.test(lower) })
    : [];
}

/// Unsaved buffers survive an unmount (focus mode unmounts every editor
/// view), keyed by card id and bound to the path they were edited under.
const drafts = new Map<string, { path: string; doc: string }>();

type Props = {
  editor: EditorCard;
  zIndex: number;
  onActivate: (id: string) => void;
  onClosed: () => void;
  onFeedback: (text: string) => void;
  onFrameChange: (id: string, frame: WorldFrame) => void;
};

type DragState = {
  kind: "move" | "resize";
  pointerId: number;
  startX: number;
  startY: number;
  origin: WorldFrame;
};

/** Session-only workspace editor.  The host owns file validation and writes. */
export function EditorView({ editor, zIndex, onActivate, onClosed, onFeedback, onFrameChange }: Props) {
  const hostRef = useRef<HTMLDivElement>(null);
  const viewRef = useRef<CodeMirrorView | null>(null);
  const drag = useRef<DragState | null>(null);
  const discardTimer = useRef<number | null>(null);
  const switchTimer = useRef<number | null>(null);
  const draft = drafts.get(editor.id);
  const restored = draft !== undefined && draft.path === (editor.path ?? "") ? draft : undefined;
  const [dirty, setDirtyState] = useState(restored !== undefined);
  const dirtyRef = useRef(restored !== undefined);
  const revision = useRef(0);
  const pathRef = useRef(editor.path ?? "");
  pathRef.current = editor.path ?? "";
  const setDirty = (value: boolean) => {
    dirtyRef.current = value;
    setDirtyState(value);
  };
  const [discardArmed, setDiscardArmed] = useState(false);
  const [dragging, setDragging] = useState(false);
  const [pathEditing, setPathEditing] = useState(false);
  const [pathDraft, setPathDraft] = useState("");
  const [switchArmed, setSwitchArmed] = useState(false);
  const frame = editor.frame;

  // Shared by mount and file-switch: a switch replaces the whole state
  // (fresh doc AND fresh undo history). Undo must never reach back across
  // a file boundary — otherwise Cmd+Z + Save writes the old file's content
  // into the new one.
  const createEditorState = (doc: string, path: string) =>
    EditorState.create({
      doc,
      extensions: [
        lineNumbers(),
        highlightActiveLine(),
        drawSelection(),
        history(),
        keymap.of([...defaultKeymap, ...historyKeymap, indentWithTab]),
        codeLanguageFor(path),
        CodeMirrorView.updateListener.of((update) => {
          if (update.docChanged) {
            revision.current += 1;
            setDirty(true);
          }
        }),
      ],
    });

  useEffect(() => {
    const host = hostRef.current;
    if (!host) return;
    const view = new CodeMirrorView({
      state: createEditorState(restored?.doc ?? editor.content, editor.path ?? ""),
      parent: host,
    });
    viewRef.current = view;
    return () => {
      if (dirtyRef.current) {
        drafts.set(editor.id, { path: pathRef.current, doc: view.state.doc.toString() });
      } else {
        drafts.delete(editor.id);
      }
      view.destroy();
      viewRef.current = null;
    };
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [editor.id]);

  useEffect(() => () => {
    if (discardTimer.current !== null) window.clearTimeout(discardTimer.current);
    if (switchTimer.current !== null) window.clearTimeout(switchTimer.current);
  }, []);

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
    onActivate(editor.id);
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
    const savedRevision = revision.current;
    void writeEditor(editor.id, content)
      .then(() => {
        // Keystrokes that landed while the write was in flight are not on
        // disk — the buffer stays dirty.
        if (revision.current === savedRevision) setDirty(false);
        onFeedback("Editor saved.");
      })
      .catch((error: unknown) => onFeedback(`ERROR · ${String(error)}`));
  };

  const disarmSwitch = () => {
    if (switchTimer.current !== null) {
      window.clearTimeout(switchTimer.current);
      switchTimer.current = null;
    }
    setSwitchArmed(false);
  };

  // Retarget the card onto another workspace file. A dirty buffer needs a
  // second Enter — the unsaved content cannot be recovered once swapped.
  const submitPath = () => {
    const path = pathDraft.trim();
    if (!path) { setPathEditing(false); disarmSwitch(); return; }
    if (dirty && !switchArmed) {
      setSwitchArmed(true);
      if (switchTimer.current !== null) window.clearTimeout(switchTimer.current);
      switchTimer.current = window.setTimeout(() => setSwitchArmed(false), DISCARD_ARM_MS);
      return;
    }
    disarmSwitch();
    const loadRevision = revision.current;
    void loadEditor(editor.id, path)
      .then((card) => {
        if (revision.current !== loadRevision) {
          onFeedback("Editor not switched — the buffer changed while the file was loading.");
          return;
        }
        // setState, not a doc-swap transaction: the swap would be an
        // undoable change, so the old file's undo history would bleed into
        // the buffer now bound to the new path.
        viewRef.current?.setState(createEditorState(card.content, card.path ?? ""));
        setDirty(false);
        setPathEditing(false);
        onFeedback(`Editor switched to ${card.path ?? card.title}.`);
      })
      .catch((error: unknown) => onFeedback(`ERROR · ${String(error)}`));
  };

  // Closing with unsaved edits arms a short confirm window first — the card
  // is session-only, so a discarded buffer cannot be recovered.
  const requestClose = () => {
    if (dirty && !discardArmed) {
      setDiscardArmed(true);
      if (discardTimer.current !== null) window.clearTimeout(discardTimer.current);
      discardTimer.current = window.setTimeout(() => setDiscardArmed(false), DISCARD_ARM_MS);
      return;
    }
    if (discardTimer.current !== null) window.clearTimeout(discardTimer.current);
    drafts.delete(editor.id);
    dirtyRef.current = false;
    void closeEditor(editor.id).then(onClosed);
  };

  return <section
    className={`editor-card${dragging ? " is-dragging" : ""}`}
    style={{ left: frame.x, top: frame.y, width: frame.width, height: frame.height, zIndex }}
    aria-label={editor.title}
    onPointerDown={() => onActivate(editor.id)}
  >
    <header
      className="editor-card-header"
      onPointerDown={(event) => beginDrag(event, "move")}
      onPointerMove={onPointerMove}
      onPointerUp={endDrag}
      onPointerCancel={endDrag}
      title={editor.path ?? "Untitled session note"}
    >
      <span className="editor-card-dot" aria-hidden="true" />
      {pathEditing ? (
        <input
          className="editor-path-input"
          type="text"
          spellCheck={false}
          autoFocus
          aria-label={switchArmed ? "Unsaved changes — press Enter again to discard" : "Workspace-relative path to open"}
          title={switchArmed ? "Unsaved changes — press Enter again to discard them" : "Enter opens the file, Escape cancels"}
          placeholder={editor.path ?? "path/in/workspace.txt"}
          defaultValue={editor.path ?? ""}
          onChange={(event) => setPathDraft(event.target.value)}
          onKeyDown={(event) => {
            event.stopPropagation();
            if (event.key === "Enter") submitPath();
            else if (event.key === "Escape") { setPathEditing(false); disarmSwitch(); }
          }}
          onBlur={() => { setPathEditing(false); disarmSwitch(); }}
          onPointerDown={(event) => event.stopPropagation()}
        />
      ) : (
        <button
          type="button"
          className="editor-card-title"
          title={`${editor.path ?? "Untitled session note"} — click to open a different file`}
          onPointerDown={(event) => event.stopPropagation()}
          onClick={(event) => {
            event.stopPropagation();
            setPathDraft(editor.path ?? "");
            disarmSwitch();
            setPathEditing(true);
          }}
        >
          {editor.title}
          {dirty ? <i className="editor-dirty-dot" aria-hidden="true" /> : null}
        </button>
      )}
      <span className={`editor-state${dirty ? " is-dirty" : ""}`}>{dirty ? "Edited" : "Saved"}</span>
      <button
        type="button"
        className={`editor-card-close${discardArmed ? " is-armed" : ""}`}
        aria-label={discardArmed ? `Close ${editor.title} without saving` : `Close ${editor.title}`}
        title={discardArmed ? "Unsaved changes — click again to discard" : `Close ${editor.title}`}
        onPointerDown={(event) => event.stopPropagation()}
        onClick={(event) => { event.stopPropagation(); requestClose(); }}
      >{discardArmed ? "!" : "×"}</button>
    </header>
    <div ref={hostRef} className="editor-surface" aria-label="Editor content" />
    <footer>
      <span className="editor-card-note">Session only — the card does not return after a restart.</span>
      <button type="button" className="editor-card-save" onClick={save} disabled={!dirty}>Save</button>
    </footer>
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
