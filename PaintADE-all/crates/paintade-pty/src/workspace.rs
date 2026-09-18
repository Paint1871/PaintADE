//! Workspace cwd policy. A set workspace never falls back to $HOME.

use std::env;
use std::path::{Path, PathBuf};

use crate::error::PtyError;

/// Resolve the PTY cwd. `None` is the no-project page and may use `$HOME`.
/// A provided workspace must exist, be a real directory, not a symlink, and
/// be readable and writable — otherwise `WorkspaceUnavailable`.
pub fn resolve_cwd(workspace: Option<&Path>) -> Result<PathBuf, PtyError> {
    match workspace {
        Some(path) => validate_workspace(path),
        None => home_dir().ok_or(PtyError::WorkspaceUnavailable),
    }
}

/// Fail-closed workspace check. Does not follow the leaf symlink.
pub fn validate_workspace(path: &Path) -> Result<PathBuf, PtyError> {
    let meta = std::fs::symlink_metadata(path).map_err(|_| PtyError::WorkspaceUnavailable)?;
    if meta.file_type().is_symlink() || !meta.is_dir() {
        return Err(PtyError::WorkspaceUnavailable);
    }
    if !is_readable_writable(path) {
        return Err(PtyError::WorkspaceUnavailable);
    }
    Ok(path.to_path_buf())
}

fn home_dir() -> Option<PathBuf> {
    env::var_os(if cfg!(windows) { "USERPROFILE" } else { "HOME" })
        .filter(|value| !value.is_empty())
        .map(PathBuf::from)
}

fn is_readable_writable(path: &Path) -> bool {
    #[cfg(unix)]
    {
        use std::ffi::CString;
        use std::os::unix::ffi::OsStrExt;
        let Ok(c_path) = CString::new(path.as_os_str().as_bytes()) else {
            return false;
        };
        unsafe { libc::access(c_path.as_ptr(), libc::R_OK | libc::W_OK) == 0 }
    }
    #[cfg(not(unix))]
    {
        // Windows has no portable access(2).  Validate both read and write by
        // creating and removing a private probe file in the directory. The
        // name is unique per call so concurrent validations cannot collide.
        static PROBE_COUNTER: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);
        let probe = path.join(format!(
            ".paintade-write-test-{}-{}",
            std::process::id(),
            PROBE_COUNTER.fetch_add(1, std::sync::atomic::Ordering::Relaxed)
        ));
        match std::fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .open(&probe)
        {
            Ok(_) => std::fs::remove_file(probe).is_ok(),
            Err(_) => false,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use tempfile::TempDir;

    #[test]
    fn missing_workspace_is_unavailable() {
        let err =
            validate_workspace(Path::new("/definitely-missing-paintade-workspace")).unwrap_err();
        assert_eq!(err, PtyError::WorkspaceUnavailable);
    }

    #[test]
    fn file_is_not_a_workspace() {
        let dir = TempDir::new().unwrap();
        let file = dir.path().join("file");
        std::fs::write(&file, b"x").unwrap();
        assert_eq!(
            validate_workspace(&file).unwrap_err(),
            PtyError::WorkspaceUnavailable
        );
    }

    #[cfg(unix)]
    #[test]
    fn symlink_workspace_does_not_fall_back_to_home() {
        let dir = TempDir::new().unwrap();
        let real = dir.path().join("real");
        let link = dir.path().join("link");
        std::fs::create_dir(&real).unwrap();
        std::os::unix::fs::symlink(&real, &link).unwrap();
        assert_eq!(
            resolve_cwd(Some(&link)).unwrap_err(),
            PtyError::WorkspaceUnavailable
        );
        let home = resolve_cwd(None);
        if let Ok(home) = home {
            assert_ne!(home, real);
        }
    }

    #[cfg(unix)]
    #[test]
    fn real_directory_is_accepted() {
        let dir = TempDir::new().unwrap();
        let cwd = validate_workspace(dir.path()).unwrap();
        assert_eq!(cwd, dir.path());
    }
}
