//! syscore — all non-UI readings of SMCNvidiaGPUStatus, written in Rust.
//!
//! GPU telemetry comes from the `kern.nvgpu*` sysctls (SMCNvidiaGPU.kext), the CPU readout from the
//! IntelHybridCores sysctls, and the rest straight from macOS: Mach host statistics (CPU load, memory),
//! statvfs (disk), getifaddrs (network), IOPowerSources (battery), AppleSMC through IOKit (fans and
//! temperatures) and the IORegistry (GPU identity and BAR1).

#![allow(clippy::missing_safety_doc)]

mod inputcore;

use std::ffi::{c_char, c_int, c_void, CStr, CString};
use std::fmt::Write as _;
use std::sync::{Mutex, OnceLock};

// ---------------------------------------------------------------- C structs (mirror include/syscore.h)

#[repr(C)]
pub struct ScCpuStatus {
    pub plugin_loaded: c_int,
    pub telemetry: c_int,
    pub writable: c_int,
    pub temp: c_int,
    pub p_mhz: c_int,
    pub e_mhz: c_int,
    pub profile: c_int,
    pub ac: c_int,
    pub thermal: c_int,
    pub mode: c_int,
    pub strict: c_int,
    pub smt: c_int,
    pub brand: [c_char; 128],
    pub pl_text: [c_char; 32],
    pub p_mask: [c_char; 32],
    pub e_mask: [c_char; 32],
    pub prof_rep: [c_char; 256],
    pub hwp_rep: [c_char; 256],
}

impl ScCpuStatus {
    fn empty() -> Self {
        ScCpuStatus {
            plugin_loaded: 0,
            telemetry: 0,
            writable: 0,
            temp: -9999,
            p_mhz: -1,
            e_mhz: -1,
            profile: -1,
            ac: -1,
            thermal: 0,
            mode: -1,
            strict: 0,
            smt: 0,
            brand: [0; 128],
            pl_text: [0; 32],
            p_mask: [0; 32],
            e_mask: [0; 32],
            prof_rep: [0; 256],
            hwp_rep: [0; 256],
        }
    }
}

#[repr(C)]
pub struct ScSystem {
    pub cpu_load: f64,
    pub cpu_temp: c_int,
    pub mem_used: u64,
    pub mem_total: u64,
    pub disk_free: i64,
    pub disk_total: i64,
    pub net_down: f64,
    pub net_up: f64,
    pub battery: c_int,
    pub charging: c_int,
    pub uptime: f64,
}

#[repr(C)]
#[derive(Copy, Clone)]
pub struct ScFan {
    pub index: c_int,
    pub name: [c_char; 64],
    pub rpm: c_int,
}

#[repr(C)]
#[derive(Copy, Clone)]
pub struct ScProc {
    pub pid: c_int,
    pub raw: c_int,
}

#[repr(C)]
pub struct ScGpu {
    pub loaded: c_int,
    pub temp: c_int,
    pub vram_temp: c_int,
    pub power_mw: c_int,
    pub inst_mw: c_int,
    pub tgp_mw: c_int,
    pub limit_mw: c_int,
    pub limit_req_mw: c_int,
    pub fan_rpm: c_int,
    pub fan_count: c_int,
    pub fan_max: c_int,
    pub fans: [c_int; 8],
    pub fan_len: c_int,
    pub system_fans: [ScFan; 8],
    pub system_fan_len: c_int,
    pub fan_boost: c_int,
    pub gpc_mhz: c_int,
    pub dram_mhz: c_int,
    pub nvd_mhz: c_int,
    pub util: c_int,
    pub fb: c_int,
    pub enc: c_int,
    pub dec: c_int,
    pub jpg: c_int,
    pub ofa: c_int,
    pub proc_util: c_int,
    pub proc_pid: c_int,
    pub procs: [ScProc; 5],
    pub proc_len: c_int,
    pub vram_used_mb: c_int,
    pub vram_total_mb: c_int,
    pub pstate: c_int,
    pub tgp_present: c_int,
    pub tgp_state: c_int,
    pub tgp_enable: c_int,
    pub tgp_ac: c_int,
    pub pcie_gen: c_int,
    pub pcie_width: c_int,
    pub throttle: c_int,
    pub ecc_corr: c_int,
    pub ecc_uncorr: c_int,
    pub bar1_total: c_int,
    pub bar1_free: c_int,
    pub vbios: [c_char; 64],
    pub has_vbios: c_int,
    pub state: [c_char; 128],
    pub live: c_int,
    pub poll: c_int,
    pub layout: c_int,
    pub fan_slots_seen: c_int,
    pub remembered_slots: c_int,
}

impl ScGpu {
    fn empty() -> Self {
        ScGpu {
            loaded: 0, temp: 0, vram_temp: 0, power_mw: 0, inst_mw: 0, tgp_mw: 0,
            limit_mw: 0, limit_req_mw: 0, fan_rpm: 0, fan_count: 0, fan_max: 3500,
            fans: [0; 8], fan_len: 0,
            system_fans: [ScFan { index: 0, name: [0; 64], rpm: 0 }; 8], system_fan_len: 0,
            fan_boost: -1,
            gpc_mhz: 0, dram_mhz: 0, nvd_mhz: 0,
            util: 0, fb: 0, enc: 0, dec: 0, jpg: 0, ofa: 0,
            proc_util: 0, proc_pid: 0,
            procs: [ScProc { pid: 0, raw: 0 }; 5], proc_len: 0,
            vram_used_mb: 0, vram_total_mb: 0, pstate: 0,
            tgp_present: 0, tgp_state: 0, tgp_enable: 0, tgp_ac: -1,
            pcie_gen: 0, pcie_width: 0, throttle: -1, ecc_corr: 0, ecc_uncorr: 0,
            bar1_total: 0, bar1_free: 0,
            vbios: [0; 64], has_vbios: 0, state: [0; 128],
            live: 0, poll: 0, layout: 0, fan_slots_seen: 0, remembered_slots: 0,
        }
    }
}

#[repr(C)]
pub struct ScGpuIdentity {
    pub has: c_int,
    pub is_thunderbolt: c_int,
    pub vram_mb: c_int,
    pub name: [c_char; 128],
    pub slot: [c_char; 32],
    pub address: [c_char; 32],
}

// ---------------------------------------------------------------- C / system bindings

type CStrPtr = *const c_char;

extern "C" {
    fn sysctlbyname(name: CStrPtr, oldp: *mut c_void, oldlenp: *mut usize,
                    newp: *mut c_void, newlen: usize) -> c_int;

    fn mach_host_self() -> u32;
    fn host_statistics(host: u32, flavor: c_int, info: *mut c_int, count: *mut u32) -> c_int;
    fn host_statistics64(host: u32, flavor: c_int, info: *mut c_int, count: *mut u32) -> c_int;

    fn getifaddrs(ifap: *mut *mut IfAddrs) -> c_int;
    fn freeifaddrs(ifa: *mut IfAddrs);
    #[link_name = "statfs$INODE64"]
    fn statfs(path: CStrPtr, buf: *mut c_void) -> c_int;

    // CoreFoundation
    fn CFRelease(cf: *const c_void);
    fn CFGetTypeID(cf: *const c_void) -> usize;
    fn CFStringGetTypeID() -> usize;
    fn CFNumberGetTypeID() -> usize;
    fn CFDataGetTypeID() -> usize;
    fn CFStringCreateWithCString(alloc: *const c_void, s: CStrPtr, enc: u32) -> *const c_void;
    fn CFStringGetCString(s: *const c_void, buf: *mut c_char, size: isize, enc: u32) -> u8;
    fn CFNumberGetValue(num: *const c_void, kind: c_int, out: *mut c_void) -> u8;
    fn CFDataGetLength(data: *const c_void) -> isize;
    fn CFDataGetBytePtr(data: *const c_void) -> *const u8;
    fn CFDictionaryGetValue(dict: *const c_void, key: *const c_void) -> *const c_void;
    fn CFArrayGetCount(arr: *const c_void) -> isize;
    fn CFArrayGetValueAtIndex(arr: *const c_void, idx: isize) -> *const c_void;
    fn CFBooleanGetValue(b: *const c_void) -> u8;

    // IOKit
    fn IOServiceMatching(name: CStrPtr) -> *mut c_void;
    fn IOServiceGetMatchingService(main_port: u32, matching: *mut c_void) -> u32;
    fn IOServiceGetMatchingServices(main_port: u32, matching: *mut c_void, iter: *mut u32) -> c_int;
    fn IOServiceOpen(service: u32, task: u32, kind: u32, conn: *mut u32) -> c_int;
    fn IOConnectCallStructMethod(conn: u32, selector: u32, input: *const c_void,
                                 input_size: usize, output: *mut c_void,
                                 output_size: *mut usize) -> c_int;
    fn IOObjectRelease(obj: u32) -> c_int;
    fn IOIteratorNext(iter: u32) -> u32;
    fn IORegistryEntryCreateCFProperty(entry: u32, key: *const c_void,
                                       alloc: *const c_void, options: u32) -> *const c_void;
    fn IORegistryEntryGetPath(entry: u32, plane: CStrPtr, path: *mut c_char, size: *mut u32) -> c_int;
    fn IORegistryEntryGetParentEntry(entry: u32, plane: CStrPtr, parent: *mut u32) -> c_int;
    fn IOObjectGetClass(obj: u32, class_name: *mut c_char) -> c_int;

    // IOPS power sources
    fn IOPSCopyPowerSourcesInfo() -> *const c_void;
    fn IOPSCopyPowerSourcesList(blob: *const c_void) -> *const c_void;
    fn IOPSGetPowerSourceDescription(blob: *const c_void, source: *const c_void) -> *const c_void;

    static mach_task_self_: u32;

    fn objc_getClass(name: *const c_char) -> *const c_void;
    fn sel_registerName(name: *const c_char) -> *const c_void;
    fn objc_msgSend();
}

const CF_ENCODING_UTF8: u32 = 0x0800_0100;
const CF_NUMBER_SINT64: c_int = 4;

#[repr(C)]
struct IfAddrs {
    ifa_next: *mut IfAddrs,
    ifa_name: *const c_char,
    ifa_flags: u32,
    ifa_addr: *const SockAddr,
    ifa_netmask: *const SockAddr,
    ifa_dstaddr: *const SockAddr,
    ifa_data: *const c_void,
}

#[repr(C)]
struct SockAddr {
    sa_len: u8,
    sa_family: u8,
}

#[repr(C)]
struct IfDataHead {
    ifi_type: u8,
    ifi_typelen: u8,
    ifi_physical: u8,
    ifi_addrlen: u8,
    ifi_hdrlen: u8,
    ifi_recvquota: u8,
    ifi_xmitquota: u8,
    ifi_unused1: u8,
    ifi_mtu: u32,
    ifi_metric: u32,
    ifi_baudrate: u32,
    ifi_ipackets: u32,
    ifi_ierrors: u32,
    ifi_opackets: u32,
    ifi_oerrors: u32,
    ifi_collisions: u32,
    ifi_ibytes: u32,
    ifi_obytes: u32,
}


// ---------------------------------------------------------------- small helpers

fn put_str(dst: &mut [c_char], text: &str) {
    for v in dst.iter_mut() { *v = 0 }
    let bytes = text.as_bytes();
    let n = bytes.len().min(dst.len().saturating_sub(1));
    for (i, b) in bytes.iter().take(n).enumerate() {
        dst[i] = *b as c_char;
    }
}

fn sysctl_bytes(name: &str) -> Option<Vec<u8>> {
    let c = CString::new(name).ok()?;
    let mut size: usize = 0;
    unsafe {
        if sysctlbyname(c.as_ptr(), std::ptr::null_mut(), &mut size, std::ptr::null_mut(), 0) != 0
            || size == 0
        {
            return None;
        }
        let mut buf = vec![0u8; size];
        if sysctlbyname(c.as_ptr(), buf.as_mut_ptr() as *mut c_void, &mut size,
                        std::ptr::null_mut(), 0) != 0
        {
            return None;
        }
        buf.truncate(size);
        Some(buf)
    }
}

fn sysctl_int(name: &str) -> Option<i64> {
    let bytes = sysctl_bytes(name)?;
    match bytes.len() {
        4 => Some(i32::from_ne_bytes([bytes[0], bytes[1], bytes[2], bytes[3]]) as i64),
        8 => Some(i64::from_ne_bytes([
            bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
        ])),
        _ => None,
    }
}

fn sysctl_text(name: &str) -> Option<String> {
    let bytes = sysctl_bytes(name)?;
    let end = bytes.iter().position(|b| *b == 0).unwrap_or(bytes.len());
    let text = String::from_utf8_lossy(&bytes[..end]).trim().to_string();
    if text.is_empty() { None } else { Some(text) }
}

fn first_number(text: &str) -> Option<i64> {
    let mut digits = String::new();
    let mut started = false;
    for ch in text.chars() {
        if ch == '-' && !started {
            digits.push(ch);
            started = true;
            continue;
        }
        if ch.is_ascii_digit() {
            digits.push(ch);
            started = true;
        } else if started {
            break;
        }
    }
    digits.parse::<i64>().ok()
}

// ---------------------------------------------------------------- CPU status

fn parse_telemetry(line: &str, s: &mut ScCpuStatus) {
    s.telemetry = 1;
    s.plugin_loaded = 1;
    for raw in line.split('|') {
        let part = raw.trim();
        let low = part.to_lowercase();
        if low.starts_with("temp") {
            if let Some(v) = first_number(part) { s.temp = v as c_int; }
        } else if low.starts_with("p ") {
            if let Some(v) = first_number(part) { s.p_mhz = v as c_int; }
        } else if low.starts_with("e ") {
            if let Some(v) = first_number(part) { s.e_mhz = v as c_int; }
        } else if low.starts_with("profile") {
            if let Some(v) = first_number(part) { s.profile = v as c_int; }
        } else if low.starts_with("pl ") {
            put_str(&mut s.pl_text, part[3..].trim());
        } else if low.starts_with("ac ") {
            s.ac = first_number(part).map(|v| v as c_int).unwrap_or(-1);
        } else if low.starts_with("thermal") {
            s.thermal = if low.contains("on") { 1 } else { 0 };
        }
    }
}

/// Extract "mode 2", "P 0xfff", "E 0xf000" from debug.hc_stat text.
fn token_after<'a>(text: &'a str, label: &str) -> Option<&'a str> {
    let mut search = text;
    while let Some(pos) = search.find(label) {
        let before_ok = pos == 0
            || !search.as_bytes()[pos - 1].is_ascii_alphanumeric();
        let rest = &search[pos + label.len()..];
        let after_ok = rest.chars().next().map(|c| c == ' ' || c == '\t').unwrap_or(false);
        if before_ok && after_ok {
            let value = rest.trim_start();
            let end = value.find(' ').unwrap_or(value.len());
            let token = &value[..end];
            if !token.is_empty() { return Some(token); }
        }
        let next = pos + label.len();
        if next >= search.len() { break; }
        search = &search[next..];
    }
    None
}

fn cpu_read_into(out: &mut ScCpuStatus) {
    *out = ScCpuStatus::empty();
    if let Some(brand) = sysctl_text("machdep.cpu.brand_string") {
        put_str(&mut out.brand, &brand);
    } else {
        put_str(&mut out.brand, "Intel CPU");
    }
    if let Some(t) = sysctl_text("debug.hc_telemetry") { parse_telemetry(&t, out); }
    if let Some(stat) = sysctl_text("debug.hc_stat") {
        out.plugin_loaded = 1;
        out.strict = if stat.contains("strict-ok") { 1 } else { 0 };
        out.smt = if stat.contains(" smt") { 1 } else { 0 };
        if let Some(v) = token_after(&stat, "mode").and_then(|t| t.parse::<i64>().ok()) {
            out.mode = v as c_int;
        }
        if let Some(v) = token_after(&stat, "P") { put_str(&mut out.p_mask, v); }
        if let Some(v) = token_after(&stat, "E") { put_str(&mut out.e_mask, v); }
    }
    if out.mode == -1 {
        if let Some(m) = sysctl_int("debug.hc_mode") { out.mode = m as c_int; out.plugin_loaded = 1; }
    }
    if out.profile == -1 {
        if let Some(p) = sysctl_int("debug.hc_profile") { out.profile = p as c_int; }
    }
    out.writable = if sysctl_int("debug.hc_profile").is_some() { 1 } else { 0 };
    if let Some(r) = sysctl_text("debug.hc_profrep") {
        if r != "off" { put_str(&mut out.prof_rep, &r); }
    }
    if let Some(r) = sysctl_text("debug.hc_hwp") {
        if r != "off" { put_str(&mut out.hwp_rep, &r); }
    }
}

#[no_mangle]
pub extern "C" fn sc_cpu_read(out: *mut ScCpuStatus) -> c_int {
    if out.is_null() { return -1; }
    let mut s = ScCpuStatus::empty();
    cpu_read_into(&mut s);
    unsafe { *out = s; }
    0
}

#[no_mangle]
pub extern "C" fn sc_cpu_parse(line: *const c_char, out: *mut ScCpuStatus) {
    if line.is_null() || out.is_null() { return; }
    let mut s = ScCpuStatus::empty();
    let text = unsafe { CStr::from_ptr(line) }.to_string_lossy();
    parse_telemetry(&text, &mut s);
    unsafe { *out = s; }
}

#[no_mangle]
pub extern "C" fn sc_cpu_set_profile(value: i32) -> c_int {
    if !(0..=2).contains(&value) { return 0; }
    let c = CString::new("debug.hc_profile").unwrap();
    let mut v = value;
    let rc = unsafe {
        sysctlbyname(c.as_ptr(), std::ptr::null_mut(), std::ptr::null_mut(),
                     &mut v as *mut i32 as *mut c_void, std::mem::size_of::<i32>())
    };
    if rc == 0 { 1 } else { 0 }
}

// ---------------------------------------------------------------- SMC through IOKit

const SMC_KERNEL_INDEX: u32 = 2;
const OFF_DATA_SIZE: usize = 28;
const OFF_DATA8: usize = 42;
const OFF_BYTES: usize = 48;

fn smc_connection() -> Option<u32> {
    static CONN: OnceLock<Mutex<Option<u32>>> = OnceLock::new();
    let lock = CONN.get_or_init(|| Mutex::new(None));
    let mut guard = lock.lock().ok()?;
    if let Some(conn) = *guard { return Some(conn); }
    let service = unsafe { IOServiceGetMatchingService(0, IOServiceMatching(b"AppleSMC\0".as_ptr() as *const c_char)) };
    if service == 0 { return None; }
    let mut conn: u32 = 0;
    let kr = unsafe { IOServiceOpen(service, mach_task_self_, 0, &mut conn) };
    unsafe { IOObjectRelease(service) };
    if kr != 0 { return None; }
    *guard = Some(conn);
    Some(conn)
}

fn smc_call(cmd: u8, key: &str, data_size: u32) -> Option<[u8; 80]> {
    /* One SMC request at a time: system readings and the GPU snapshot can ask from different places. */
    static SMC_LOCK: OnceLock<Mutex<()>> = OnceLock::new();
    let _guard = SMC_LOCK.get_or_init(|| Mutex::new(())).lock().ok()?;
    let conn = smc_connection()?;
    if key.len() != 4 { return None; }
    let mut input = [0u8; 80];
    let mut output = [0u8; 80];
    let key_value = key.bytes().fold(0u32, |acc, b| (acc << 8) | b as u32);
    input[0..4].copy_from_slice(&key_value.to_ne_bytes());
    input[OFF_DATA8] = cmd;
    if data_size != 0 {
        input[OFF_DATA_SIZE..OFF_DATA_SIZE + 4].copy_from_slice(&data_size.to_ne_bytes());
    }
    let mut out_size = output.len();
    let kr = unsafe {
        IOConnectCallStructMethod(conn, SMC_KERNEL_INDEX, input.as_ptr() as *const c_void, 80,
                                  output.as_mut_ptr() as *mut c_void, &mut out_size)
    };
    if kr == 0 { Some(output) } else { None }
}

fn smc_value(key: &str) -> Option<Vec<u8>> {
    let info = smc_call(9, key, 0)?;            // READ_KEYINFO
    let size = u32::from_ne_bytes([info[OFF_DATA_SIZE], info[OFF_DATA_SIZE + 1],
                                   info[OFF_DATA_SIZE + 2], info[OFF_DATA_SIZE + 3]]);
    if size == 0 || size > 32 { return None; }
    let data = smc_call(5, key, size)?;          // READ_BYTES
    if data[40] != 0 { return None; }            // result code
    Some(data[OFF_BYTES..OFF_BYTES + size as usize].to_vec())
}

fn smc_uint8(key: &str) -> Option<u8> {
    smc_value(key).and_then(|v| v.first().copied())
}

fn smc_number(key: &str) -> Option<i32> {
    let bytes = smc_value(key)?;
    match bytes.len() {
        2 => {
            let raw = ((bytes[0] as u16) << 8) | bytes[1] as u16;
            Some((raw >> 2) as i32)
        }
        4 => {
            let raw = bytes.iter().fold(0u32, |acc, b| (acc << 8) | *b as u32);
            Some(raw as i32)
        }
        _ => None,
    }
}

fn smc_text(key: &str) -> Option<String> {
    let bytes = smc_value(key)?;
    let end = bytes.iter().position(|b| *b == 0).unwrap_or(bytes.len());
    let text = String::from_utf8_lossy(&bytes[..end]).trim().to_string();
    if text.is_empty() { None } else { Some(text) }
}

fn smc_celsius(key: &str) -> Option<f64> {
    let bytes = smc_value(key)?;
    if bytes.len() != 2 { return None; }
    let raw = ((bytes[0] as u16) << 8) | bytes[1] as u16;
    let value = (raw as i16) as f64 / 256.0;
    if value > 0.0 && value < 150.0 { Some(value) } else { None }
}

fn smc_fans_into(out: &mut [ScFan]) -> i32 {
    let Some(count) = smc_uint8("FNum") else { return 0; };
    if count == 0 || count > 8 { return 0; }
    let mut n = 0usize;
    for i in 0..count as usize {
        let Some(rpm) = smc_number(&format!("F{i}Ac")) else { continue; };
        if n >= out.len() { break; }
        let name = smc_text(&format!("F{i}ID")).unwrap_or_else(|| format!("Fan {i}"));
        out[n].index = i as c_int;
        put_str(&mut out[n].name, &name);
        out[n].rpm = rpm;
        n += 1;
    }
    n as i32
}

#[no_mangle]
pub extern "C" fn sc_smc_celsius(key: *const c_char, out: *mut f64) -> c_int {
    if key.is_null() || out.is_null() { return 0; }
    let name = unsafe { CStr::from_ptr(key) }.to_string_lossy();
    match smc_celsius(&name) {
        Some(v) => { unsafe { *out = v; } 1 }
        None => 0,
    }
}

#[no_mangle]
pub extern "C" fn sc_smc_fans(out: *mut ScFan, max: i32) -> c_int {
    if out.is_null() || max <= 0 { return 0; }
    let mut temp = [ScFan { index: 0, name: [0; 64], rpm: 0 }; 8];
    let n = smc_fans_into(&mut temp).min(max).min(8) as usize;
    for i in 0..n {
        unsafe { *out.add(i) = temp[i]; }
    }
    n as c_int
}

// ---------------------------------------------------------------- whole-machine stats

#[repr(C)]
#[derive(Default)]
struct VmStatistics64 {
    free_count: u32,
    active_count: u32,
    inactive_count: u32,
    wire_count: u32,
    zero_fill_count: u64,
    reactivations: u64,
    pageins: u64,
    pageouts: u64,
    faults: u64,
    cow_faults: u64,
    lookups: u64,
    hits: u64,
    purges: u64,
    purgeable_count: u32,
    speculative_count: u32,
    decompressions: u64,
    compressions: u64,
    swapins: u64,
    swapouts: u64,
    compressor_page_count: u32,
    throttled_count: u32,
    external_page_count: u32,
    internal_page_count: u32,
    total_uncompressed_pages_in_compressor: u64,
}

fn cpu_load() -> f64 {
    static LAST: OnceLock<Mutex<Option<(u64, u64)>>> = OnceLock::new();
    let lock = LAST.get_or_init(|| Mutex::new(None));
    let host = unsafe { mach_host_self() };
    let mut ticks = [0i32; 4];
    let mut count: u32 = 4;
    let kr = unsafe {
        host_statistics(host, 3 /* HOST_CPU_LOAD_INFO */, ticks.as_mut_ptr(), &mut count)
    };
    if kr != 0 { return 0.0; }
    let user = ticks[0] as u32 as u64;
    let system = ticks[1] as u32 as u64;
    let idle = ticks[2] as u32 as u64;
    let nice = ticks[3] as u32 as u64;
    let busy = user + system + nice;
    let total = busy + idle;
    let mut guard = match lock.lock() { Ok(g) => g, Err(_) => return 0.0 };
    let previous = *guard;
    *guard = Some((busy, total));
    let (p_busy, p_total) = match previous {
        Some(p) => p,
        None => {
            /* First sample after launch: take a short 100 ms sample so the very first reading is real
             * instead of a fixed 0 %. */
            std::thread::sleep(std::time::Duration::from_millis(100));
            let mut next = [0i32; 4];
            let mut next_count: u32 = 4;
            let kr2 = unsafe { host_statistics(host, 3, next.as_mut_ptr(), &mut next_count) };
            if kr2 != 0 { return 0.0; }
            let n_busy = next[0] as u32 as u64 + next[1] as u32 as u64 + next[3] as u32 as u64;
            let n_total = n_busy + next[2] as u32 as u64;
            *guard = Some((n_busy, n_total));
            if n_total <= total { return 0.0; }
            let delta_busy = n_busy.saturating_sub(busy);
            return (delta_busy as f64 / (n_total - total) as f64).min(1.0);
        }
    };
    if total <= p_total { return 0.0; }
    let delta_total = total - p_total;
    let delta_busy = busy.saturating_sub(p_busy);
    if delta_total > 0 { (delta_busy as f64 / delta_total as f64).min(1.0) } else { 0.0 }
}

fn cpu_temperature() -> Option<i32> {
    for key in ["TC0P", "TC0D", "TCXC", "TC0E", "TC1C"] {
        if let Some(c) = smc_celsius(key) {
            if c > 15.0 && c < 115.0 { return Some(c.round() as i32); }
        }
    }
    let mut s = ScCpuStatus::empty();
    cpu_read_into(&mut s);
    if s.temp > 15 && s.temp < 115 { return Some(s.temp); }
    None
}

fn memory() -> (u64, u64) {
    let total = sysctl_int("hw.memsize").unwrap_or(0) as u64;
    let page = sysctl_int("hw.pagesize").unwrap_or(16384) as u64;
    let host = unsafe { mach_host_self() };
    let mut stats = VmStatistics64::default();
    let mut count = (std::mem::size_of::<VmStatistics64>() / 4) as u32;
    let kr = unsafe {
        host_statistics64(host, 4 /* HOST_VM_INFO64 */,
                          &mut stats as *mut VmStatistics64 as *mut c_int, &mut count)
    };
    if kr != 0 { return (0, total); }
    let active = stats.active_count as u64 * page;
    let wired = stats.wire_count as u64 * page;
    let compressed = stats.compressor_page_count as u64 * page;
    ((active + wired + compressed).min(total), total)
}

unsafe fn objc_class(name: &str) -> *const c_void {
    let c = CString::new(name).unwrap_or_default();
    objc_getClass(c.as_ptr())
}

unsafe fn objc_sel(name: &str) -> *const c_void {
    let c = CString::new(name).unwrap_or_default();
    sel_registerName(c.as_ptr())
}

unsafe fn msg0(obj: *const c_void, sel: *const c_void) -> *const c_void {
    let f: extern "C" fn(*const c_void, *const c_void) -> *const c_void =
        std::mem::transmute(objc_msgSend as *const ());
    f(obj, sel)
}

unsafe fn msg1(obj: *const c_void, sel: *const c_void, a: *const c_void) -> *const c_void {
    let f: extern "C" fn(*const c_void, *const c_void, *const c_void) -> *const c_void =
        std::mem::transmute(objc_msgSend as *const ());
    f(obj, sel, a)
}

unsafe fn msg2(obj: *const c_void, sel: *const c_void, a: *const c_void, b: *const c_void) -> *const c_void {
    let f: extern "C" fn(*const c_void, *const c_void, *const c_void, *const c_void) -> *const c_void =
        std::mem::transmute(objc_msgSend as *const ());
    f(obj, sel, a, b)
}

unsafe fn msg3(obj: *const c_void, sel: *const c_void, a: *const c_void, b: *const c_void, c: *const c_void) -> *const c_void {
    let f: extern "C" fn(*const c_void, *const c_void, *const c_void, *const c_void, *const c_void) -> *const c_void =
        std::mem::transmute(objc_msgSend as *const ());
    f(obj, sel, a, b, c)
}

unsafe fn msg_i64(obj: *const c_void, sel: *const c_void) -> i64 {
    let f: extern "C" fn(*const c_void, *const c_void) -> i64 =
        std::mem::transmute(objc_msgSend as *const ());
    f(obj, sel)
}

unsafe fn nsstring(text: &str) -> *const c_void {
    let Ok(c) = CString::new(text) else { return std::ptr::null(); };
    let cls = objc_class("NSString");
    if cls.is_null() { return std::ptr::null(); }
    msg1(cls, objc_sel("stringWithUTF8String:"), c.as_ptr() as *const c_void)
}

/// Free/total capacity the way Finder and About This Mac show it: `volumeAvailableCapacityForImportantUsage`
/// includes purgeable space. Falls back to statfs when Foundation is unavailable.
fn disk_important() -> Option<(i64, i64)> {
    unsafe {
        let pool_cls = objc_class("NSAutoreleasePool");
        let url_cls = objc_class("NSURL");
        let array_cls = objc_class("NSArray");
        if pool_cls.is_null() || url_cls.is_null() || array_cls.is_null() { return None; }
        let pool = msg0(msg0(pool_cls, objc_sel("alloc")), objc_sel("init"));
        let url = msg1(url_cls, objc_sel("fileURLWithPath:"), nsstring("/"));
        let free_key = nsstring("NSURLVolumeAvailableCapacityForImportantUsageKey");
        let total_key = nsstring("NSURLVolumeTotalCapacityKey");
        let keys = msg3(array_cls, objc_sel("arrayWithObjects:"), free_key, total_key, std::ptr::null());
        let mut error: *const c_void = std::ptr::null();
        let values = if url.is_null() || keys.is_null() {
            std::ptr::null()
        } else {
            msg2(url, objc_sel("resourceValuesForKeys:error:"), keys,
                 &mut error as *mut *const c_void as *const c_void)
        };
        let mut result: Option<(i64, i64)> = None;
        if !values.is_null() {
            let free_num = msg1(values, objc_sel("objectForKey:"), free_key);
            let total_num = msg1(values, objc_sel("objectForKey:"), total_key);
            if !free_num.is_null() && !total_num.is_null() {
                let free = msg_i64(free_num, objc_sel("longLongValue"));
                let total = msg_i64(total_num, objc_sel("longLongValue"));
                if free > 0 && total > 0 { result = Some((free, total)); }
            }
        }
        if !pool.is_null() { msg0(pool, objc_sel("drain")); }
        result
    }
}

fn disk() -> (i64, i64) {
    if let Some((free, total)) = disk_important() { return (free, total); }
    /* Darwin statfs: f_bsize (u32) at 0, f_iosize (i32) at 4, f_blocks at 8, f_bfree at 16, f_bavail at 24. */
    let Ok(path) = CString::new("/") else { return (0, 0); };
    let mut raw = [0u8; 2168];
    if unsafe { statfs(path.as_ptr(), raw.as_mut_ptr() as *mut c_void) } != 0 { return (0, 0); }
    let read_u32 = |at: usize| -> u64 {
        u32::from_ne_bytes([raw[at], raw[at + 1], raw[at + 2], raw[at + 3]]) as u64
    };
    let read_u64 = |at: usize| -> u64 {
        u64::from_ne_bytes([
            raw[at], raw[at + 1], raw[at + 2], raw[at + 3],
            raw[at + 4], raw[at + 5], raw[at + 6], raw[at + 7],
        ])
    };
    let bsize = read_u32(0);
    let blocks = read_u64(8);
    let bavail = read_u64(24);
    ((bavail.saturating_mul(bsize)) as i64, (blocks.saturating_mul(bsize)) as i64)
}

fn network() -> (f64, f64) {
    static LAST: OnceLock<Mutex<Option<(u64, u64, f64)>>> = OnceLock::new();
    let lock = LAST.get_or_init(|| Mutex::new(None));
    let mut in_bytes: u64 = 0;
    let mut out_bytes: u64 = 0;
    unsafe {
        let mut list: *mut IfAddrs = std::ptr::null_mut();
        if getifaddrs(&mut list) == 0 && !list.is_null() {
            let mut ptr = list;
            while !ptr.is_null() {
                let item = &*ptr;
                if !item.ifa_addr.is_null() && (*item.ifa_addr).sa_family == 18 /* AF_LINK */ {
                    let name = CStr::from_ptr(item.ifa_name).to_string_lossy();
                    if !name.starts_with("lo") && !item.ifa_data.is_null() {
                        let data = &*(item.ifa_data as *const IfDataHead);
                        in_bytes += data.ifi_ibytes as u64;
                        out_bytes += data.ifi_obytes as u64;
                    }
                }
                ptr = item.ifa_next;
            }
            freeifaddrs(list);
        }
    }
    let now = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH).map(|d| d.as_secs_f64()).unwrap_or(0.0);
    let mut guard = match lock.lock() { Ok(g) => g, Err(_) => return (0.0, 0.0) };
    let previous = *guard;
    *guard = Some((in_bytes, out_bytes, now));
    let Some((p_in, p_out, at)) = previous else { return (0.0, 0.0); };
    let elapsed = now - at;
    if elapsed <= 0.5 { return (0.0, 0.0); }
    let down = if in_bytes >= p_in { (in_bytes - p_in) as f64 / elapsed } else { 0.0 };
    let up = if out_bytes >= p_out { (out_bytes - p_out) as f64 / elapsed } else { 0.0 };
    (down, up)
}

fn cf_string(text: &str) -> *const c_void {
    let c = CString::new(text).unwrap_or_default();
    unsafe { CFStringCreateWithCString(std::ptr::null(), c.as_ptr(), CF_ENCODING_UTF8) }
}

fn cf_string_value(cf: *const c_void) -> Option<String> {
    if cf.is_null() { return None; }
    let mut buf = [0 as c_char; 256];
    let ok = unsafe { CFStringGetCString(cf, buf.as_mut_ptr(), buf.len() as isize, CF_ENCODING_UTF8) };
    if ok == 0 { return None; }
    Some(unsafe { CStr::from_ptr(buf.as_ptr()) }.to_string_lossy().to_string())
}

fn cf_dict_number(dict: *const c_void, key: &str) -> Option<i64> {
    if dict.is_null() { return None; }
    let k = cf_string(key);
    if k.is_null() { return None; }
    let value = unsafe { CFDictionaryGetValue(dict, k) };
    unsafe { CFRelease(k) };
    if value.is_null() { return None; }
    cf_number(value)
}

fn cf_number(cf: *const c_void) -> Option<i64> {
    if cf.is_null() { return None; }
    if unsafe { CFGetTypeID(cf) } != unsafe { CFNumberGetTypeID() } { return None; }
    let mut out: i64 = 0;
    let ok = unsafe { CFNumberGetValue(cf, CF_NUMBER_SINT64, &mut out as *mut i64 as *mut c_void) };
    if ok != 0 { Some(out) } else { None }
}

fn battery() -> (i32, bool) {
    unsafe {
        let blob = IOPSCopyPowerSourcesInfo();
        if blob.is_null() { return (-1, false); }
        let list = IOPSCopyPowerSourcesList(blob);
        if list.is_null() { CFRelease(blob); return (-1, false); }
        let count = CFArrayGetCount(list);
        let key_cur = cf_string("Current Capacity");
        let key_max = cf_string("Max Capacity");
        let key_chg = cf_string("Is Charging");
        let mut result = (-1, false);
        for i in 0..count {
            let source = CFArrayGetValueAtIndex(list, i);
            let desc = IOPSGetPowerSourceDescription(blob, source);
            if desc.is_null() { continue; }
            let cur_val = CFDictionaryGetValue(desc, key_cur);
            let max_val = CFDictionaryGetValue(desc, key_max);
            let (Some(current), Some(max)) = (cf_number(cur_val), cf_number(max_val)) else { continue; };
            if max <= 0 { continue; }
            let chg = CFDictionaryGetValue(desc, key_chg);
            let charging = if chg.is_null() { false } else { CFBooleanGetValue(chg) != 0 };
            result = (((current as f64 / max as f64) * 100.0).round() as i32, charging);
            break;
        }
        if !key_cur.is_null() { CFRelease(key_cur); }
        if !key_max.is_null() { CFRelease(key_max); }
        if !key_chg.is_null() { CFRelease(key_chg); }
        CFRelease(list);
        CFRelease(blob);
        result
    }
}

#[no_mangle]
pub extern "C" fn sc_system_read(out: *mut ScSystem) {
    if out.is_null() { return; }
    let load = cpu_load();
    let temp = cpu_temperature().unwrap_or(-1);
    let (mem_used, mem_total) = memory();
    let (disk_free, disk_total) = disk();
    let (net_down, net_up) = network();
    let (bat, charging) = battery();
    let uptime = sysctl_timeval_uptime();
    unsafe {
        *out = ScSystem {
            cpu_load: load,
            cpu_temp: temp,
            mem_used,
            mem_total,
            disk_free,
            disk_total,
            net_down,
            net_up,
            battery: bat,
            charging: if charging { 1 } else { 0 },
            uptime,
        };
    }
}

fn sysctl_timeval_uptime() -> f64 {
    /* kern.boottime is a struct timeval (i64 seconds + i32 microseconds, padded to 16 bytes on 64-bit). */
    let uptime_fallback = || -> f64 {
        static START: OnceLock<std::time::Instant> = OnceLock::new();
        START.get_or_init(std::time::Instant::now).elapsed().as_secs_f64()
    };
    let Some(bytes) = sysctl_bytes("kern.boottime") else { return uptime_fallback(); };
    if bytes.len() < 8 { return uptime_fallback(); }
    let secs = i64::from_ne_bytes([
        bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
    ]);
    let now = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH).map(|d| d.as_secs_f64()).unwrap_or(0.0);
    let up = now - secs as f64;
    if up > 0.0 { up } else { uptime_fallback() }
}

// ---------------------------------------------------------------- GPU identity, BAR1, battery presence

fn io_plane() -> CString { CString::new("IOService").unwrap() }

fn prop_cf(entry: u32, key: &str) -> *const c_void {
    let k = cf_string(key);
    if k.is_null() { return std::ptr::null(); }
    let value = unsafe { IORegistryEntryCreateCFProperty(entry, k, std::ptr::null(), 0) };
    unsafe { CFRelease(k) };
    value
}

fn prop_string(entry: u32, key: &str) -> Option<String> {
    let value = prop_cf(entry, key);
    if value.is_null() { return None; }
    let result = unsafe {
        let ty = CFGetTypeID(value);
        if ty == CFStringGetTypeID() {
            cf_string_value(value)
        } else if ty == CFDataGetTypeID() {
            let len = CFDataGetLength(value).max(0) as usize;
            let ptr = CFDataGetBytePtr(value);
            if ptr.is_null() || len == 0 {
                None
            } else {
                let bytes = std::slice::from_raw_parts(ptr, len);
                let end = bytes.iter().position(|b| *b == 0).unwrap_or(bytes.len());
                let text = String::from_utf8_lossy(&bytes[..end]).trim().to_string();
                if text.is_empty() { None } else { Some(text) }
            }
        } else {
            None
        }
    };
    release_cf(value);
    result
}

fn release_cf(value: *const c_void) {
    if !value.is_null() { unsafe { CFRelease(value) } }
}

fn prop_u32(entry: u32, key: &str) -> Option<u32> {
    let value = prop_cf(entry, key);
    if value.is_null() { return None; }
    let mut result = None;
    unsafe {
        let ty = CFGetTypeID(value);
        if ty == CFDataGetTypeID() && CFDataGetLength(value) >= 4 {
            let ptr = CFDataGetBytePtr(value);
            let bytes = std::slice::from_raw_parts(ptr, 4);
            result = Some(u32::from_ne_bytes([bytes[0], bytes[1], bytes[2], bytes[3]]));
        } else if ty == CFNumberGetTypeID() {
            result = cf_number(value).map(|v| v as u32);
        }
    }
    release_cf(value);
    result
}

fn acpi_slot(entry: u32) -> Option<String> {
    let plane = io_plane();
    let mut path = [0 as c_char; 1024];
    let mut size = path.len() as u32;
    let kr = unsafe { IORegistryEntryGetPath(entry, plane.as_ptr(), path.as_mut_ptr(), &mut size) };
    if kr != 0 { return None; }
    let full = unsafe { CStr::from_ptr(path.as_ptr()) }.to_string_lossy().to_string();
    let components: Vec<&str> = full.split('/').collect();
    if components.len() < 2 { return None; }
    for component in components.iter().rev().skip(1) {
        let name = component.split('@').next().unwrap_or(component);
        if ["IOPP", "AppleACPIPCI", "PCI0", "AppleACPIPlatformExpert", "IOService:", "IOPCIDevice"]
            .contains(&name)
        {
            continue;
        }
        return Some(name.to_string());
    }
    None
}

fn is_thunderbolt_bus(entry: u32) -> bool {
    let plane = io_plane();
    let mut current = entry;
    let mut owned = false;
    for _ in 0..12 {
        let mut parent: u32 = 0;
        let kr = unsafe { IORegistryEntryGetParentEntry(current, plane.as_ptr(), &mut parent) };
        if kr != 0 || parent == 0 { break; }
        if owned { unsafe { IOObjectRelease(current) }; }
        current = parent;
        owned = true;
        let mut class_buf = [0 as c_char; 128];
        unsafe { IOObjectGetClass(parent, class_buf.as_mut_ptr()) };
        let class_name = unsafe { CStr::from_ptr(class_buf.as_ptr()) }.to_string_lossy().to_lowercase();
        let acpi_path = prop_string(parent, "acpi-path").unwrap_or_default();
        if class_name.contains("thunderbolt") || class_name.contains("tbt")
            || acpi_path.contains("/UPSB") || acpi_path.contains("/DSB")
            || acpi_path.contains("/NHI") || acpi_path.contains("/TBT")
        {
            if owned { unsafe { IOObjectRelease(current) }; }
            return true;
        }
        if class_name == "root" { break; }
    }
    if owned { unsafe { IOObjectRelease(current) }; }
    false
}

fn pci_address(entry: u32) -> Option<String> {
    let raw = prop_string(entry, "pcidebug")?;
    let parts: Vec<i64> = raw
        .split(':')
        .filter_map(|p| p.split('(').next().and_then(|v| v.parse::<i64>().ok()))
        .collect();
    if parts.len() < 3 { return None; }
    Some(format!("{:02x}:{:02x}.{:x}", parts[0], parts[1], parts[2]))
}

fn bar1_from_bars(bars: &str) -> Option<i32> {
    for part in bars.split(' ') {
        if !part.starts_with("bar1@") { continue; }
        let Some(plus) = part.rfind('+') else { continue; };
        let mut size = &part[plus + 1..];
        if let Some(stripped) = size.strip_prefix("0x") { size = stripped; }
        if let Ok(bytes) = u64::from_str_radix(size, 16) {
            if bytes > 0 { return Some((bytes >> 20) as i32); }
        }
    }
    None
}

fn bar1_mb_uncached() -> Option<i32> {
    for class in ["IOPCIDevice", "NVRM"] {
        let Ok(cname) = CString::new(class) else { continue; };
        let mut iterator: u32 = 0;
        let kr = unsafe {
            IOServiceGetMatchingServices(0, IOServiceMatching(cname.as_ptr()), &mut iterator)
        };
        if kr != 0 { continue; }
        let mut service = unsafe { IOIteratorNext(iterator) };
        while service != 0 {
            let profile = prop_cf(service, "nvrm-gpu-profile");
            if !profile.is_null() {
                let mb = cf_dict_number(profile, "bar1-mb");
                release_cf(profile);
                if let Some(mb) = mb {
                    if mb > 0 {
                        unsafe { IOObjectRelease(service); IOObjectRelease(iterator); }
                        return Some(mb as i32);
                    }
                }
            }
            let bars = prop_string(service, "nvrm-bars");
            unsafe { IOObjectRelease(service) };
            if let Some(bars) = bars {
                if let Some(mb) = bar1_from_bars(&bars) {
                    unsafe { IOObjectRelease(iterator); }
                    return Some(mb);
                }
            }
            service = unsafe { IOIteratorNext(iterator) };
        }
        unsafe { IOObjectRelease(iterator) };
    }
    None
}

#[derive(Clone)]
struct GpuIdentity {
    name: String,
    slot: String,
    address: String,
    thunderbolt: bool,
    vram_mb: i32,
}

fn gpu_identity_value() -> Option<GpuIdentity> {
    static CACHE: OnceLock<Mutex<Option<Option<GpuIdentity>>>> = OnceLock::new();
    let lock = CACHE.get_or_init(|| Mutex::new(None));
    let mut guard = lock.lock().ok()?;
    if let Some(cached) = guard.as_ref() {
        return cached.clone();
    }
    let value = find_gpu_identity();
    /* Only cache a hit: a miss is retried on the next call (the driver may not be ready yet). */
    if value.is_some() { *guard = Some(value.clone()); }
    value
}

fn find_gpu_identity() -> Option<GpuIdentity> {
    let mut iterator: u32 = 0;
    let kr = unsafe {
        IOServiceGetMatchingServices(
            0,
            IOServiceMatching(b"IOPCIDevice\0".as_ptr() as *const c_char),
            &mut iterator,
        )
    };
    if kr != 0 { return None; }
    let mut service = unsafe { IOIteratorNext(iterator) };
    while service != 0 {
        let vendor = prop_u32(service, "vendor-id").unwrap_or(0);
        let class_code = prop_u32(service, "class-code").unwrap_or(0) >> 16;
        if vendor != 0x10de || class_code != 0x03 {
            unsafe { IOObjectRelease(service) };
            service = unsafe { IOIteratorNext(iterator) };
            continue;
        }
        let name = sysctl_text("kern.nvgpumodel")
            .or_else(|| prop_string(service, "model"))
            .unwrap_or_else(|| "NVIDIA GPU".to_string());
        let slot = acpi_slot(service).unwrap_or_else(|| "PCIe".to_string());
        let address = pci_address(service).unwrap_or_default();
        let thunderbolt = is_thunderbolt_bus(service);
        let vram_mb = prop_u32(service, "VRAM,totalMB").unwrap_or(0) as i32;
        unsafe { IOObjectRelease(service); IOObjectRelease(iterator) };
        return Some(GpuIdentity { name, slot, address, thunderbolt, vram_mb });
    }
    unsafe { IOObjectRelease(iterator) };
    None
}

#[no_mangle]
pub extern "C" fn sc_gpu_identity(out: *mut ScGpuIdentity) {
    if out.is_null() { return; }
    let mut result = ScGpuIdentity {
        has: 0,
        is_thunderbolt: 0,
        vram_mb: 0,
        name: [0; 128],
        slot: [0; 32],
        address: [0; 32],
    };
    if let Some(id) = gpu_identity_value() {
        result.has = 1;
        result.is_thunderbolt = if id.thunderbolt { 1 } else { 0 };
        result.vram_mb = id.vram_mb;
        put_str(&mut result.name, &id.name);
        put_str(&mut result.slot, &id.slot);
        put_str(&mut result.address, &id.address);
    }
    unsafe { *out = result; }
}

/// The BAR1 window size never changes while the driver is loaded, so the IORegistry walk runs once.
fn bar1_mb_value() -> Option<i32> {
    static CACHE: OnceLock<Option<i32>> = OnceLock::new();
    *CACHE.get_or_init(bar1_mb_uncached)
}

#[no_mangle]
pub extern "C" fn sc_bar1_mb() -> i32 {
    bar1_mb_value().unwrap_or(0)
}

#[no_mangle]
pub extern "C" fn sc_has_battery() -> i32 {
    let service = unsafe {
        IOServiceGetMatchingService(0, IOServiceMatching(b"AppleSmartBattery\0".as_ptr() as *const c_char))
    };
    if service == 0 { return 0; }
    unsafe { IOObjectRelease(service) };
    1
}

// ---------------------------------------------------------------- GPU snapshot

fn gpu_form(model: Option<&str>) -> i32 {
    /* 0 = unknown, 1 = desktop, 2 = laptop */
    let Some(model) = model else { return 0; };
    if model.is_empty() { return 0; }
    let name = model.to_lowercase();
    if name.contains("laptop") || name.contains("max-q") || name.contains("max-p") || name.contains("mobile") {
        return 2;
    }
    let desktop_models = [
        "gtx 1650", "gtx 1660",
        "rtx 2060", "rtx 2070", "rtx 2080",
        "rtx 3050", "rtx 3060", "rtx 3070", "rtx 3080", "rtx 3090",
        "rtx 4060", "rtx 4070", "rtx 4080", "rtx 4090",
        "rtx 5050", "rtx 5060", "rtx 5070", "rtx 5080", "rtx 5090",
    ];
    if desktop_models.iter().any(|m| name.contains(m)) { return 1; }
    0
}

#[no_mangle]
pub extern "C" fn sc_gpu_snapshot(out: *mut ScGpu) {
    if out.is_null() { return; }
    let remembered = unsafe { (*out).remembered_slots }.max(0);
    let mut s = ScGpu::empty();
    s.remembered_slots = remembered;
    let Some(temp) = sysctl_int("kern.nvgputemp") else {
        s.fan_slots_seen = remembered;
        unsafe { *out = s; }
        return;
    };
    s.loaded = 1;
    s.temp = temp as c_int;
    s.vram_temp = sysctl_int("kern.nvgpuvramtemp").unwrap_or(0) as c_int;
    s.power_mw = sysctl_int("kern.nvgpupower").unwrap_or(0) as c_int;
    s.inst_mw = sysctl_int("kern.nvgpuinstpower").unwrap_or(0) as c_int;
    s.tgp_mw = sysctl_int("kern.nvgputgp").unwrap_or(0) as c_int;
    s.limit_mw = sysctl_int("kern.nvgpupwrlimit").unwrap_or(0) as c_int;
    s.limit_req_mw = sysctl_int("kern.nvgpupwrlimit_req").unwrap_or(0) as c_int;
    s.fan_rpm = sysctl_int("kern.nvgpufan").unwrap_or(0) as c_int;
    s.fan_count = sysctl_int("kern.nvgpufancount").unwrap_or(0) as c_int;
    s.fan_max = sysctl_int("kern.nvgpufanmax").unwrap_or(3500) as c_int;

    let slots = s.fan_count.max(remembered).max(1).min(8);
    for i in 0..slots {
        if let Some(v) = sysctl_int(&format!("kern.nvgpufan{i}")) {
            if (s.fan_len as usize) < 8 {
                s.fans[s.fan_len as usize] = v as c_int;
                s.fan_len += 1;
            }
        }
    }
    if s.fan_len > 0 && (0..s.fan_len as usize).all(|i| s.fans[i] == 0) {
        s.fan_rpm = (0..s.fan_len as usize).map(|i| s.fans[i]).max().unwrap_or(0);
    }
    if s.fan_len == 0 && s.fan_rpm > 0 {
        s.fans[0] = s.fan_rpm;
        s.fan_len = 1;
    }

    let force_system_fans = std::env::var("SMCNVIDIA_FORCE_SYSTEM_FANS").map(|v| v == "1").unwrap_or(false);
    let card_has_own_fans = remembered > 0 || s.fan_count > 0;
    let identity = gpu_identity_value();
    let form = gpu_form(identity.as_ref().map(|id| id.name.as_str()));
    let laptop = sc_has_battery() != 0;
    let allow_system_fans = form == 2 || (form == 0 && laptop);
    if force_system_fans || (s.fan_count == 0 && !card_has_own_fans && allow_system_fans) {
        s.system_fan_len = smc_fans_into(&mut s.system_fans);
        s.fan_len = 0;
    }
    if s.fan_len == 0 && s.system_fan_len > 0 && s.fan_rpm == 0 {
        s.fan_rpm = s.system_fans[0].rpm;
    }
    if s.system_fan_len > 0 {
        s.fan_boost = sysctl_int("kern.msifanboost").unwrap_or(-1) as c_int;
    }
    s.fan_slots_seen = s.fan_count.max(remembered);

    s.gpc_mhz = sysctl_int("kern.nvggpcclk").unwrap_or(0) as c_int;
    s.dram_mhz = sysctl_int("kern.nvgdramclk").unwrap_or(0) as c_int;
    s.nvd_mhz = sysctl_int("kern.nvgnvdclk").unwrap_or(0) as c_int;
    s.util = (sysctl_int("kern.nvgutil").unwrap_or(0) / 100) as c_int;
    s.proc_util = sysctl_int("kern.nvgpuprocutil").unwrap_or(0) as c_int;
    s.proc_pid = sysctl_int("kern.nvgpuprocpid").unwrap_or(0) as c_int;
    for i in 0..5 {
        let pid = sysctl_int(&format!("kern.nvgpuprocpid{i}")).unwrap_or(0);
        let raw = sysctl_int(&format!("kern.nvgpuprocraw{i}"))
            .unwrap_or_else(|| sysctl_int(&format!("kern.nvgpuprocutil{i}")).unwrap_or(0) * 100);
        if pid > 0 && raw > 0 && (s.proc_len as usize) < 5 {
            s.procs[s.proc_len as usize] = ScProc { pid: pid as c_int, raw: raw as c_int };
            s.proc_len += 1;
        }
    }
    s.fb = (sysctl_int("kern.nvgutilfb").unwrap_or(0) / 100) as c_int;
    s.enc = (sysctl_int("kern.nvgutilenc").unwrap_or(0) / 100) as c_int;
    s.dec = (sysctl_int("kern.nvgutildec").unwrap_or(0) / 100) as c_int;
    s.jpg = (sysctl_int("kern.nvgutiljpg").unwrap_or(0) / 100) as c_int;
    s.ofa = (sysctl_int("kern.nvgutilofa").unwrap_or(0) / 100) as c_int;
    s.vram_used_mb = sysctl_int("kern.nvgvramused").unwrap_or(0) as c_int;
    s.vram_total_mb = sysctl_int("kern.nvgvramtotal").unwrap_or(0) as c_int;
    s.pstate = sysctl_int("kern.nvgpstate").unwrap_or(0) as c_int;
    if let Some(st) = sysctl_int("debug.nvrm_tgp_state") {
        s.tgp_present = 1;
        s.tgp_state = st as c_int;
        s.tgp_enable = sysctl_int("debug.nvrm_tgp_enable").unwrap_or(0) as c_int;
        s.tgp_ac = sysctl_int("debug.nvrm_tgp_ac").unwrap_or(-1) as c_int;
    }
    s.pcie_gen = sysctl_int("kern.nvgpupciegen").unwrap_or(0) as c_int;
    s.pcie_width = sysctl_int("kern.nvgpupciewidth").unwrap_or(0) as c_int;
    s.throttle = sysctl_int("kern.nvgputhrottle").unwrap_or(-1) as c_int;
    s.ecc_corr = sysctl_int("kern.nvgpuecccorr").unwrap_or(0) as c_int;
    s.ecc_uncorr = sysctl_int("kern.nvgpueccuncorr").unwrap_or(0) as c_int;
    s.bar1_total = sysctl_int("kern.nvgpubar1total").unwrap_or(0) as c_int;
    s.bar1_free = sysctl_int("kern.nvgpubar1free").unwrap_or(0) as c_int;
    if s.bar1_total == 0 { s.bar1_total = bar1_mb_value().unwrap_or(0); }
    if let Some(vbios) = sysctl_text("kern.nvgpuvbios") {
        s.has_vbios = 1;
        put_str(&mut s.vbios, &vbios);
    }
    if let Some(state) = sysctl_text("kern.nvgpustate") {
        put_str(&mut s.state, &state);
    }
    s.live = sysctl_int("kern.nvgpulive").unwrap_or(0) as c_int;
    s.poll = sysctl_int("kern.nvgpupoll").unwrap_or(0) as c_int;
    s.layout = sysctl_int("kern.nvgpulayout").unwrap_or(0) as c_int;
    unsafe { *out = s; }
}

// ---------------------------------------------------------------- threshold suggestion

/// Suggested match threshold from the pairwise similarity of the enrolled samples.
/// `vectors` points to `count` embeddings of 512 floats each. Returns 0.42 when there are fewer than two
/// samples. The closest pair (same person, different pose/light) minus a safety margin is the gap an
/// impostor has to stay below; the result is kept in the range 0.30...0.60.
fn suggest_threshold_from(vectors: &[f32], count: usize) -> f32 {
    if count < 2 || vectors.len() < count * 512 { return 0.42; }
    let mut minimum = f32::MAX;
    for i in 0..count {
        for j in (i + 1)..count {
            let a = &vectors[i * 512..(i + 1) * 512];
            let b = &vectors[j * 512..(j + 1) * 512];
            let score = cosine(a, b);
            if score < minimum { minimum = score; }
        }
    }
    if !minimum.is_finite() { return 0.42; }
    let suggested = (minimum - 0.12).clamp(0.30, 0.60);
    (suggested * 100.0).round() / 100.0
}

fn cosine(a: &[f32], b: &[f32]) -> f32 {
    let mut dot = 0.0f32;
    let mut na = 0.0f32;
    let mut nb = 0.0f32;
    for i in 0..a.len().min(b.len()) {
        dot += a[i] * b[i];
        na += a[i] * a[i];
        nb += b[i] * b[i];
    }
    if na == 0.0 || nb == 0.0 { return 0.0; }
    dot / (na.sqrt() * nb.sqrt())
}

#[no_mangle]
pub extern "C" fn sc_suggest_threshold(vectors: *const f32, count: i32) -> f32 {
    if vectors.is_null() || count < 2 { return 0.42; }
    let len = count as usize * 512;
    let slice = unsafe { std::slice::from_raw_parts(vectors, len) };
    suggest_threshold_from(slice, count as usize)
}

// ---------------------------------------------------------------- liveness (slight head movement)

struct LivenessState {
    base: Option<(f32, f32)>,
    moved: bool,
}

static LIVENESS: OnceLock<Mutex<LivenessState>> = OnceLock::new();

fn liveness_lock() -> &'static Mutex<LivenessState> {
    LIVENESS.get_or_init(|| Mutex::new(LivenessState { base: None, moved: false }))
}

/// Start a new scan.
#[no_mangle]
pub extern "C" fn sc_liveness_reset() {
    if let Ok(mut state) = liveness_lock().lock() {
        state.base = None;
        state.moved = false;
    }
}

/// Feed one frame's five landmarks (10 floats). Returns 1 once the head has moved enough since the first
/// frame of this scan (a yaw or pitch change that a still photo cannot produce).
#[no_mangle]
pub extern "C" fn sc_liveness_update(landmarks: *const f32, count: i32) -> c_int {
    if landmarks.is_null() || count < 10 { return 0; }
    let lm = unsafe { std::slice::from_raw_parts(landmarks, 10) };
    let lx = lm[0]; let ly = lm[1];
    let rx = lm[2]; let ry = lm[3];
    let nx = lm[4]; let ny = lm[5];
    let eye_dist = ((rx - lx).powi(2) + (ry - ly).powi(2)).sqrt();
    if eye_dist <= 4.0 { return 0; }
    let mid_x = (lx + rx) / 2.0;
    let mid_y = (ly + ry) / 2.0;
    let yaw = -(nx - mid_x) / eye_dist;
    let pitch = (ny - mid_y) / eye_dist - 0.57;
    let Ok(mut state) = liveness_lock().lock() else { return 0; };
    match state.base {
        None => state.base = Some((yaw, pitch)),
        Some((by, bp)) => {
            if (yaw - by).abs() >= 0.012 || (pitch - bp).abs() >= 0.010 || (yaw - by).abs() + (pitch - bp).abs() >= 0.018 {
                state.moved = true;
            }
        }
    }
    if state.moved { 1 } else { 0 }
}

// ---------------------------------------------------------------- diagnostics text

fn render_cpu_status(s: &ScCpuStatus, out: &mut String) {
    let brand = sc_buf_to_string(&s.brand);
    let profiles = ["normal", "boost", "safeguard"];
    let profile_name = if s.profile >= 0 && (s.profile as usize) < profiles.len() {
        profiles[s.profile as usize]
    } else { "—" };
    let _ = writeln!(out, "cpu: {brand}");
    let _ = writeln!(out, "plugin: {}{}", if s.plugin_loaded != 0 { "loaded" } else { "not loaded" },
                     if s.telemetry != 0 { " (telemetry)" } else { " (no telemetry: pre-0.7.0)" });
    let _ = writeln!(out, "temperature: {}", if s.temp >= 0 { format!("{} C", s.temp) } else { "n/a".to_string() });
    let _ = writeln!(out, "P peak: {}", if s.p_mhz > 0 { format!("{} MHz", s.p_mhz) } else { "n/a".to_string() });
    let _ = writeln!(out, "E peak: {}", if s.e_mhz > 0 { format!("{} MHz", s.e_mhz) } else { "n/a".to_string() });
    let pl = sc_buf_to_string(&s.pl_text);
    let _ = writeln!(out, "profile: {}{}", profile_name, if pl.is_empty() { String::new() } else { format!(" (PL {pl})") });
    let _ = writeln!(out, "ac: {}", if s.ac < 0 { "unknown" } else if s.ac > 0 { "mains" } else { "battery" });
    let _ = writeln!(out, "thermal safeguard: {}", if s.thermal != 0 { "on" } else { "off" });
    let _ = writeln!(out, "scheduler: mode {}{}{}{}", if s.mode >= 0 { s.mode.to_string() } else { "?".to_string() },
                     if s.strict != 0 { " strict-ok" } else { "" }, if s.smt != 0 { " smt" } else { "" }, "");
    let _ = writeln!(out, "masks: P {} E {}", sc_buf_to_string(&s.p_mask), sc_buf_to_string(&s.e_mask));
    let _ = writeln!(out, "profile control: {}", if s.writable != 0 { "available (debug.hc_profile)" } else { "unavailable" });
}

fn sc_buf_to_string(buf: &[c_char]) -> String {
    let bytes: Vec<u8> = buf.iter().take_while(|c| **c != 0).map(|c| *c as u8).collect();
    String::from_utf8_lossy(&bytes).to_string()
}

fn build_diagnostics() -> String {
    let mut out = String::new();
    let _ = writeln!(out, "=== SMCNvidiaGPUStatus diagnostics ===\n");
    let mut cpu = ScCpuStatus::empty();
    cpu_read_into(&mut cpu);
    render_cpu_status(&cpu, &mut out);

    out.push_str("\n=== system ===\n");
    let mut sys = ScSystem { cpu_load: 0.0, cpu_temp: -1, mem_used: 0, mem_total: 0, disk_free: 0,
                             disk_total: 0, net_down: 0.0, net_up: 0.0, battery: -1, charging: 0, uptime: 0.0 };
    sc_system_read(&mut sys);
    let _ = writeln!(out, "cpu load: {:.0} %", sys.cpu_load * 100.0);
    let _ = writeln!(out, "cpu temp: {}", if sys.cpu_temp >= 0 { format!("{} C", sys.cpu_temp) } else { "n/a".to_string() });
    let _ = writeln!(out, "memory: {} / {} MB", sys.mem_used / 1_048_576, sys.mem_total / 1_048_576);
    let _ = writeln!(out, "disk: {} free of {} MB", sys.disk_free / 1_048_576, sys.disk_total / 1_048_576);
    let _ = writeln!(out, "battery: {} %{}", sys.battery, if sys.charging != 0 { " (charging)" } else { "" });
    let _ = writeln!(out, "uptime: {:.0} s", sys.uptime);

    out.push_str("\n=== gpu ===\n");
    let mut gpu = ScGpu::empty();
    gpu.remembered_slots = 0;
    sc_gpu_snapshot(&mut gpu);
    let _ = writeln!(out, "loaded: {}", gpu.loaded != 0);
    if gpu.loaded != 0 {
        let _ = writeln!(out, "temperature: {} C, vram temp: {} C", gpu.temp, gpu.vram_temp);
        let _ = writeln!(out, "power: {} mW, limit: {} mW", gpu.power_mw, gpu.limit_mw);
        let _ = writeln!(out, "clocks: gpc {} MHz, dram {} MHz, nvd {} MHz", gpu.gpc_mhz, gpu.dram_mhz, gpu.nvd_mhz);
        let _ = writeln!(out, "util: {} %, vram: {} / {} MB, pstate: {}", gpu.util, gpu.vram_used_mb, gpu.vram_total_mb, gpu.pstate);
        let _ = writeln!(out, "fan: {} rpm (max {}), pcie gen {} x{}", gpu.fan_rpm, gpu.fan_max, gpu.pcie_gen, gpu.pcie_width);
        let _ = writeln!(out, "throttle: {}, ecc: {} corr / {} uncorr", gpu.throttle, gpu.ecc_corr, gpu.ecc_uncorr);
        let _ = writeln!(out, "bar1: {} MB, state: {}", gpu.bar1_total, sc_buf_to_string(&gpu.state));
    }
    let mut identity = ScGpuIdentity { has: 0, is_thunderbolt: 0, vram_mb: 0, name: [0; 128], slot: [0; 32], address: [0; 32] };
    sc_gpu_identity(&mut identity);
    if identity.has != 0 {
        let _ = writeln!(out, "gpu: {} | {} {} | vram {} MB | thunderbolt: {}",
                         sc_buf_to_string(&identity.name), sc_buf_to_string(&identity.slot),
                         sc_buf_to_string(&identity.address), identity.vram_mb, identity.is_thunderbolt != 0);
    }

    out.push_str("\n=== face unlock log (tail) ===\n");
    if let Ok(home) = std::env::var("HOME") {
        let path = format!("{home}/Library/Application Support/SMCNvidiaGPUStatus/face-unlock.log");
        if let Ok(text) = std::fs::read_to_string(&path) {
            let lines: Vec<&str> = text.lines().collect();
            let start = lines.len().saturating_sub(120);
            for line in &lines[start..] { let _ = writeln!(out, "{line}"); }
        } else {
            out.push_str("(no log yet)\n");
        }
    }
    out
}

/// Writes the diagnostics report into `buf` (null-terminated) and returns the full length in bytes
/// including the terminator. Call with a null buffer to get the required size.
#[no_mangle]
pub extern "C" fn sc_diagnostics(buf: *mut c_char, len: i32) -> i32 {
    let text = build_diagnostics();
    let bytes = text.as_bytes();
    let needed = bytes.len() as i32 + 1;
    if !buf.is_null() && len > 0 {
        let cap = (len as usize).saturating_sub(1);
        let n = bytes.len().min(cap);
        unsafe {
            std::ptr::copy_nonoverlapping(bytes.as_ptr(), buf as *mut u8, n);
            *buf.add(n) = 0;
        }
    }
    needed
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn telemetry_line_parses_all_fields() {
        let mut s = ScCpuStatus::empty();
        parse_telemetry("temp 63 C | P 4300 MHz | E 2900 MHz | profile 1 | pl 70/95 W | ac 1 | thermal on", &mut s);
        assert_eq!(s.temp, 63);
        assert_eq!(s.p_mhz, 4300);
        assert_eq!(s.e_mhz, 2900);
        assert_eq!(s.profile, 1);
        assert_eq!(sc_buf_to_string(&s.pl_text), "70/95 W");
        assert_eq!(s.ac, 1);
        assert_eq!(s.thermal, 1);
        assert_eq!(s.telemetry, 1);
    }

    #[test]
    fn telemetry_handles_battery_and_negative_temp() {
        let mut s = ScCpuStatus::empty();
        parse_telemetry("temp -5 C | profile 2 | ac 0 | thermal off", &mut s);
        assert_eq!(s.temp, -5);
        assert_eq!(s.ac, 0);
        assert_eq!(s.thermal, 0);
    }

    #[test]
    fn scheduler_tokens_are_extracted() {
        let stat = "mode 2 strict-ok smt | P 0xfff E 0xf000";
        assert_eq!(token_after(stat, "mode"), Some("2"));
        assert_eq!(token_after(stat, "P"), Some("0xfff"));
        assert_eq!(token_after(stat, "E"), Some("0xf000"));
    }

    #[test]
    fn bar1_size_parses_from_bars_string() {
        let bars = "bar0@0x10:0x74000000+0x1000000 bar1@0x14:0x7c00000000+0x200000000";
        assert_eq!(bar1_from_bars(bars), Some(8192));
        assert_eq!(bar1_from_bars("bar0@0x0:0x1000+0x1000"), None);
    }

    #[test]
    fn gpu_form_classifies_models() {
        assert_eq!(gpu_form(Some("NVIDIA GeForce RTX 4060 Laptop GPU")), 2);
        assert_eq!(gpu_form(Some("NVIDIA GeForce RTX 4060")), 1);
        assert_eq!(gpu_form(Some("Unknown part")), 0);
    }

    #[test]
    fn disk_reading_is_positive() {
        let (free, total) = disk();
        assert!(free > 0 && total > free);
    }

    #[test]
    fn threshold_suggestion_uses_closest_pair() {
        let v = |seed: f32| -> Vec<f32> {
            let mut out = vec![0.0f32; 512];
            out[0] = 1.0; out[1] = seed; out[2] = 0.1;
            out
        };
        let mut flat = Vec::new();
        flat.extend(v(0.0)); flat.extend(v(0.05)); flat.extend(v(0.5));
        let suggested = suggest_threshold_from(&flat, 3);
        assert!(suggested >= 0.30 && suggested <= 0.60, "suggested {suggested}");
        assert_eq!(suggest_threshold_from(&flat, 1), 0.42);
    }
}

// ---------------------------------------------------------------- PAM server (Unix socket)

use std::io::{Read, Write};
use std::os::unix::io::AsRawFd;
use std::os::unix::net::{UnixListener, UnixStream};
use std::os::unix::fs::PermissionsExt;
use std::sync::atomic::{AtomicBool, Ordering};

type PamCallback = extern "C" fn(c_int, *mut c_void) -> c_int;

static PAM_RUNNING: AtomicBool = AtomicBool::new(false);
static PAM_THREAD_DONE: AtomicBool = AtomicBool::new(true);
static PAM_CALLBACK: OnceLock<Mutex<Option<(PamCallback, usize)>>> = OnceLock::new();

extern "C" {
    fn getsockopt(fd: c_int, level: c_int, name: c_int, val: *mut c_void, len: *mut u32) -> c_int;
}

#[repr(C)]
struct XuCred {
    cr_version: u32,
    cr_uid: u32,
    cr_ngroups: i16,
    cr_groups: [u32; 16],
}

fn peer_uid(stream: &UnixStream) -> Option<u32> {
    let mut cred = XuCred { cr_version: 0, cr_uid: u32::MAX, cr_ngroups: 0, cr_groups: [0; 16] };
    let mut len = std::mem::size_of::<XuCred>() as u32;
    let rc = unsafe {
        getsockopt(stream.as_raw_fd(), 0 /* SOL_LOCAL */, 1 /* LOCAL_PEERCRED */,
                   &mut cred as *mut XuCred as *mut c_void, &mut len)
    };
    if rc == 0 { Some(cred.cr_uid) } else { None }
}

fn handle_pam_client(mut stream: UnixStream, my_uid: u32) {
    let _ = stream.set_read_timeout(Some(std::time::Duration::from_secs(2)));
    let _ = stream.set_write_timeout(Some(std::time::Duration::from_secs(8)));
    match peer_uid(&stream) {
        Some(uid) if uid == my_uid || uid == 0 => {}
        _ => return,
    }
    let mut buf = [0u8; 64];
    let count = match stream.read(&mut buf) {
        Ok(n) if n > 0 => n,
        _ => return,
    };
    let request = String::from_utf8_lossy(&buf[..count]).trim().to_string();
    if request != format!("AUTH {my_uid}") {
        let _ = stream.write_all(b"NO\n");
        return;
    }
    let approved = match PAM_CALLBACK.get().and_then(|m| m.lock().ok().map(|g| *g)) {
        Some(Some((cb, ctx))) => cb(my_uid as c_int, ctx as *mut c_void) != 0,
        _ => false,
    };
    let _ = stream.write_all(if approved { b"OK\n" } else { b"NO\n" });
}

/// Start the sudo approval socket. `cb(uid, ctx)` runs on a server thread and must return 1 for yes.
#[no_mangle]
pub extern "C" fn sc_pam_server_start(path: *const c_char, cb: Option<PamCallback>, ctx: *mut c_void) -> c_int {
    if path.is_null() { return 0; }
    let Some(callback) = cb else { return 0; };
    let path = unsafe { CStr::from_ptr(path) }.to_string_lossy().to_string();
    sc_pam_server_stop();
    /* Wait for the old accept thread to exit (it removes the old socket on the way out). A fixed sleep
     * could be shorter than the thread's scheduling delay and let it delete the new socket after bind. */
    for _ in 0..100 {
        if PAM_THREAD_DONE.load(Ordering::SeqCst) { break; }
        std::thread::sleep(std::time::Duration::from_millis(5));
    }
    let _ = std::fs::remove_file(&path);
    let listener = match UnixListener::bind(&path) { Ok(l) => l, Err(_) => return 0 };
    let _ = std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o600));
    if listener.set_nonblocking(true).is_err() { let _ = std::fs::remove_file(&path); return 0; }
    if PAM_CALLBACK.get().is_none() { let _ = PAM_CALLBACK.set(Mutex::new(None)); }
    if let Some(lock) = PAM_CALLBACK.get() {
        if let Ok(mut guard) = lock.lock() { *guard = Some((callback, ctx as usize)); }
    }
    let thread_path = path.clone();
    PAM_RUNNING.store(true, Ordering::SeqCst);
    PAM_THREAD_DONE.store(false, Ordering::SeqCst);
    if let Err(_) = std::thread::Builder::new().name("pam-face-server".into()).spawn(move || {
        let my_uid = unsafe { getuid() };
        while PAM_RUNNING.load(Ordering::SeqCst) {
            match listener.accept() {
                Ok((stream, _)) => {
                    let _ = stream.set_nonblocking(false);
                    handle_pam_client(stream, my_uid);
                }
                Err(e) if e.kind() == std::io::ErrorKind::WouldBlock => {
                    std::thread::sleep(std::time::Duration::from_millis(30));
                }
                Err(_) => std::thread::sleep(std::time::Duration::from_millis(30)),
            }
        }
        let _ = std::fs::remove_file(&thread_path);
        PAM_THREAD_DONE.store(true, Ordering::SeqCst);
    }) {
        PAM_RUNNING.store(false, Ordering::SeqCst);
        PAM_THREAD_DONE.store(true, Ordering::SeqCst);
        let _ = std::fs::remove_file(&path);
        return 0;
    }
    /* Small wait so the listener is accepting before the caller reports success. */
    std::thread::sleep(std::time::Duration::from_millis(10));
    1
}

#[no_mangle]
pub extern "C" fn sc_pam_server_stop() {
    PAM_RUNNING.store(false, Ordering::SeqCst);
    if let Some(lock) = PAM_CALLBACK.get() {
        if let Ok(mut guard) = lock.lock() { *guard = None; }
    }
}

#[no_mangle]
pub extern "C" fn sc_pam_server_listening() -> c_int {
    if PAM_RUNNING.load(Ordering::SeqCst) { 1 } else { 0 }
}

extern "C" {
    fn getuid() -> u32;
    fn flock(fd: c_int, op: c_int) -> c_int;
}

// ---------------------------------------------------------------- instance lock

static LOCK_FILE: OnceLock<Mutex<Option<std::fs::File>>> = OnceLock::new();

/// Take the single-instance flock for this app. Returns 1 when claimed, 0 when another copy holds it.
#[no_mangle]
pub extern "C" fn sc_instance_lock_claim() -> c_int {
    let Ok(home) = std::env::var("HOME") else { return 1; };
    let dir = format!("{home}/Library/Application Support/SMCNvidiaGPUStatus");
    let _ = std::fs::create_dir_all(&dir);
    let path = format!("{dir}/instance.lock");
    let file = match std::fs::OpenOptions::new().create(true).read(true).write(true).open(&path) {
        Ok(f) => f,
        Err(_) => return 1,
    };
    let rc = unsafe { flock(file.as_raw_fd(), 2 /* LOCK_EX */ | 4 /* LOCK_NB */) };
    if rc != 0 { return 0; }
    let lock = LOCK_FILE.get_or_init(|| Mutex::new(None));
    if let Ok(mut guard) = lock.lock() { *guard = Some(file); }
    1
}

// ---------------------------------------------------------------- login item

const LOGIN_LABEL: &str = "com.nullmoth.smcngpustatus";

fn launchctl(args: &[&str]) -> String {
    match std::process::Command::new("/bin/launchctl").args(args).output() {
        Ok(out) => String::from_utf8_lossy(&out.stdout).to_string() + &String::from_utf8_lossy(&out.stderr),
        Err(_) => String::new(),
    }
}

fn login_plist_path() -> Option<String> {
    let home = std::env::var("HOME").ok()?;
    Some(format!("{home}/Library/LaunchAgents/{LOGIN_LABEL}.plist"))
}

fn login_is_disabled() -> bool {
    let out = launchctl(&["print-disabled", &format!("gui/{}", unsafe { getuid() })]);
    for line in out.lines() {
        if line.contains(LOGIN_LABEL) { return line.contains("disabled"); }
    }
    false
}

#[no_mangle]
pub extern "C" fn sc_login_enabled(exe: *const c_char) -> c_int {
    let Some(path) = login_plist_path() else { return 0; };
    if !std::path::Path::new(&path).exists() { return 0; }
    if login_is_disabled() { return 0; }
    if exe.is_null() { return 1; }
    let exe = unsafe { CStr::from_ptr(exe) }.to_string_lossy().to_string();
    match std::fs::read_to_string(&path) {
        Ok(text) => if text.contains(&exe) { 1 } else { 0 },
        Err(_) => 0,
    }
}

#[no_mangle]
pub extern "C" fn sc_login_enable(exe: *const c_char) -> c_int {
    if exe.is_null() { return 0; }
    let exe = unsafe { CStr::from_ptr(exe) }.to_string_lossy().to_string();
    let Some(path) = login_plist_path() else { return 0; };
    if let Some(parent) = std::path::Path::new(&path).parent() {
        let _ = std::fs::create_dir_all(parent);
    }
    let escaped = exe.replace('&', "&amp;").replace('<', "&lt;").replace('>', "&gt;");
    let xml = format!(r#"<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>Label</key>
	<string>{LOGIN_LABEL}</string>
	<key>ProgramArguments</key>
	<array>
		<string>{escaped}</string>
	</array>
	<key>RunAtLoad</key>
	<true/>
	<key>LimitLoadToSessionType</key>
	<string>Aqua</string>
	<key>ProcessType</key>
	<string>Interactive</string>
</dict>
</plist>
"#);
    if std::fs::write(&path, xml).is_err() { return 0; }
    let uid = unsafe { getuid() };
    let _ = launchctl(&["enable", &format!("gui/{uid}/{LOGIN_LABEL}")]);
    let _ = launchctl(&["bootout", &format!("gui/{uid}/{LOGIN_LABEL}")]);
    let result = launchctl(&["bootstrap", &format!("gui/{uid}"), &path]);
    if result.contains("error") || result.contains("failed") {
        let _ = launchctl(&["load", "-w", &path]);
    }
    match std::ffi::CString::new(exe) {
        Ok(c) => sc_login_enabled(c.as_ptr()),
        Err(_) => 0,
    }
}

#[no_mangle]
pub extern "C" fn sc_login_disable() {
    let uid = unsafe { getuid() };
    let _ = launchctl(&["bootout", &format!("gui/{uid}/{LOGIN_LABEL}")]);
    let _ = launchctl(&["disable", &format!("gui/{uid}/{LOGIN_LABEL}")]);
    if let Some(path) = login_plist_path() { let _ = std::fs::remove_file(path); }
}

#[no_mangle]
pub extern "C" fn sc_login_repair(exe: *const c_char) -> c_int {
    let Some(path) = login_plist_path() else { return 0; };
    if !std::path::Path::new(&path).exists() { return 0; }
    if sc_login_enabled(exe) != 0 { return 0; }
    sc_login_enable(exe)
}

// ---------------------------------------------------------------- enrollment pose (landmarks)

/// Head yaw and pitch from the five landmarks (left eye, right eye, nose, mouth corners).
#[no_mangle]
pub extern "C" fn sc_head_pose(landmarks: *const f32, count: c_int, out_yaw: *mut f32, out_pitch: *mut f32) -> c_int {
    if landmarks.is_null() || count < 10 { return 0; }
    let lm = unsafe { std::slice::from_raw_parts(landmarks, 10) };
    let lx = lm[0]; let ly = lm[1];
    let rx = lm[2]; let ry = lm[3];
    let nx = lm[4]; let ny = lm[5];
    let eye_dist = ((rx - lx).powi(2) + (ry - ly).powi(2)).sqrt();
    if eye_dist <= 4.0 { return 0; }
    let mid_x = (lx + rx) / 2.0;
    let mid_y = (ly + ry) / 2.0;
    let yaw = -(nx - mid_x) / eye_dist;
    let pitch = (ny - mid_y) / eye_dist - 0.57;
    if !out_yaw.is_null() { unsafe { *out_yaw = yaw; } }
    if !out_pitch.is_null() { unsafe { *out_pitch = pitch; } }
    1
}

/// Whether a live yaw/pitch matches the target pose (-1 left/up, 0 centre, +1 right/down).
#[no_mangle]
pub extern "C" fn sc_pose_matches(yaw: f32, pitch: f32, target_yaw: c_int, target_pitch: c_int) -> c_int {
    let yaw_t = 0.085f32;
    let pitch_t = 0.065f32;
    if target_yaw == 0 && yaw.abs() > yaw_t { return 0; }
    if target_yaw < 0 && yaw > -yaw_t { return 0; }
    if target_yaw > 0 && yaw < yaw_t { return 0; }
    if target_pitch == 0 && pitch.abs() > pitch_t { return 0; }
    if target_pitch < 0 && pitch > -pitch_t { return 0; }
    if target_pitch > 0 && pitch < pitch_t { return 0; }
    1

}

#[cfg(test)]
mod rust_ports_tests {
    use super::*;

    extern "C" fn test_approve(_uid: c_int, _ctx: *mut c_void) -> c_int { 1 }

    #[test]
    fn pam_server_answers_ok_for_owner() {
        let path = format!("/tmp/sc-test-pam-{}.sock", std::process::id());
        let cpath = std::ffi::CString::new(path.clone()).unwrap();
        assert_eq!(sc_pam_server_start(cpath.as_ptr(), Some(test_approve), std::ptr::null_mut()), 1);
        assert_eq!(sc_pam_server_listening(), 1);
        let mut stream = UnixStream::connect(&path).unwrap();
        stream.set_read_timeout(Some(std::time::Duration::from_secs(3))).unwrap();
        stream.write_all(format!("AUTH {}\n", unsafe { getuid() }).as_bytes()).unwrap();
        let mut buf = [0u8; 16];
        let n = stream.read(&mut buf).unwrap();
        assert_eq!(&buf[..n], b"OK\n");
        sc_pam_server_stop();
        std::thread::sleep(std::time::Duration::from_millis(80));
        assert!(!std::path::Path::new(&path).exists());
    }

    #[test]
    fn pose_matches_targets() {
        let mut yaw = 0f32; let mut pitch = 0f32;
        let lm: [f32; 10] = [100.0, 100.0, 160.0, 100.0, 130.0, 130.0, 120.0, 160.0, 140.0, 160.0];
        assert_eq!(sc_head_pose(lm.as_ptr(), 10, &mut yaw, &mut pitch), 1);
        assert!(yaw.abs() < 0.001);
        assert_eq!(sc_pose_matches(0.0, 0.0, 0, 0), 1);
        assert_eq!(sc_pose_matches(0.2, 0.0, 0, 0), 0);
        assert_eq!(sc_pose_matches(0.2, 0.0, 1, 0), 1);
        assert_eq!(sc_pose_matches(-0.2, 0.0, -1, 0), 1);
    }

}
