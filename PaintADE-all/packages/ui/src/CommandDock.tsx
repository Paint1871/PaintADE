import { type FormEvent, type KeyboardEvent, type ReactNode, type Ref } from "react";

export type VoiceDockState = {
  enabled: boolean;
  active: boolean;
  speaking: boolean;
  label: string;
  onToggle: () => void;
};

export type CommandDockProps = {
  value: string;
  onChange: (value: string) => void;
  onSubmit?: (value: string) => void;
  onSearch?: () => void;
  onPlus?: () => void;
  onSettings?: () => void;
  onFocus?: () => void;
  onKeyDown?: (event: KeyboardEvent<HTMLInputElement>) => void;
  inputRef?: Ref<HTMLInputElement>;
  placeholder?: string;
  projectLabel?: string;
  onProjectTrigger?: () => void;
  onArrange?: () => void;
  voice?: VoiceDockState;
  projectMenu?: ReactNode;
  plusMenu?: ReactNode;
};

export function CommandDock({
  value,
  onChange,
  onSubmit,
  onSearch,
  onPlus,
  onSettings,
  onFocus,
  onKeyDown,
  inputRef,
  placeholder = "Enter a command",
  projectLabel,
  onProjectTrigger,
  onArrange,
  voice,
  projectMenu,
  plusMenu,
}: CommandDockProps) {
  const handleSubmit = (event: FormEvent<HTMLFormElement>) => {
    event.preventDefault();
    onSubmit?.(value);
  };

  const onFieldKeyDown = (event: KeyboardEvent<HTMLInputElement>) => {
    onKeyDown?.(event);
    if (event.defaultPrevented) return;
    if (event.key === "Escape") {
      event.currentTarget.blur();
    }
  };

  return (
    <div className="pa-dock-wrap">
      <form className="pa-dock" aria-label="Command dock" onSubmit={handleSubmit}>
        <span className="pa-dock-glass" aria-hidden="true" />
        <svg
          className="pa-dock-stroke"
          viewBox="0 0 594 40"
          preserveAspectRatio="none"
          aria-hidden="true"
        >
          <polygon
            fill="none"
            stroke="rgba(111, 179, 199, 0.46)"
            strokeWidth="1"
            points="6,0.5 588,0.5 593.5,6 593.5,34 588,39.5 6,39.5 0.5,34 0.5,6"
          />
        </svg>
        <span className="pa-dock-tick is-tl" aria-hidden="true" />
        <span className="pa-dock-tick is-br" aria-hidden="true" />
        <input
          ref={inputRef}
          className="pa-dock-field"
          type="text"
          name="command"
          autoComplete="off"
          autoCorrect="off"
          spellCheck={false}
          aria-label="Command"
          placeholder={placeholder}
          value={value}
          onChange={(event) => onChange(event.target.value)}
          onFocus={onFocus}
          onKeyDown={onFieldKeyDown}
        />
        {projectLabel !== undefined ? (
          <div className="pa-dock-anchor">
            <button
              type="button"
              className="pa-dock-btn pa-dock-project"
              aria-label="Switch project"
              aria-haspopup="menu"
              title="Switch project"
              onClick={onProjectTrigger}
            >
              <span className="pa-dock-project-label">{projectLabel}</span>
              <svg viewBox="0 0 16 16" aria-hidden="true">
                <path
                  d="M4 6.5 L8 10.5 L12 6.5"
                  fill="none"
                  stroke="currentColor"
                  strokeWidth="1.4"
                  strokeLinecap="round"
                  strokeLinejoin="round"
                />
              </svg>
            </button>
            {projectMenu}
          </div>
        ) : null}
        <span className="pa-dock-divider" aria-hidden="true" />
        <div className="pa-dock-actions">
          {voice ? (
            <button
              type="button"
              className={`pa-dock-btn pa-dock-mic${voice.enabled ? "" : " is-off"}${voice.active ? " is-active" : ""}${voice.speaking ? " is-speaking" : ""}`}
              aria-label={voice.enabled ? (voice.active ? "Stop voice" : "Start voice") : "Enable voice"}
              aria-pressed={voice.active}
              title={voice.label}
              onClick={voice.onToggle}
            >
              <svg viewBox="0 0 16 16" aria-hidden="true">
                <rect
                  x="5.5"
                  y="2"
                  width="5"
                  height="8"
                  rx="2.5"
                  fill="none"
                  stroke="currentColor"
                  strokeWidth="1.2"
                />
                <path
                  d="M3.5 7.5a4.5 4.5 0 0 0 9 0 M8 12v2.5"
                  fill="none"
                  stroke="currentColor"
                  strokeWidth="1.2"
                  strokeLinecap="round"
                />
              </svg>
            </button>
          ) : null}
          <button
            type="button"
            className="pa-dock-btn"
            aria-label="Command search"
            title="Command search"
            onClick={onSearch}
          >
            <svg viewBox="0 0 16 16" aria-hidden="true">
              <circle
                cx="7"
                cy="7"
                r="4.25"
                fill="none"
                stroke="currentColor"
                strokeWidth="1.25"
              />
              <path
                d="M10.4 10.4 L13.5 13.5"
                fill="none"
                stroke="currentColor"
                strokeWidth="1.25"
                strokeLinecap="round"
              />
            </svg>
          </button>
          {onArrange ? (
            <button
              type="button"
              className="pa-dock-btn"
              aria-label="Arrange windows"
              title="Arrange windows"
              onClick={onArrange}
            >
              <svg viewBox="0 0 16 16" aria-hidden="true">
                <path
                  d="M2.5 2.5h4v4h-4zM9.5 2.5h4v4h-4zM2.5 9.5h4v4h-4zM9.5 9.5h4v4h-4z"
                  fill="none"
                  stroke="currentColor"
                  strokeWidth="1.15"
                  strokeLinejoin="round"
                />
              </svg>
            </button>
          ) : null}
          <div className="pa-dock-anchor">
            <button
              type="button"
              className="pa-dock-btn"
              aria-label="New window"
              aria-haspopup="menu"
              title="New window"
              onClick={onPlus}
            >
              <svg viewBox="0 0 16 16" aria-hidden="true">
                <path
                  d="M8 3.5 V12.5 M3.5 8 H12.5"
                  fill="none"
                  stroke="currentColor"
                  strokeWidth="1.35"
                  strokeLinecap="round"
                />
              </svg>
            </button>
            {plusMenu}
          </div>
          <button
            type="button"
            className="pa-dock-btn"
            aria-label="Settings"
            title="Settings"
            onClick={onSettings}
          >
            <svg viewBox="0 0 16 16" aria-hidden="true">
              <path
                d="M6.6 2.4h2.8l.4 1.7 1.6.7 1.6-1 1.4 2.4-1.3 1.2v1.8l1.3 1.2-1.4 2.4-1.6-1-1.6.7-.4 1.7H6.6l-.4-1.7-1.6-.7-1.6 1-1.4-2.4 1.3-1.2V7.4L1.6 6.2l1.4-2.4 1.6 1 1.6-.7z"
                fill="none"
                stroke="currentColor"
                strokeWidth="1.15"
                strokeLinejoin="round"
              />
              <circle
                cx="8"
                cy="8"
                r="1.85"
                fill="none"
                stroke="currentColor"
                strokeWidth="1.15"
              />
            </svg>
          </button>
        </div>
      </form>
    </div>
  );
}
