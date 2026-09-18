//! Safe address handling for remote research cards and local HTML previews.
use std::path::{Path, PathBuf};

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LocalPreview {
    pub file_path: PathBuf,
    pub root: PathBuf,
}

pub fn resolve(input: &str) -> Option<String> {
    let text = input.trim();
    if text.is_empty() || text.chars().any(|c| c.is_control()) {
        return None;
    }
    if text.contains("://") {
        return is_web_url(text).then(|| text.to_owned());
    }
    if text.chars().any(char::is_whitespace) {
        return Some(format!(
            "https://www.google.com/search?q={}",
            percent_encode(text)
        ));
    }
    let url = format!("https://{text}");
    is_web_url(&url).then_some(url)
}

pub fn is_web_url(value: &str) -> bool {
    let Some((scheme, rest)) = value.split_once("://") else {
        return false;
    };
    if !matches!(scheme.to_ascii_lowercase().as_str(), "http" | "https")
        || rest.is_empty()
        || rest.chars().any(|c| c.is_whitespace() || c.is_control())
    {
        return false;
    }
    let authority = rest.split(['/', '?', '#']).next().unwrap_or("");
    !authority.is_empty()
        && !authority.starts_with(':')
        && authority
            .split('@')
            .next_back()
            .is_some_and(|host| !host.is_empty())
}

pub fn is_local_web_url(value: &str) -> bool {
    if !is_web_url(value) {
        return false;
    }
    let authority = value
        .split("://")
        .nth(1)
        .unwrap_or("")
        .split(['/', '?', '#'])
        .next()
        .unwrap_or("")
        .split('@')
        .next_back()
        .unwrap_or("");
    let host = authority
        .trim_matches(['[', ']'])
        .split(':')
        .next()
        .unwrap_or("")
        .to_ascii_lowercase();
    matches!(host.as_str(), "localhost" | "127.0.0.1" | "::1" | "0.0.0.0")
}

pub fn resolve_local_preview(relative: &str, workspace: &Path) -> Option<LocalPreview> {
    let raw = relative.trim();
    if raw.is_empty() || Path::new(raw).is_absolute() || raw.starts_with('~') {
        return None;
    }
    if raw
        .split(['/', '\\'])
        .any(|part| part == ".." || part.is_empty() && raw.contains("//"))
    {
        return None;
    }
    let root = std::fs::canonicalize(workspace).ok()?;
    if !root.is_dir() {
        return None;
    }
    let file = std::fs::canonicalize(root.join(raw)).ok()?;
    if !file.starts_with(&root) || !file.is_file() {
        return None;
    }
    let extension = file
        .extension()
        .and_then(|v| v.to_str())
        .unwrap_or("")
        .to_ascii_lowercase();
    if extension != "html" && extension != "htm" {
        return None;
    }
    Some(LocalPreview {
        file_path: file,
        root,
    })
}

fn percent_encode(value: &str) -> String {
    value
        .bytes()
        .map(|b| {
            if b.is_ascii_alphanumeric() || b"-._~".contains(&b) {
                (b as char).to_string()
            } else {
                format!("%{b:02X}")
            }
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn address_rules() {
        assert_eq!(
            resolve("https://example.com/research"),
            Some("https://example.com/research".into())
        );
        assert!(resolve("swift appkit canvas")
            .unwrap()
            .starts_with("https://www.google.com/search?q="));
        assert!(resolve("file:///etc/passwd").is_none());
        assert!(is_local_web_url("http://127.0.0.1:4173/"));
        assert!(!is_local_web_url("https://example.com"));
    }
    #[test]
    fn local_preview_stays_under_root() {
        let dir = tempfile::tempdir().unwrap();
        std::fs::write(dir.path().join("index.html"), "<h1>x</h1>").unwrap();
        assert!(resolve_local_preview("index.html", dir.path()).is_some());
        assert!(resolve_local_preview("../index.html", dir.path()).is_none());
    }
}
