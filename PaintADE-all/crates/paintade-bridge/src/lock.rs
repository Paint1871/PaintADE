//! Exclusive, non-blocking instance lock. Held for process lifetime.

use std::path::{Path, PathBuf};

#[cfg(windows)]
use crate::fsutil;

#[derive(Debug)]
pub struct InstanceLock {
    path: PathBuf,
    #[cfg(unix)]
    fd: i32,
    #[cfg(unix)]
    identity: (u64, u64),
    #[cfg(windows)]
    handle: isize,
}

/// Cheap, cloneable check that `instance.lock` is still the file this
/// process locked. `flock` protects an inode, not a path: if the path was
/// unlinked and recreated, a second instance can lock the new inode and the
/// first must stop touching shared state.
#[derive(Debug, Clone)]
pub struct LockProbe {
    #[cfg(unix)]
    path: PathBuf,
    #[cfg(unix)]
    identity: (u64, u64),
}

impl LockProbe {
    pub fn is_current(&self) -> bool {
        #[cfg(unix)]
        {
            use std::os::unix::fs::MetadataExt;
            std::fs::symlink_metadata(&self.path)
                .map(|meta| meta.is_file() && (meta.dev(), meta.ino()) == self.identity)
                .unwrap_or(false)
        }
        #[cfg(not(unix))]
        {
            true
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum LockError {
    Busy,
    Io,
}

impl InstanceLock {
    pub fn acquire(path: impl AsRef<Path>) -> Result<Self, LockError> {
        let path = path.as_ref().to_path_buf();
        #[cfg(unix)]
        {
            let (fd, identity) = unix_acquire(&path)?;
            Ok(Self { path, fd, identity })
        }
        #[cfg(windows)]
        {
            let handle = fsutil::windows_lock_file(&path)?;
            Ok(Self { path, handle })
        }
        #[cfg(not(any(unix, windows)))]
        {
            let _ = path;
            Err(LockError::Io)
        }
    }

    pub fn path(&self) -> &Path {
        &self.path
    }

    pub fn probe(&self) -> LockProbe {
        LockProbe {
            #[cfg(unix)]
            path: self.path.clone(),
            #[cfg(unix)]
            identity: self.identity,
        }
    }
}

impl Drop for InstanceLock {
    fn drop(&mut self) {
        #[cfg(unix)]
        if self.fd >= 0 {
            unsafe {
                libc::flock(self.fd, libc::LOCK_UN);
                libc::close(self.fd);
            }
            self.fd = -1;
        }
        #[cfg(windows)]
        {
            fsutil::windows_unlock_file(self.handle);
            self.handle = 0;
        }
    }
}

#[cfg(unix)]
fn unix_acquire(path: &Path) -> Result<(i32, (u64, u64)), LockError> {
    use std::ffi::CString;
    use std::os::unix::ffi::OsStrExt;

    let c_path = CString::new(path.as_os_str().as_bytes()).map_err(|_| LockError::Io)?;
    unsafe {
        let fd = libc::open(
            c_path.as_ptr(),
            libc::O_RDWR | libc::O_CREAT | libc::O_NOFOLLOW,
            0o600,
        );
        if fd < 0 {
            return Err(LockError::Io);
        }
        if libc::fchmod(fd, 0o600) != 0 {
            libc::close(fd);
            return Err(LockError::Io);
        }
        let mut info = std::mem::zeroed::<libc::stat>();
        if libc::fstat(fd, &mut info) != 0
            || (info.st_mode & libc::S_IFMT) != libc::S_IFREG
            || (info.st_mode & 0o7777) != 0o600
        {
            libc::close(fd);
            return Err(LockError::Io);
        }
        if libc::flock(fd, libc::LOCK_EX | libc::LOCK_NB) != 0 {
            libc::close(fd);
            return Err(LockError::Busy);
        }
        Ok((fd, (info.st_dev as u64, info.st_ino as u64)))
    }
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;

    #[test]
    fn probe_detects_replaced_lock_file() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("instance.lock");
        let lock = InstanceLock::acquire(&path).unwrap();
        let probe = lock.probe();
        assert!(probe.is_current());
        std::fs::remove_file(&path).unwrap();
        assert!(!probe.is_current());
        let second = InstanceLock::acquire(&path).unwrap();
        assert!(!probe.is_current());
        assert!(second.probe().is_current());
    }
}
