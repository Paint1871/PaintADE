//! Owner-only bridge files. Unix 0700/0600 + O_NOFOLLOW; Windows owner ACL.

use std::fs;
#[cfg(unix)]
use std::io::{Read, Write};
use std::path::Path;

pub const DIRECTORY_MODE: u32 = 0o700;
pub const FILE_MODE: u32 = 0o600;

pub fn is_symlink(path: &Path) -> bool {
    fs::symlink_metadata(path)
        .map(|meta| meta.file_type().is_symlink())
        .unwrap_or(false)
}

pub fn is_non_symlink_directory(path: &Path) -> bool {
    if is_symlink(path) {
        return false;
    }
    fs::metadata(path)
        .map(|meta| meta.is_dir())
        .unwrap_or(false)
}

/// Create/restrict a directory. Returns false on mode/ACL enforcement failure.
/// Symlinks and reparse points are refused.
pub fn ensure_restricted_directory(path: &Path) -> bool {
    if is_symlink(path) {
        return false;
    }
    #[cfg(windows)]
    if is_reparse_point(path) {
        return false;
    }
    if fs::create_dir_all(path).is_err() {
        return false;
    }
    if !is_non_symlink_directory(path) {
        return false;
    }
    apply_directory_permissions(path)
}

fn apply_directory_permissions(path: &Path) -> bool {
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        if fs::set_permissions(path, fs::Permissions::from_mode(DIRECTORY_MODE)).is_err() {
            return false;
        }
        match fs::metadata(path) {
            Ok(meta) => meta.permissions().mode() & 0o7777 == DIRECTORY_MODE,
            Err(_) => false,
        }
    }
    #[cfg(windows)]
    {
        crate::winacl::restrict_path(path, true)
    }
    #[cfg(not(any(unix, windows)))]
    {
        let _ = path;
        true
    }
}

/// Open no-follow, optionally unlink the pathname, then read the descriptor.
pub fn read_restricted(
    path: &Path,
    maximum_bytes: usize,
    unlink_after_open: bool,
) -> Option<Vec<u8>> {
    #[cfg(unix)]
    {
        unix_read_restricted(path, maximum_bytes, unlink_after_open)
    }
    #[cfg(windows)]
    {
        crate::winacl::read_restricted(path, maximum_bytes, unlink_after_open)
    }
    #[cfg(not(any(unix, windows)))]
    {
        let _ = (path, maximum_bytes, unlink_after_open);
        None
    }
}

pub fn write_restricted(data: &[u8], path: &Path) -> bool {
    #[cfg(unix)]
    {
        unix_write_restricted(data, path)
    }
    #[cfg(windows)]
    {
        crate::winacl::write_restricted(data, path)
    }
    #[cfg(not(any(unix, windows)))]
    {
        let _ = (data, path);
        false
    }
}

/// Append-only restricted write for the audit log. Unlike `write_restricted`
/// a failed append never unlinks the path — it is the live log.
pub fn append_restricted(data: &[u8], path: &Path) -> bool {
    #[cfg(unix)]
    {
        unix_append_restricted(data, path)
    }
    #[cfg(windows)]
    {
        crate::winacl::append_restricted(data, path)
    }
    #[cfg(not(any(unix, windows)))]
    {
        let _ = (data, path);
        false
    }
}

/// Re-assert owner-only permissions on an existing file (audit archives
/// created by rename inherit the live file's mode, but the call stays cheap
/// and keeps the invariant explicit on every platform).
pub fn restrict_existing_file(path: &Path) -> bool {
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        if is_symlink(path) {
            return false;
        }
        if fs::set_permissions(path, fs::Permissions::from_mode(FILE_MODE)).is_err() {
            return false;
        }
        match fs::metadata(path) {
            Ok(meta) => meta.is_file() && meta.permissions().mode() & 0o7777 == FILE_MODE,
            Err(_) => false,
        }
    }
    #[cfg(windows)]
    {
        crate::winacl::restrict_path(path, false)
    }
    #[cfg(not(any(unix, windows)))]
    {
        let _ = path;
        true
    }
}

pub fn atomic_write_restricted(data: &[u8], destination: &Path) -> bool {
    let file_name = destination
        .file_name()
        .and_then(|name| name.to_str())
        .unwrap_or("artifact");
    let tmp_name = format!(
        "{}.tmp-{}-{}",
        file_name,
        std::process::id(),
        uuid::Uuid::new_v4()
    );
    let temporary = destination.with_file_name(tmp_name);
    if !write_restricted(data, &temporary) {
        let _ = fs::remove_file(&temporary);
        return false;
    }
    match fs::rename(&temporary, destination) {
        Ok(()) => true,
        Err(_) => {
            let _ = fs::remove_file(&temporary);
            false
        }
    }
}

pub fn clear_directory(path: &Path) {
    if is_symlink(path) {
        return;
    }
    let Ok(entries) = fs::read_dir(path) else {
        return;
    };
    for entry in entries.flatten() {
        let child = entry.path();
        if child.is_dir() {
            let _ = fs::remove_dir_all(&child);
        } else {
            let _ = fs::remove_file(&child);
        }
    }
}

#[cfg(windows)]
pub(crate) fn windows_lock_file(path: &Path) -> Result<isize, crate::lock::LockError> {
    crate::winacl::lock_file(path)
}

#[cfg(windows)]
pub(crate) fn windows_unlock_file(handle: isize) {
    crate::winacl::unlock_file(handle);
}

#[cfg(windows)]
fn is_reparse_point(path: &Path) -> bool {
    crate::winacl::is_reparse_point(path)
}

#[cfg(unix)]
fn unix_read_restricted(
    path: &Path,
    maximum_bytes: usize,
    unlink_after_open: bool,
) -> Option<Vec<u8>> {
    use std::ffi::CString;
    use std::fs::File;
    use std::os::unix::ffi::OsStrExt;
    use std::os::unix::io::FromRawFd;

    let c_path = CString::new(path.as_os_str().as_bytes()).ok()?;
    unsafe {
        // O_NONBLOCK: without it a FIFO at `path` parks this open until a
        // writer appears — the fstat below would never get the chance to
        // reject it. On a regular file the flag is inert.
        let fd = libc::open(
            c_path.as_ptr(),
            libc::O_RDONLY | libc::O_NOFOLLOW | libc::O_NONBLOCK,
        );
        if fd < 0 {
            return None;
        }
        if unlink_after_open && libc::unlink(c_path.as_ptr()) != 0 {
            libc::close(fd);
            return None;
        }
        let mut info = std::mem::zeroed::<libc::stat>();
        if libc::fstat(fd, &mut info) != 0
            || (info.st_mode & libc::S_IFMT) != libc::S_IFREG
            || info.st_size < 0
            || (info.st_size as u64) > maximum_bytes as u64
        {
            libc::close(fd);
            return None;
        }
        let mut file = File::from_raw_fd(fd);
        let mut buf = Vec::new();
        match Read::take(Read::by_ref(&mut file), (maximum_bytes as u64) + 1).read_to_end(&mut buf)
        {
            Ok(_) if buf.len() <= maximum_bytes => Some(buf),
            _ => None,
        }
    }
}

/// O_APPEND|O_NOFOLLOW append with descriptor-side fchmod+fstat verification
/// (AuditRecorder.appendRestricted parity). A failed write keeps the file.
#[cfg(unix)]
fn unix_append_restricted(data: &[u8], path: &Path) -> bool {
    use std::ffi::CString;
    use std::fs::File;
    use std::os::unix::ffi::OsStrExt;
    use std::os::unix::io::FromRawFd;

    let Ok(c_path) = CString::new(path.as_os_str().as_bytes()) else {
        return false;
    };
    unsafe {
        let fd = libc::open(
            c_path.as_ptr(),
            libc::O_WRONLY | libc::O_CREAT | libc::O_APPEND | libc::O_NOFOLLOW | libc::O_NONBLOCK,
            FILE_MODE as libc::c_uint,
        );
        if fd < 0 {
            return false;
        }
        if libc::fchmod(fd, FILE_MODE as libc::mode_t) != 0 {
            libc::close(fd);
            return false;
        }
        let mut info = std::mem::zeroed::<libc::stat>();
        if libc::fstat(fd, &mut info) != 0
            || (info.st_mode & libc::S_IFMT) != libc::S_IFREG
            || (info.st_mode & 0o7777) != FILE_MODE as libc::mode_t
        {
            libc::close(fd);
            return false;
        }
        let mut file = File::from_raw_fd(fd);
        file.write_all(data).is_ok()
    }
}

#[cfg(unix)]
fn unix_write_restricted(data: &[u8], path: &Path) -> bool {
    use std::ffi::CString;
    use std::fs::File;
    use std::os::unix::ffi::OsStrExt;
    use std::os::unix::io::FromRawFd;

    let Ok(c_path) = CString::new(path.as_os_str().as_bytes()) else {
        return false;
    };
    unsafe {
        // O_NONBLOCK: a FIFO with no reader would park an O_WRONLY open
        // until one appears — long enough to stall the request sweep.
        let fd = libc::open(
            c_path.as_ptr(),
            libc::O_WRONLY | libc::O_CREAT | libc::O_TRUNC | libc::O_NOFOLLOW | libc::O_NONBLOCK,
            FILE_MODE as libc::c_uint,
        );
        if fd < 0 {
            return false;
        }
        if libc::fchmod(fd, FILE_MODE as libc::mode_t) != 0 {
            libc::close(fd);
            let _ = fs::remove_file(path);
            return false;
        }
        let mut info = std::mem::zeroed::<libc::stat>();
        if libc::fstat(fd, &mut info) != 0
            || (info.st_mode & libc::S_IFMT) != libc::S_IFREG
            || (info.st_mode & 0o7777) != FILE_MODE as libc::mode_t
        {
            libc::close(fd);
            let _ = fs::remove_file(path);
            return false;
        }
        let mut file = File::from_raw_fd(fd);
        if file.write_all(data).is_err() {
            drop(file);
            let _ = fs::remove_file(path);
            return false;
        }
        true
    }
}
