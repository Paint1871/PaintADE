//! Single-component folder policy for `PaintADE-Projekte`.

use std::fs;
use std::io;
use std::path::{Path, PathBuf};

use unicode_normalization::UnicodeNormalization;

pub const MAX_FOLDER_NAME_LENGTH: usize = 120;
pub const MAX_CONFLICT_ATTEMPTS: u32 = 10_000;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ProjectPathError {
    EmptyName,
    InvalidName,
    BaseUnavailable,
    OutsideBase,
    TooManyConflicts,
    CreateFailed,
    FolderUnavailable,
}

impl ProjectPathError {
    pub fn feedback_message(self) -> &'static str {
        match self {
            Self::EmptyName => "Enter a project name.",
            Self::InvalidName => "The project name contains invalid characters or path segments.",
            Self::BaseUnavailable | Self::OutsideBase => {
                "The project folder is not safely inside the PaintADE project directory."
            }
            Self::TooManyConflicts => "No available folder could be found for this project name.",
            Self::CreateFailed => "The project folder could not be created.",
            Self::FolderUnavailable => {
                "The selected project folder is not a readable and writable directory."
            }
        }
    }

    pub fn audit_detail(self) -> &'static str {
        match self {
            Self::EmptyName => "empty-name",
            Self::InvalidName => "invalid-name",
            Self::BaseUnavailable => "base-unavailable",
            Self::OutsideBase => "outside-base",
            Self::TooManyConflicts => "conflict-limit",
            Self::CreateFailed => "create-failed",
            Self::FolderUnavailable => "folder-unavailable",
        }
    }
}

impl std::fmt::Display for ProjectPathError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(self.audit_detail())
    }
}

impl std::error::Error for ProjectPathError {}

pub fn normalized_folder_name(raw: &str) -> Result<String, ProjectPathError> {
    let trimmed: String = raw.trim().nfc().collect();
    if trimmed.is_empty() {
        return Err(ProjectPathError::EmptyName);
    }
    if trimmed.chars().count() > MAX_FOLDER_NAME_LENGTH {
        return Err(ProjectPathError::InvalidName);
    }
    let normalized = trimmed.replace(':', "-");
    if normalized.is_empty() {
        return Err(ProjectPathError::EmptyName);
    }
    if normalized == "."
        || normalized == ".."
        || normalized.chars().all(|ch| ch == '.')
        || normalized.contains('/')
        || normalized.contains('\\')
        || normalized.chars().any(|ch| ch.is_control())
    {
        return Err(ProjectPathError::InvalidName);
    }
    Ok(normalized)
}

pub fn is_symbolic_link(path: &Path) -> bool {
    fs::symlink_metadata(path)
        .map(|meta| meta.file_type().is_symlink())
        .unwrap_or(false)
}

pub fn resolved_directory(path: &Path) -> Option<PathBuf> {
    if is_symbolic_link(path) {
        return None;
    }
    let meta = fs::metadata(path).ok()?;
    if !meta.is_dir() {
        return None;
    }
    fs::canonicalize(path).ok()
}

pub fn is_strict_descendant(candidate: &Path, base: &Path) -> bool {
    let base_components: Vec<_> = base.components().collect();
    let candidate_components: Vec<_> = candidate.components().collect();
    if candidate_components.len() <= base_components.len() {
        return false;
    }
    candidate_components
        .iter()
        .take(base_components.len())
        .eq(base_components.iter())
}

pub fn candidate_path(raw_name: &str, base: &Path) -> Result<PathBuf, ProjectPathError> {
    let name = normalized_folder_name(raw_name)?;
    let resolved_base = resolved_directory(base).ok_or(ProjectPathError::BaseUnavailable)?;
    let lexical = resolved_base.join(&name);
    if !is_strict_descendant(&lexical, &resolved_base) {
        return Err(ProjectPathError::OutsideBase);
    }
    if is_symbolic_link(&lexical) {
        return Err(ProjectPathError::OutsideBase);
    }
    let resolved_candidate = fs::canonicalize(&lexical).unwrap_or_else(|_| {
        lexical
            .parent()
            .and_then(|parent| fs::canonicalize(parent).ok().map(|p| p.join(name.as_str())))
            .unwrap_or_else(|| lexical.clone())
    });
    if !is_strict_descendant(&resolved_candidate, &resolved_base) {
        return Err(ProjectPathError::OutsideBase);
    }
    Ok(lexical)
}

/// Creates `base/<name>` or `base/<name> 2` and removes an empty new folder
/// if a later check fails.
pub fn create_project_folder(
    base: &Path,
    raw_name: &str,
) -> Result<(String, PathBuf), ProjectPathError> {
    fs::create_dir_all(base).map_err(|_| ProjectPathError::CreateFailed)?;
    let resolved_base = resolved_directory(base).ok_or(ProjectPathError::BaseUnavailable)?;
    let normalized = normalized_folder_name(raw_name)?;
    let mut candidate_name = normalized.clone();
    let mut candidate = candidate_path(&candidate_name, &resolved_base)?;
    let mut suffix = 2_u32;
    let mut attempts = 0_u32;
    while candidate.exists() {
        attempts += 1;
        if attempts >= MAX_CONFLICT_ATTEMPTS {
            return Err(ProjectPathError::TooManyConflicts);
        }
        candidate_name = format!("{normalized} {suffix}");
        suffix += 1;
        candidate = candidate_path(&candidate_name, &resolved_base)?;
    }
    fs::create_dir(&candidate).map_err(|_| ProjectPathError::CreateFailed)?;
    let resolved_candidate = match fs::canonicalize(&candidate) {
        Ok(path) => path,
        Err(_) => {
            remove_newly_created_project_folder(&candidate);
            return Err(ProjectPathError::CreateFailed);
        }
    };
    if !is_strict_descendant(&resolved_candidate, &resolved_base) {
        remove_newly_created_project_folder(&candidate);
        return Err(ProjectPathError::OutsideBase);
    }
    Ok((candidate_name, candidate))
}

/// Validates an existing folder for adoption as a project: it must be a
/// readable, writable directory that is not a symlink. Returns the display
/// name (last path component) and the canonicalized path, NFC-normalized like
/// the macOS reference.
pub fn adopt_project_folder(path: &Path) -> Result<(String, PathBuf), ProjectPathError> {
    if is_symbolic_link(path) {
        return Err(ProjectPathError::FolderUnavailable);
    }
    let meta = fs::metadata(path).map_err(|_| ProjectPathError::FolderUnavailable)?;
    if !meta.is_dir() {
        return Err(ProjectPathError::FolderUnavailable);
    }
    if fs::read_dir(path).is_err() {
        return Err(ProjectPathError::FolderUnavailable);
    }
    let probe = path.join(format!(".paintade-write-test-{}", std::process::id()));
    let writable = fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .open(&probe)
        .is_ok();
    let _ = fs::remove_file(&probe);
    if !writable {
        return Err(ProjectPathError::FolderUnavailable);
    }
    let resolved = fs::canonicalize(path).map_err(|_| ProjectPathError::FolderUnavailable)?;
    let normalized_path: String = resolved.to_string_lossy().nfc().collect();
    let resolved = PathBuf::from(normalized_path);
    let name = resolved
        .file_name()
        .map(|part| part.to_string_lossy().nfc().collect::<String>())
        .filter(|part| !part.is_empty())
        .ok_or(ProjectPathError::FolderUnavailable)?;
    Ok((name, resolved))
}

pub fn remove_newly_created_project_folder(path: &Path) {
    if is_symbolic_link(path) {
        return;
    }
    let Ok(meta) = fs::metadata(path) else {
        return;
    };
    if !meta.is_dir() {
        return;
    }
    let Ok(mut entries) = fs::read_dir(path) else {
        return;
    };
    if entries.next().is_some() {
        return;
    }
    let _ = fs::remove_dir(path);
}

impl From<io::Error> for ProjectPathError {
    fn from(_: io::Error) -> Self {
        Self::CreateFailed
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use tempfile::TempDir;

    #[test]
    fn rejects_unsafe_names() {
        assert_eq!(normalized_folder_name(""), Err(ProjectPathError::EmptyName));
        for name in [
            ".",
            "..",
            "/tmp/x",
            "folder/name",
            r"folder\name",
            "bad\u{0}",
        ] {
            assert_eq!(
                normalized_folder_name(name),
                Err(ProjectPathError::InvalidName),
                "{name}"
            );
        }
        assert_eq!(
            normalized_folder_name("PaintADE Demo").unwrap(),
            "PaintADE Demo"
        );
        assert_eq!(normalized_folder_name("foo:bar").unwrap(), "foo-bar");
    }

    #[test]
    fn candidate_rejects_symlink_boundaries() {
        let tmp = TempDir::new().unwrap();
        let base = tmp.path().join("projects");
        fs::create_dir_all(&base).unwrap();
        assert!(candidate_path("PaintADE Demo", &base).is_ok());

        let outside = tmp.path().join("outside");
        fs::create_dir_all(&outside).unwrap();
        #[cfg(unix)]
        {
            let linked = base.join("linked");
            std::os::unix::fs::symlink(&outside, &linked).unwrap();
            assert_eq!(
                candidate_path("linked", &base),
                Err(ProjectPathError::OutsideBase)
            );
            let linked_base = tmp.path().join("linked-base");
            std::os::unix::fs::symlink(&base, &linked_base).unwrap();
            assert_eq!(
                candidate_path("safe", &linked_base),
                Err(ProjectPathError::BaseUnavailable)
            );
        }
    }

    #[test]
    fn conflict_suffix_uses_name_2() {
        let tmp = TempDir::new().unwrap();
        let base = tmp.path().join("projects");
        fs::create_dir_all(&base).unwrap();
        let (first, path1) = create_project_folder(&base, "Demo").unwrap();
        assert_eq!(first, "Demo");
        assert!(path1.exists());
        let (second, path2) = create_project_folder(&base, "Demo").unwrap();
        assert_eq!(second, "Demo 2");
        assert!(path2.exists());
        assert_ne!(path1, path2);
    }

    #[test]
    fn adopt_accepts_readable_writable_dir() {
        let tmp = TempDir::new().unwrap();
        let folder = tmp.path().join("My Project");
        fs::create_dir(&folder).unwrap();
        let (name, resolved) = adopt_project_folder(&folder).unwrap();
        assert_eq!(name, "My Project");
        assert!(resolved.is_absolute());
        assert!(resolved.exists());
    }

    #[test]
    fn adopt_rejects_missing_file_and_symlink() {
        let tmp = TempDir::new().unwrap();
        let folder = tmp.path().join("real");
        fs::create_dir(&folder).unwrap();
        let file = tmp.path().join("file.txt");
        fs::write(&file, "x").unwrap();
        assert_eq!(
            adopt_project_folder(&tmp.path().join("missing")),
            Err(ProjectPathError::FolderUnavailable)
        );
        assert_eq!(
            adopt_project_folder(&file),
            Err(ProjectPathError::FolderUnavailable)
        );
        #[cfg(unix)]
        {
            let linked = tmp.path().join("linked");
            std::os::unix::fs::symlink(&folder, &linked).unwrap();
            assert_eq!(
                adopt_project_folder(&linked),
                Err(ProjectPathError::FolderUnavailable)
            );
        }
    }
}
