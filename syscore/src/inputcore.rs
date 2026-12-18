//! inputcore — non-UI logic behind the smooth-scroll (Mos-style) and input-source / shortcut
//! (LinguaX-style) features. The event taps and the UI live in Swift; the math and the rule matching
//! live here.

use std::ffi::{c_char, c_int, CStr};
use std::sync::{Mutex, OnceLock};

#[repr(C)]
pub struct ScScrollConfig {
    pub enabled: c_int,
    pub reverse_vertical: c_int,
    pub reverse_horizontal: c_int,
    pub min_step: f64,
    pub gain: f64,
    pub duration_ms: f64,
    pub speed: f64,
    pub smoothness: f64,
}

impl Default for ScScrollConfig {
    fn default() -> Self {
        ScScrollConfig {
            enabled: 1,
            reverse_vertical: 0,
            reverse_horizontal: 0,
            min_step: 0.0,
            gain: 1.0,
            duration_ms: 300.0,
            speed: 1.0,
            smoothness: 0.10,
        }
    }
}

#[no_mangle]
pub extern "C" fn sc_scroll_default(out: *mut ScScrollConfig) {
    if out.is_null() { return; }
    unsafe { *out = ScScrollConfig::default(); }
}

fn target_for(cfg: &ScScrollConfig, raw: f64, horizontal: bool) -> f64 {
    if raw == 0.0 || cfg.enabled == 0 { return raw; }
    let mut value = raw;
    if horizontal {
        if cfg.reverse_horizontal != 0 { value = -value; }
    } else if cfg.reverse_vertical != 0 {
        value = -value;
    }
    let gain = if cfg.gain.is_finite() { cfg.gain.clamp(0.1, 10.0) } else { 1.0 };
    value *= gain;
    let _ = cfg.min_step; // min_step is applied by the caller per notch; pixels stay continuous
    value
}

/// Target pixel delta after gain and reverse for one raw event.
#[no_mangle]
pub extern "C" fn sc_scroll_target(cfg: *const ScScrollConfig, raw: f64, horizontal: c_int) -> f64 {
    if cfg.is_null() { return raw; }
    let cfg = unsafe { &*cfg };
    target_for(cfg, raw, horizontal != 0)
}

static PENDING: OnceLock<Mutex<[f64; 2]>> = OnceLock::new();

fn pending() -> &'static Mutex<[f64; 2]> {
    PENDING.get_or_init(|| Mutex::new([0.0, 0.0]))
}

#[no_mangle]
pub extern "C" fn sc_scroll_reset() {
    if let Ok(mut p) = pending().lock() { *p = [0.0, 0.0]; }
}

/// Feed one raw scroll delta and get the pixel delta for this frame (call at ~60 Hz).
#[no_mangle]
pub extern "C" fn sc_scroll_step(cfg: *const ScScrollConfig, raw: f64, horizontal: c_int, dt_ms: f64) -> f64 {
    if cfg.is_null() { return raw; }
    let cfg = unsafe { &*cfg };
    if cfg.enabled == 0 { return raw; }
    let axis = if horizontal != 0 { 1 } else { 0 };
    let Ok(mut p) = pending().lock() else { return 0.0; };
    p[axis] += target_for(cfg, raw, horizontal != 0);
    let total = p[axis];
    if total == 0.0 { return 0.0; }
    let duration = if cfg.duration_ms.is_finite() { cfg.duration_ms.clamp(80.0, 1200.0) } else { 320.0 };
    let speed = if cfg.speed.is_finite() { cfg.speed.clamp(0.5, 3.0) } else { 1.0 };
    let smooth = if cfg.smoothness.is_finite() { cfg.smoothness.clamp(0.0, 1.0) } else { 0.25 };
    let dt = if dt_ms.is_finite() { dt_ms.clamp(1.0, 100.0) } else { 16.0 };
    /* A longer time constant makes the glide feel soft instead of jerky; smoothness lengthens it further. */
    let tau = (duration / speed * (0.22 + 0.55 * smooth)).max(16.0);
    let k = 1.0 - (-dt / tau).exp();
    let mut out = total * k;
    if (total - out).abs() < 0.01 { out = total; p[axis] = 0.0; } else { p[axis] = total - out; }
    out
}

fn field<'a>(line: &'a str, index: usize) -> &'a str {
    line.split('|').nth(index).map(str::trim).unwrap_or("")
}

fn matches_target(pattern: &str, value: &str) -> bool {
    pattern.is_empty() || pattern == "*" || pattern.eq_ignore_ascii_case(value)
}

/// Domain match: exact first, then the parent domain (`mail.google.com` matches `google.com`).
/// Returns 0 for no match, 3 for a parent-domain match and 4 for an exact match.
fn domain_match(pattern: &str, domain: &str) -> u8 {
    let pattern = pattern.trim().trim_start_matches("www.").to_ascii_lowercase();
    let domain = domain.trim().trim_start_matches("www.").to_ascii_lowercase();
    if pattern.is_empty() || pattern == "*" { return 1; }
    if domain.is_empty() { return 0; }
    if domain == pattern { return 4; }
    if domain.ends_with(&format!(".{pattern}")) { return 3; }
    0
}

fn write_out(out: *mut c_char, len: c_int, text: &str) {
    if out.is_null() || len <= 0 { return; }
    let cap = len as usize - 1;
    let bytes = text.as_bytes();
    let n = bytes.len().min(cap);
    unsafe {
        std::ptr::copy_nonoverlapping(bytes.as_ptr(), out as *mut u8, n);
        *out.add(n) = 0;
    }
}

fn match_rule(text: &str, bundle: &str, domain: &str, out_index: usize) -> Option<String> {
    /* LinguaX priority: a website/domain rule beats an app rule, which beats a wildcard.
     * The most specific matching rule wins; on a tie the earlier line wins. */
    let mut best: Option<(u8, String)> = None;
    for line in text.lines() {
        let line = line.trim();
        if line.is_empty() || line.starts_with('#') { continue; }
        let b = field(line, 0);
        let d = field(line, 1);
        if b.is_empty() && d.is_empty() { continue; }
        if !matches_target(b, bundle) { continue; }
        let dscore = domain_match(d, domain);
        if dscore == 0 { continue; }
        let bscore: u8 = if b.is_empty() || b == "*" { 0 } else { 2 };
        let score = dscore * 4 + bscore;
        let value = field(line, out_index);
        if value.is_empty() { continue; }
        match &best {
            Some((current, _)) if *current >= score => {}
            _ => best = Some((score, value.to_string())),
        }
    }
    best.map(|(_, value)| value)
}

/// Rules text: one rule per line, `bundle|domain|source`. Empty or `*` matches anything.
/// Returns 1 and writes the input source id into `out` on a match.
#[no_mangle]
pub extern "C" fn sc_input_rule_match(rules: *const c_char, bundle: *const c_char, domain: *const c_char,
                                      out: *mut c_char, len: c_int) -> c_int {
    if rules.is_null() { return 0; }
    let rules = unsafe { CStr::from_ptr(rules) }.to_string_lossy();
    let bundle = if bundle.is_null() { String::new() } else { unsafe { CStr::from_ptr(bundle) }.to_string_lossy().to_string() };
    let domain = if domain.is_null() { String::new() } else { unsafe { CStr::from_ptr(domain) }.to_string_lossy().to_string() };
    match match_rule(&rules, &bundle, &domain, 2) {
        Some(source) => { write_out(out, len, &source); 1 }
        None => 0,
    }
}

/// Shortcut maps: one per line, `keycode|flags|bundle|domain|action`. The first match wins.
#[no_mangle]
pub extern "C" fn sc_shortcut_match(maps: *const c_char, keycode: i32, flags: u64,
                                    bundle: *const c_char, domain: *const c_char,
                                    out: *mut c_char, len: c_int) -> c_int {
    if maps.is_null() { return 0; }
    let text = unsafe { CStr::from_ptr(maps) }.to_string_lossy();
    let bundle = if bundle.is_null() { String::new() } else { unsafe { CStr::from_ptr(bundle) }.to_string_lossy().to_string() };
    let domain = if domain.is_null() { String::new() } else { unsafe { CStr::from_ptr(domain) }.to_string_lossy().to_string() };
    for line in text.lines() {
        let line = line.trim();
        if line.is_empty() || line.starts_with('#') { continue; }
        let code: i32 = match field(line, 0).parse() { Ok(v) => v, Err(_) => continue };
        let wanted: u64 = match field(line, 1).parse() { Ok(v) => v, Err(_) => continue };
        if code != keycode || wanted != flags { continue; }
        if !matches_target(field(line, 2), &bundle) || !matches_target(field(line, 3), &domain) { continue; }
        let action = field(line, 4);
        if action.is_empty() { continue; }
        write_out(out, len, action);
        return 1;
    }
    0
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::ffi::CString;

    #[test]
    fn scroll_target_applies_reverse_and_gain() {
        let mut cfg = ScScrollConfig::default();
        cfg.gain = 2.0;
        assert_eq!(target_for(&cfg, 10.0, false), 20.0);
        cfg.reverse_vertical = 1;
        assert_eq!(target_for(&cfg, 10.0, false), -20.0);
        assert_eq!(target_for(&cfg, 10.0, true), 20.0);
        cfg.reverse_horizontal = 1;
        assert_eq!(target_for(&cfg, 10.0, true), -20.0);
    }

    #[test]
    fn scroll_steps_converge_to_total() {
        let mut cfg = ScScrollConfig::default();
        cfg.gain = 1.5;
        sc_scroll_reset();
        let mut sum = 0.0;
        let first = sc_scroll_step(&cfg, 20.0, 0, 16.0);
        assert!(first > 0.0 && first < 30.0);
        sum += first;
        for _ in 0..400 {
            let step = sc_scroll_step(&cfg, 0.0, 0, 16.0);
            sum += step;
            if step == 0.0 { break; }
        }
        assert!((sum - 30.0).abs() < 0.01, "sum was {sum}");
    }

    #[test]
    fn input_rule_first_match_wins() {
        let rules = CString::new("com.apple.Terminal||com.apple.keylayout.ABC\n|github.com|com.apple.keylayout.Pinyin\n*|*|com.apple.keylayout.ABC").unwrap();
        let mut out = [0 as c_char; 128];
        let term = CString::new("com.apple.Terminal").unwrap();
        assert_eq!(sc_input_rule_match(rules.as_ptr(), term.as_ptr(), std::ptr::null(), out.as_mut_ptr(), 128), 1);
        assert_eq!(unsafe { CStr::from_ptr(out.as_ptr()) }.to_str().unwrap(), "com.apple.keylayout.ABC");
        let any = CString::new("com.other.App").unwrap();
        let domain = CString::new("github.com").unwrap();
        assert_eq!(sc_input_rule_match(rules.as_ptr(), any.as_ptr(), domain.as_ptr(), out.as_mut_ptr(), 128), 1);
        assert_eq!(unsafe { CStr::from_ptr(out.as_ptr()) }.to_str().unwrap(), "com.apple.keylayout.Pinyin");
    }

    #[test]
    fn domain_rule_beats_app_rule_and_parent_domain_matches() {
        let rules = CString::new("com.apple.Safari||com.apple.keylayout.ABC\ncom.apple.Safari|github.com|com.apple.keylayout.US\n*|google.com|com.apple.keylayout.Pinyin").unwrap();
        let mut out = [0 as c_char; 128];
        let safari = CString::new("com.apple.Safari").unwrap();
        let github = CString::new("github.com").unwrap();
        assert_eq!(sc_input_rule_match(rules.as_ptr(), safari.as_ptr(), github.as_ptr(), out.as_mut_ptr(), 128), 1);
        assert_eq!(unsafe { CStr::from_ptr(out.as_ptr()) }.to_str().unwrap(), "com.apple.keylayout.US");
        let mail = CString::new("mail.google.com").unwrap();
        assert_eq!(sc_input_rule_match(rules.as_ptr(), safari.as_ptr(), mail.as_ptr(), out.as_mut_ptr(), 128), 1);
        assert_eq!(unsafe { CStr::from_ptr(out.as_ptr()) }.to_str().unwrap(), "com.apple.keylayout.Pinyin");
        let other = CString::new("example.org").unwrap();
        assert_eq!(sc_input_rule_match(rules.as_ptr(), safari.as_ptr(), other.as_ptr(), out.as_mut_ptr(), 128), 1);
        assert_eq!(unsafe { CStr::from_ptr(out.as_ptr()) }.to_str().unwrap(), "com.apple.keylayout.ABC");
    }

    #[test]
    fn shortcut_match_checks_key_and_flags() {
        let maps = CString::new("49|1048576|||scroll.toggle\n49|1179648|||scroll.reverse").unwrap();
        let mut out = [0 as c_char; 128];
        assert_eq!(sc_shortcut_match(maps.as_ptr(), 49, 1048576, std::ptr::null(), std::ptr::null(), out.as_mut_ptr(), 128), 1);
        assert_eq!(unsafe { CStr::from_ptr(out.as_ptr()) }.to_str().unwrap(), "scroll.toggle");
        assert_eq!(sc_shortcut_match(maps.as_ptr(), 49, 1179648, std::ptr::null(), std::ptr::null(), out.as_mut_ptr(), 128), 1);
        assert_eq!(unsafe { CStr::from_ptr(out.as_ptr()) }.to_str().unwrap(), "scroll.reverse");
        assert_eq!(sc_shortcut_match(maps.as_ptr(), 48, 1048576, std::ptr::null(), std::ptr::null(), out.as_mut_ptr(), 128), 0);
    }
}
