/// Address-field resolution — `BrowserNavigation.resolve` parity. Only web
/// URLs leave the field: an explicit scheme must still be http/https, bare
/// names become `https://…`, and plain language becomes a Google query —
/// never `file:` or a custom scheme.

export function isWebUrl(url: string): boolean {
  try {
    const parsed = new URL(url);
    return (
      (parsed.protocol === "https:" || parsed.protocol === "http:") &&
      parsed.hostname.length > 0
    );
  } catch {
    return false;
  }
}

const SCHEME = /^[a-zA-Z][a-zA-Z0-9+.-]*:/;

export function resolveBrowserInput(input: string): string | null {
  const text = input.trim();
  if (!text) return null;
  if (SCHEME.test(text)) {
    return isWebUrl(text) ? text : null;
  }
  if (/\s/.test(text)) {
    return `https://www.google.com/search?q=${encodeURIComponent(text)}`;
  }
  const candidate = `https://${text}`;
  return isWebUrl(candidate) ? candidate : null;
}
