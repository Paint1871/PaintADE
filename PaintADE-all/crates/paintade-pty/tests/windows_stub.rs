//! Windows cfg: `portable-pty` uses ConPTY for the same host contract.

#![cfg(windows)]

use paintade_pty::unix_pty_supported;

#[test]
fn conpty_is_reported_supported() {
    assert!(unix_pty_supported());
}
