//! PAM module for face approval of sudo, written in Rust.
//! Loaded by sudo via /etc/pam.d/sudo_local. It never opens the camera: it asks the
//! menu bar app on /tmp/smcnvidia-faceauth-<uid>.sock. Any failure returns
//! PAM_AUTHINFO_UNAVAIL so sudo falls through to the password prompt.

use std::ffi::{c_char, c_int, c_void};
use std::io::{Read, Write};
use std::os::unix::fs::{FileTypeExt, MetadataExt, PermissionsExt};
use std::os::unix::net::UnixStream;
use std::time::Duration;

const PAM_SUCCESS: c_int = 0;
const PAM_AUTHINFO_UNAVAIL: c_int = 9;

extern "C" {
    fn getuid() -> u32;
    fn pam_get_user(pamh: *mut c_void, user: *mut *const c_char, prompt: *const c_char) -> c_int;
}

fn ask_app(uid: u32) -> bool {
    let path = format!("/tmp/smcnvidia-faceauth-{uid}.sock");
    let meta = match std::fs::symlink_metadata(&path) { Ok(m) => m, Err(_) => return false };
    if !meta.file_type().is_socket() { return false; }
    if meta.uid() != uid { return false; }
    if meta.permissions().mode() & 0o077 != 0 { return false; }
    let mut stream = match UnixStream::connect(&path) { Ok(s) => s, Err(_) => return false };
    let _ = stream.set_read_timeout(Some(Duration::from_secs(8)));
    let _ = stream.set_write_timeout(Some(Duration::from_secs(8)));
    if stream.write_all(format!("AUTH {uid}\n").as_bytes()).is_err() { return false; }
    let mut buf = [0u8; 16];
    let count = match stream.read(&mut buf) { Ok(n) if n > 0 => n, _ => return false };
    buf[..count].starts_with(b"OK")
}

#[no_mangle]
pub unsafe extern "C" fn pam_sm_authenticate(
    pamh: *mut c_void,
    flags: c_int,
    argc: c_int,
    argv: *const *const c_char,
) -> c_int {
    let _ = (flags, argc, argv);
    /* For sudo the real uid is the invoking user; the app runs in that user's session. */
    let uid = getuid();
    if uid == 0 { return PAM_AUTHINFO_UNAVAIL; }
    /* Make sure PAM can still report a username to the modules that follow. */
    if !pamh.is_null() {
        let mut user: *const c_char = std::ptr::null();
        if pam_get_user(pamh, &mut user, std::ptr::null()) != PAM_SUCCESS {
            return PAM_AUTHINFO_UNAVAIL;
        }
    }
    if ask_app(uid) { PAM_SUCCESS } else { PAM_AUTHINFO_UNAVAIL }
}

#[no_mangle]
pub unsafe extern "C" fn pam_sm_setcred(
    _pamh: *mut c_void,
    _flags: c_int,
    _argc: c_int,
    _argv: *const *const c_char,
) -> c_int {
    PAM_SUCCESS
}
