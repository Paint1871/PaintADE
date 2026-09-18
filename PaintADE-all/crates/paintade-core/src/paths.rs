//! Platform data roots. Tauri never defaults to Swift's `PaintADE` folder.

use std::collections::HashMap;
use std::path::{Component, Path, PathBuf};

/// Override for isolated runs. Relative values and a lone `\` are ignored.
pub const APP_SUPPORT_ENV: &str = "PAINTADE_APP_SUPPORT_DIR";
/// Further override for the CLI/MCP bridge directory. Same absolute rules.
pub const BRIDGE_DIR_ENV: &str = "PAINTADE_BRIDGE_DIR";

const MACOS_APP_SUPPORT: &str = "Library/Application Support/PaintADE-Desktop";
const LINUX_APP_DIR: &str = "paintade-desktop";
const WINDOWS_APP_DIR: &str = "PaintADE-Desktop";
pub const PROJECTS_FOLDER: &str = "PaintADE-Projekte";

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum HostOs {
    Macos,
    Linux,
    Windows,
}

impl HostOs {
    pub fn current() -> Self {
        if cfg!(windows) {
            Self::Windows
        } else if cfg!(target_os = "macos") {
            Self::Macos
        } else {
            Self::Linux
        }
    }
}

/// Resolves PaintADE-owned paths from an explicit environment map.
#[derive(Debug, Clone)]
pub struct PathResolver {
    pub os: HostOs,
    env: HashMap<String, String>,
}

impl PathResolver {
    pub fn from_env_map(os: HostOs, env: HashMap<String, String>) -> Self {
        Self { os, env }
    }

    pub fn from_process() -> Self {
        Self {
            os: HostOs::current(),
            env: std::env::vars().collect(),
        }
    }

    pub fn app_support_root(&self) -> PathBuf {
        if let Some(raw) = self.env.get(APP_SUPPORT_ENV) {
            if is_valid_app_support_override(raw, self.os) {
                return standardize(PathBuf::from(raw));
            }
        }
        self.default_app_support_root()
    }

    /// Resolution order: `PAINTADE_BRIDGE_DIR` (absolute) → `$root/bridge` → platform default.
    pub fn bridge_dir(&self) -> PathBuf {
        if let Some(raw) = self.env.get(BRIDGE_DIR_ENV) {
            if is_valid_app_support_override(raw, self.os) {
                return standardize(PathBuf::from(raw));
            }
        }
        bridge_dir(&self.app_support_root())
    }

    pub fn default_app_support_root(&self) -> PathBuf {
        match self.os {
            HostOs::Macos => self.home_dir().join(MACOS_APP_SUPPORT),
            HostOs::Linux => {
                if let Some(xdg) = self
                    .env
                    .get("XDG_DATA_HOME")
                    .filter(|value| is_unix_absolute(value))
                {
                    PathBuf::from(xdg).join(LINUX_APP_DIR)
                } else {
                    self.home_dir()
                        .join(".local")
                        .join("share")
                        .join(LINUX_APP_DIR)
                }
            }
            HostOs::Windows => {
                let appdata = self
                    .env
                    .get("APPDATA")
                    .filter(|value| !value.is_empty())
                    .map(PathBuf::from)
                    .unwrap_or_else(|| self.home_dir().join("AppData").join("Roaming"));
                appdata.join(WINDOWS_APP_DIR)
            }
        }
    }

    pub fn projects_base(&self) -> PathBuf {
        if self.os == HostOs::Linux {
            if let Some(docs) = self
                .env
                .get("XDG_DOCUMENTS_DIR")
                .filter(|value| is_unix_absolute(value))
            {
                return PathBuf::from(docs).join(PROJECTS_FOLDER);
            }
        }
        self.home_dir().join("Documents").join(PROJECTS_FOLDER)
    }

    pub fn home_dir(&self) -> PathBuf {
        let key = if self.os == HostOs::Windows {
            "USERPROFILE"
        } else {
            "HOME"
        };
        self.env
            .get(key)
            .filter(|value| !value.is_empty())
            .map(PathBuf::from)
            .unwrap_or_else(|| {
                PathBuf::from(if self.os == HostOs::Windows {
                    "C:\\"
                } else {
                    "/"
                })
            })
    }
}

pub fn resolved_root() -> PathBuf {
    PathResolver::from_process().app_support_root()
}

pub fn sessions_db(root: &Path) -> PathBuf {
    root.join("sessions.db")
}

pub fn bridge_dir(root: &Path) -> PathBuf {
    root.join("bridge")
}

pub fn audit_log(root: &Path) -> PathBuf {
    root.join("audit.jsonl")
}

pub fn backgrounds_dir(root: &Path) -> PathBuf {
    root.join("backgrounds")
}

pub fn mcp_dir(root: &Path) -> PathBuf {
    root.join("mcp")
}

pub fn boards_dir(root: &Path) -> PathBuf {
    root.join("boards")
}

pub fn image_artifacts_dir(root: &Path) -> PathBuf {
    root.join("image-artifacts")
}

pub fn config_path(root: &Path) -> PathBuf {
    root.join("config.json")
}

/// Absolute override rules ported from `PaintADEPaths` plus the Windows drive-root contract.
pub fn is_valid_app_support_override(raw: &str, os: HostOs) -> bool {
    if raw.is_empty() {
        return false;
    }
    match os {
        HostOs::Macos | HostOs::Linux => is_unix_absolute(raw),
        HostOs::Windows => is_windows_absolute_override(raw),
    }
}

fn is_unix_absolute(raw: &str) -> bool {
    !raw.is_empty() && raw.starts_with('/')
}

fn is_windows_absolute_override(raw: &str) -> bool {
    if raw == "\\" || raw == "/" {
        return false;
    }
    let bytes = raw.as_bytes();
    if bytes.len() >= 3
        && bytes[0].is_ascii_alphabetic()
        && bytes[1] == b':'
        && (bytes[2] == b'\\' || bytes[2] == b'/')
    {
        return true;
    }
    raw.starts_with("\\\\") || raw.starts_with("//")
}

fn standardize(path: PathBuf) -> PathBuf {
    let mut out = PathBuf::new();
    for component in path.components() {
        match component {
            Component::CurDir => {}
            Component::ParentDir => {
                let _ = out.pop();
            }
            other => out.push(other.as_os_str()),
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    fn env(pairs: &[(&str, &str)]) -> HashMap<String, String> {
        pairs
            .iter()
            .map(|(k, v)| ((*k).to_string(), (*v).to_string()))
            .collect()
    }

    #[test]
    fn unix_override_must_be_absolute() {
        let resolver = PathResolver::from_env_map(
            HostOs::Macos,
            env(&[
                ("HOME", "/Users/tester"),
                (APP_SUPPORT_ENV, "/tmp/paintade-iso"),
            ]),
        );
        assert_eq!(
            resolver.app_support_root(),
            PathBuf::from("/tmp/paintade-iso")
        );

        let ignored = PathResolver::from_env_map(
            HostOs::Macos,
            env(&[
                ("HOME", "/Users/tester"),
                (APP_SUPPORT_ENV, "relative/path"),
            ]),
        );
        assert_eq!(
            ignored.app_support_root(),
            PathBuf::from("/Users/tester/Library/Application Support/PaintADE-Desktop")
        );
        assert!(!is_valid_app_support_override("", HostOs::Linux));
        assert!(!is_valid_app_support_override("C:\\foo", HostOs::Linux));
    }

    #[test]
    fn macos_default_is_distinct_from_swift() {
        let resolver = PathResolver::from_env_map(HostOs::Macos, env(&[("HOME", "/Users/tester")]));
        let root = resolver.app_support_root();
        assert!(root.ends_with("PaintADE-Desktop"));
        assert!(!root.ends_with("PaintADE"));
        assert_eq!(
            root,
            PathBuf::from("/Users/tester/Library/Application Support/PaintADE-Desktop")
        );
    }

    #[test]
    fn linux_uses_xdg_or_local_share() {
        let xdg = PathResolver::from_env_map(
            HostOs::Linux,
            env(&[
                ("HOME", "/home/tester"),
                ("XDG_DATA_HOME", "/home/tester/.data"),
            ]),
        );
        assert_eq!(
            xdg.app_support_root(),
            PathBuf::from("/home/tester/.data/paintade-desktop")
        );

        let fallback = PathResolver::from_env_map(HostOs::Linux, env(&[("HOME", "/home/tester")]));
        assert_eq!(
            fallback.app_support_root(),
            PathBuf::from("/home/tester/.local/share/paintade-desktop")
        );
    }

    #[test]
    fn windows_override_rejects_relative_and_lone_slash() {
        assert!(is_valid_app_support_override(
            r"D:\paintade-isolated",
            HostOs::Windows
        ));
        assert!(is_valid_app_support_override(
            r"\\server\share\paintade",
            HostOs::Windows
        ));
        assert!(is_valid_app_support_override(
            "//server/share/p",
            HostOs::Windows
        ));
        assert!(!is_valid_app_support_override(r"\", HostOs::Windows));
        assert!(!is_valid_app_support_override("/", HostOs::Windows));
        assert!(!is_valid_app_support_override(r".\foo", HostOs::Windows));
        assert!(!is_valid_app_support_override("foo", HostOs::Windows));
        assert!(!is_valid_app_support_override("", HostOs::Windows));

        let resolver = PathResolver::from_env_map(
            HostOs::Windows,
            env(&[
                ("USERPROFILE", r"C:\Users\tester"),
                ("APPDATA", r"C:\Users\tester\AppData\Roaming"),
                (APP_SUPPORT_ENV, r"\"),
            ]),
        );
        assert_eq!(
            resolver.app_support_root(),
            PathBuf::from(r"C:\Users\tester\AppData\Roaming").join("PaintADE-Desktop")
        );

        let override_ok = PathResolver::from_env_map(
            HostOs::Windows,
            env(&[
                ("USERPROFILE", r"C:\Users\tester"),
                (APP_SUPPORT_ENV, r"D:\paintade-isolated"),
            ]),
        );
        assert_eq!(
            override_ok.app_support_root(),
            PathBuf::from(r"D:\paintade-isolated")
        );
    }

    #[test]
    fn projects_stay_under_documents() {
        let mac = PathResolver::from_env_map(HostOs::Macos, env(&[("HOME", "/Users/tester")]));
        assert_eq!(
            mac.projects_base(),
            PathBuf::from("/Users/tester/Documents/PaintADE-Projekte")
        );
        let linux = PathResolver::from_env_map(
            HostOs::Linux,
            env(&[
                ("HOME", "/home/tester"),
                ("XDG_DOCUMENTS_DIR", "/home/tester/Docs"),
            ]),
        );
        assert_eq!(
            linux.projects_base(),
            PathBuf::from("/home/tester/Docs/PaintADE-Projekte")
        );
    }

    #[test]
    fn bridge_dir_prefers_explicit_override_then_app_support() {
        let default = PathResolver::from_env_map(HostOs::Macos, env(&[("HOME", "/Users/tester")]));
        assert_eq!(
            default.bridge_dir(),
            PathBuf::from("/Users/tester/Library/Application Support/PaintADE-Desktop/bridge")
        );

        let via_root = PathResolver::from_env_map(
            HostOs::Macos,
            env(&[
                ("HOME", "/Users/tester"),
                (APP_SUPPORT_ENV, "/tmp/paintade-iso"),
            ]),
        );
        assert_eq!(
            via_root.bridge_dir(),
            PathBuf::from("/tmp/paintade-iso/bridge")
        );

        let via_bridge = PathResolver::from_env_map(
            HostOs::Linux,
            env(&[
                ("HOME", "/home/tester"),
                (APP_SUPPORT_ENV, "/tmp/paintade-iso"),
                (BRIDGE_DIR_ENV, "/var/paintade/bridge"),
            ]),
        );
        assert_eq!(
            via_bridge.bridge_dir(),
            PathBuf::from("/var/paintade/bridge")
        );

        let relative_ignored = PathResolver::from_env_map(
            HostOs::Macos,
            env(&[
                ("HOME", "/Users/tester"),
                (BRIDGE_DIR_ENV, "relative/bridge"),
            ]),
        );
        assert_eq!(
            relative_ignored.bridge_dir(),
            PathBuf::from("/Users/tester/Library/Application Support/PaintADE-Desktop/bridge")
        );
    }
}
