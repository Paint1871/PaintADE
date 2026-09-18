//! Windows owner-only ACL, reparse refusal, and LockFileEx.

#![cfg(windows)]

use std::fs;
use std::os::windows::ffi::OsStrExt;
use std::path::Path;
use std::ptr;

use windows_sys::Win32::Foundation::{
    CloseHandle, BOOL, GENERIC_ALL, GENERIC_READ, GENERIC_WRITE, HANDLE, INVALID_HANDLE_VALUE,
};
use windows_sys::Win32::Security::{
    AddAccessAllowedAceEx, EqualSid, GetAce, GetFileSecurityW, GetLengthSid,
    GetSecurityDescriptorDacl, GetTokenInformation, InitializeAcl, InitializeSecurityDescriptor,
    SetFileSecurityW, SetSecurityDescriptorDacl, SetSecurityDescriptorOwner, TokenUser,
    ACCESS_ALLOWED_ACE, ACE_HEADER, ACL, ACL_REVISION, CONTAINER_INHERIT_ACE,
    DACL_SECURITY_INFORMATION, OBJECT_INHERIT_ACE, OWNER_SECURITY_INFORMATION,
    PROTECTED_DACL_SECURITY_INFORMATION, PSID, SECURITY_DESCRIPTOR, TOKEN_QUERY, TOKEN_USER,
};
use windows_sys::Win32::Storage::FileSystem::{
    CreateFileW, GetFileAttributesW, GetFileInformationByHandle, GetFileSizeEx, LockFileEx,
    ReadFile, UnlockFileEx, WriteFile, BY_HANDLE_FILE_INFORMATION, CREATE_ALWAYS, FILE_APPEND_DATA,
    FILE_ATTRIBUTE_NORMAL, FILE_ATTRIBUTE_REPARSE_POINT, FILE_FLAG_OPEN_REPARSE_POINT,
    FILE_SHARE_DELETE, FILE_SHARE_READ, FILE_SHARE_WRITE, INVALID_FILE_ATTRIBUTES,
    LOCKFILE_EXCLUSIVE_LOCK, LOCKFILE_FAIL_IMMEDIATELY, OPEN_ALWAYS, OPEN_EXISTING,
};
use windows_sys::Win32::System::Threading::{GetCurrentProcess, OpenProcessToken};
use windows_sys::Win32::System::IO::OVERLAPPED;

use crate::lock::LockError;

const SD_REVISION: u32 = 1;

pub fn is_reparse_point(path: &Path) -> bool {
    let wide = wide_path(path);
    unsafe {
        let attrs = GetFileAttributesW(wide.as_ptr());
        attrs != INVALID_FILE_ATTRIBUTES && (attrs & FILE_ATTRIBUTE_REPARSE_POINT) != 0
    }
}

pub fn restrict_path(path: &Path, directory: bool) -> bool {
    if is_reparse_point(path) {
        return false;
    }
    let Some(sid) = current_user_sid() else {
        return false;
    };
    apply_owner_acl(path, &sid, directory) && verify_owner_only(path, sid.as_ptr() as PSID)
}

pub fn lock_file(path: &Path) -> Result<isize, LockError> {
    let wide = wide_path(path);
    unsafe {
        let handle = CreateFileW(
            wide.as_ptr(),
            GENERIC_READ | GENERIC_WRITE,
            FILE_SHARE_READ | FILE_SHARE_WRITE,
            ptr::null(),
            OPEN_ALWAYS,
            FILE_ATTRIBUTE_NORMAL | FILE_FLAG_OPEN_REPARSE_POINT,
            ptr::null_mut(),
        );
        if handle.is_null() || handle == INVALID_HANDLE_VALUE {
            return Err(LockError::Io);
        }
        if handle_is_reparse(handle) {
            CloseHandle(handle);
            return Err(LockError::Io);
        }
        let _ = restrict_path(path, false);
        let mut overlapped: OVERLAPPED = std::mem::zeroed();
        let ok = LockFileEx(
            handle,
            LOCKFILE_EXCLUSIVE_LOCK | LOCKFILE_FAIL_IMMEDIATELY,
            0,
            1,
            0,
            &mut overlapped,
        );
        if ok == 0 {
            CloseHandle(handle);
            return Err(LockError::Busy);
        }
        Ok(handle as isize)
    }
}

pub fn unlock_file(handle: isize) {
    if handle == 0 || handle == -1 {
        return;
    }
    unsafe {
        let native = handle as HANDLE;
        let mut overlapped: OVERLAPPED = std::mem::zeroed();
        UnlockFileEx(native, 0, 1, 0, &mut overlapped);
        CloseHandle(native);
    }
}

pub fn read_restricted(
    path: &Path,
    maximum_bytes: usize,
    unlink_after_open: bool,
) -> Option<Vec<u8>> {
    if is_reparse_point(path) {
        return None;
    }
    let wide = wide_path(path);
    unsafe {
        // Consuming a request unlinks the pathname while the descriptor stays
        // open — Windows needs FILE_SHARE_DELETE for that to succeed; without
        // it `remove_file` loses to a sharing violation and the next sweep
        // would redispatch the same request.
        let share = if unlink_after_open {
            FILE_SHARE_READ | FILE_SHARE_DELETE
        } else {
            FILE_SHARE_READ
        };
        let handle = CreateFileW(
            wide.as_ptr(),
            GENERIC_READ,
            share,
            ptr::null(),
            OPEN_EXISTING,
            FILE_ATTRIBUTE_NORMAL | FILE_FLAG_OPEN_REPARSE_POINT,
            ptr::null_mut(),
        );
        if handle.is_null() || handle == INVALID_HANDLE_VALUE {
            return None;
        }
        if handle_is_reparse(handle) {
            CloseHandle(handle);
            return None;
        }
        // Fail closed like the Unix unlink: a request that cannot be
        // consumed must never be dispatched.
        if unlink_after_open && fs::remove_file(path).is_err() {
            CloseHandle(handle);
            return None;
        }
        let mut size: i64 = 0;
        if GetFileSizeEx(handle, &mut size) == 0 || size < 0 || size as u64 > maximum_bytes as u64 {
            CloseHandle(handle);
            return None;
        }
        let mut buf = vec![0u8; size as usize];
        let mut read = 0u32;
        let ok = if buf.is_empty() {
            1
        } else {
            ReadFile(
                handle,
                buf.as_mut_ptr() as *mut _,
                buf.len() as u32,
                &mut read,
                ptr::null_mut(),
            )
        };
        CloseHandle(handle);
        if ok == 0 || (read as usize) > maximum_bytes {
            None
        } else {
            buf.truncate(read as usize);
            Some(buf)
        }
    }
}

/// Append-only restricted write for the audit log. FILE_APPEND_DATA makes
/// every write land at EOF; the path is never unlinked on failure because it
/// is the live log, not a consumable request artifact.
pub fn append_restricted(data: &[u8], path: &Path) -> bool {
    if path.exists() && is_reparse_point(path) {
        return false;
    }
    let wide = wide_path(path);
    unsafe {
        let handle = CreateFileW(
            wide.as_ptr(),
            FILE_APPEND_DATA,
            FILE_SHARE_READ,
            ptr::null(),
            OPEN_ALWAYS,
            FILE_ATTRIBUTE_NORMAL | FILE_FLAG_OPEN_REPARSE_POINT,
            ptr::null_mut(),
        );
        if handle.is_null() || handle == INVALID_HANDLE_VALUE {
            return false;
        }
        if handle_is_reparse(handle) {
            CloseHandle(handle);
            return false;
        }
        let mut written = 0u32;
        let ok = WriteFile(
            handle,
            data.as_ptr(),
            data.len() as u32,
            &mut written,
            ptr::null_mut(),
        );
        CloseHandle(handle);
        if ok == 0 || written as usize != data.len() {
            return false;
        }
    }
    restrict_path(path, false)
}

pub fn write_restricted(data: &[u8], path: &Path) -> bool {
    if path.exists() && is_reparse_point(path) {
        return false;
    }
    let wide = wide_path(path);
    unsafe {
        let handle = CreateFileW(
            wide.as_ptr(),
            GENERIC_WRITE,
            FILE_SHARE_READ,
            ptr::null(),
            CREATE_ALWAYS,
            FILE_ATTRIBUTE_NORMAL | FILE_FLAG_OPEN_REPARSE_POINT,
            ptr::null_mut(),
        );
        if handle.is_null() || handle == INVALID_HANDLE_VALUE {
            return false;
        }
        if handle_is_reparse(handle) {
            CloseHandle(handle);
            let _ = fs::remove_file(path);
            return false;
        }
        let mut written = 0u32;
        let ok = WriteFile(
            handle,
            data.as_ptr(),
            data.len() as u32,
            &mut written,
            ptr::null_mut(),
        );
        CloseHandle(handle);
        if ok == 0 || written as usize != data.len() {
            let _ = fs::remove_file(path);
            return false;
        }
    }
    restrict_path(path, false)
}

fn wide_path(path: &Path) -> Vec<u16> {
    path.as_os_str()
        .encode_wide()
        .chain(std::iter::once(0))
        .collect()
}

fn handle_is_reparse(handle: HANDLE) -> bool {
    unsafe {
        let mut info = std::mem::zeroed::<BY_HANDLE_FILE_INFORMATION>();
        if GetFileInformationByHandle(handle, &mut info) == 0 {
            return true;
        }
        (info.dwFileAttributes & FILE_ATTRIBUTE_REPARSE_POINT) != 0
    }
}

struct SidBuf {
    bytes: Vec<u8>,
}

impl SidBuf {
    fn as_ptr(&self) -> PSID {
        self.bytes.as_ptr() as PSID
    }
}

fn current_user_sid() -> Option<SidBuf> {
    unsafe {
        let mut token: HANDLE = ptr::null_mut();
        if OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, &mut token) == 0 {
            return None;
        }
        let mut needed = 0u32;
        GetTokenInformation(token, TokenUser, ptr::null_mut(), 0, &mut needed);
        if needed == 0 {
            CloseHandle(token);
            return None;
        }
        let mut buf = vec![0u8; needed as usize];
        let ok = GetTokenInformation(
            token,
            TokenUser,
            buf.as_mut_ptr() as *mut _,
            needed,
            &mut needed,
        );
        CloseHandle(token);
        if ok == 0 {
            return None;
        }
        let user = &*(buf.as_ptr() as *const TOKEN_USER);
        let sid = user.User.Sid;
        let len = GetLengthSid(sid) as usize;
        let mut bytes = vec![0u8; len];
        ptr::copy_nonoverlapping(sid as *const u8, bytes.as_mut_ptr(), len);
        Some(SidBuf { bytes })
    }
}

fn apply_owner_acl(path: &Path, sid: &SidBuf, directory: bool) -> bool {
    let inherit = if directory {
        CONTAINER_INHERIT_ACE | OBJECT_INHERIT_ACE
    } else {
        0
    };
    unsafe {
        let sid_len = GetLengthSid(sid.as_ptr());
        let acl_size = std::mem::size_of::<ACL>() as u32 + 32 + sid_len;
        let mut acl_buf = vec![0u8; acl_size as usize];
        let acl = acl_buf.as_mut_ptr() as *mut ACL;
        if InitializeAcl(acl, acl_size, ACL_REVISION) == 0 {
            return false;
        }
        if AddAccessAllowedAceEx(acl, ACL_REVISION, inherit, GENERIC_ALL, sid.as_ptr()) == 0 {
            return false;
        }
        let mut sd = vec![0u8; std::mem::size_of::<SECURITY_DESCRIPTOR>()];
        if InitializeSecurityDescriptor(sd.as_mut_ptr() as *mut _, SD_REVISION) == 0 {
            return false;
        }
        if SetSecurityDescriptorOwner(sd.as_mut_ptr() as *mut _, sid.as_ptr(), 0) == 0 {
            return false;
        }
        if SetSecurityDescriptorDacl(sd.as_mut_ptr() as *mut _, 1, acl, 0) == 0 {
            return false;
        }
        let wide = wide_path(path);
        // PROTECTED_DACL_SECURITY_INFORMATION marks the object's DACL as
        // protected so inherited parent ACEs (e.g. SYSTEM/Administrators from
        // %APPDATA%) are NOT merged back in — without it `verify_owner_only`
        // would reject the still-inherited entries on every stock install.
        SetFileSecurityW(
            wide.as_ptr(),
            OWNER_SECURITY_INFORMATION
                | DACL_SECURITY_INFORMATION
                | PROTECTED_DACL_SECURITY_INFORMATION,
            sd.as_mut_ptr() as *mut _,
        ) != 0
    }
}

fn verify_owner_only(path: &Path, owner_sid: PSID) -> bool {
    let wide = wide_path(path);
    unsafe {
        let mut needed = 0u32;
        GetFileSecurityW(
            wide.as_ptr(),
            OWNER_SECURITY_INFORMATION | DACL_SECURITY_INFORMATION,
            ptr::null_mut(),
            0,
            &mut needed,
        );
        if needed == 0 {
            return false;
        }
        let mut sd = vec![0u8; needed as usize];
        if GetFileSecurityW(
            wide.as_ptr(),
            OWNER_SECURITY_INFORMATION | DACL_SECURITY_INFORMATION,
            sd.as_mut_ptr() as *mut _,
            needed,
            &mut needed,
        ) == 0
        {
            return false;
        }
        let mut present: BOOL = 0;
        let mut defaulted: BOOL = 0;
        let mut dacl: *mut ACL = ptr::null_mut();
        if GetSecurityDescriptorDacl(
            sd.as_mut_ptr() as *mut _,
            &mut present,
            &mut dacl,
            &mut defaulted,
        ) == 0
            || present == 0
            || dacl.is_null()
        {
            return false;
        }
        let ace_count = (*dacl).AceCount;
        if ace_count == 0 {
            return false;
        }
        for index in 0..ace_count {
            let mut ace: *mut core::ffi::c_void = ptr::null_mut();
            if GetAce(dacl, u32::from(index), &mut ace) == 0 || ace.is_null() {
                return false;
            }
            let header = ace as *const ACE_HEADER;
            if (*header).AceType != 0 {
                return false;
            }
            let allowed = ace as *const ACCESS_ALLOWED_ACE;
            let sid = std::ptr::addr_of!((*allowed).SidStart) as PSID;
            if EqualSid(sid, owner_sid) == 0 {
                return false;
            }
        }
        true
    }
}
