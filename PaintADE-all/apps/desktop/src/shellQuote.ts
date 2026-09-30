const IS_WINDOWS = typeof navigator !== "undefined" && /win/i.test(navigator.platform ?? "");

/// Windows shells (cmd.exe / PowerShell) do not treat single quotes as
/// quoting, so the path is double-quoted — `&`, `|`, `(` stay literal in
/// both. Characters that still expand inside double quotes in one of them
/// (`%`, `!`, `^`, `$`, backtick, `"`) cannot be quoted for both shells and
/// the drop is refused instead of typed.
export const quoteDroppedPath = (path: string, windows = IS_WINDOWS): string | null => {
  if (!windows) return `'${path.replace(/'/g, "'\\''")}'`;
  return /[%!^$`"\r\n]/.test(path) ? null : `"${path}"`;
};
