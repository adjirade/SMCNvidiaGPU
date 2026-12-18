//! C ABI for the Swift app: init ONNX Runtime from the bundled dylib, run detection + embedding on a
//! camera frame, compare embeddings. Nothing panics across the boundary; errors come back as codes.

use crate::{cosine, FaceEngine};
use image::RgbImage;
use std::ffi::CStr;
use std::os::raw::{c_char, c_int};
use std::sync::Once;

static INIT: Once = Once::new();

fn cstr<'a>(pointer: *const c_char) -> Option<&'a str> {
    if pointer.is_null() { return None }
    unsafe { CStr::from_ptr(pointer) }.to_str().ok()
}

/// Point ONNX Runtime at the dylib inside the app bundle. Call once before `fc_engine_new`.
/// Returns 0 on success, -1 on a bad path or a failed load.
#[no_mangle]
pub extern "C" fn fc_init(dylib_path: *const c_char) -> c_int {
    let Some(path) = cstr(dylib_path) else { return -1 };
    let mut okay = 0;
    INIT.call_once(|| {
        match ort::init_from(path).with_name("facecore").commit() {
            Ok(_) => okay = 0,
            Err(_) => okay = -1,
        }
    });
    okay
}

/// Load the detector and embedder. Returns null on failure (the caller frees with `fc_engine_free`).
#[no_mangle]
pub extern "C" fn fc_engine_new(
    detector_path: *const c_char,
    embedder_path: *const c_char,
    threads: u32,
) -> *mut FaceEngine {
    let (Some(det), Some(rec)) = (cstr(detector_path), cstr(embedder_path)) else {
        return std::ptr::null_mut();
    };
    let threads = threads.max(1) as usize;
    match FaceEngine::new(det, rec, threads) {
        Ok(engine) => Box::into_raw(Box::new(engine)),
        Err(_) => std::ptr::null_mut(),
    }
}

/// Free an engine made by `fc_engine_new`.
#[no_mangle]
pub extern "C" fn fc_engine_free(engine: *mut FaceEngine) {
    if !engine.is_null() {
        unsafe { drop(Box::from_raw(engine)) };
    }
}

/// Detect the largest face in one BGRA camera frame and write its 512-number embedding to `out`
/// (L2 normalised). `out_score` and `out_box` may be null.
///
/// Returns 1 when a face was embedded, 0 when no face was found, -1 on error.
#[no_mangle]
pub extern "C" fn fc_embed_largest(
    engine: *mut FaceEngine,
    bgra: *const u8,
    width: u32,
    height: u32,
    bytes_per_row: u32,
    out: *mut f32,
    out_len: u32,
    out_score: *mut f32,
    out_box: *mut f32,
    out_landmarks: *mut f32,
) -> c_int {
    if engine.is_null() || bgra.is_null() || out.is_null() || out_len < 512 || width == 0 || height == 0 {
        return -1;
    }
    let engine = unsafe { &mut *engine };
    let stride = bytes_per_row.max(width * 4) as usize;

    /* BGRA with a row stride → packed RGB, the layout the models expect. */
    let mut rgb = vec![0u8; (width * height * 3) as usize];
    for y in 0..height as usize {
        let row = unsafe { std::slice::from_raw_parts(bgra.add(y * stride), (width * 4) as usize) };
        for x in 0..width as usize {
            let p = &row[x * 4..x * 4 + 4];
            let at = (y * width as usize + x) * 3;
            rgb[at] = p[2];
            rgb[at + 1] = p[1];
            rgb[at + 2] = p[0];
        }
    }
    let Some(image) = RgbImage::from_raw(width, height, rgb) else { return -1 };

    match engine.embed_largest(&image) {
        Ok(Some((face, vector))) => {
            let n = 512;
            unsafe { std::ptr::copy_nonoverlapping(vector.as_ptr(), out, n) };
            if !out_score.is_null() { unsafe { *out_score = face.score } }
            if !out_box.is_null() {
                let box_out = [face.x1, face.y1, face.x2, face.y2];
                unsafe { std::ptr::copy_nonoverlapping(box_out.as_ptr(), out_box, 4) };
            }
            if !out_landmarks.is_null() {
                let mut lm = [0f32; 10];
                for k in 0..5 {
                    lm[k * 2] = face.landmarks[k][0];
                    lm[k * 2 + 1] = face.landmarks[k][1];
                }
                unsafe { std::ptr::copy_nonoverlapping(lm.as_ptr(), out_landmarks, 10) };
            }
            1
        }
        Ok(None) => 0,
        Err(_) => -1,
    }
}

/// Cosine similarity of two embeddings of the same length.
#[no_mangle]
pub extern "C" fn fc_cosine(a: *const f32, b: *const f32, len: u32) -> f32 {
    if a.is_null() || b.is_null() || len == 0 {
        return 0.0;
    }
    let a = unsafe { std::slice::from_raw_parts(a, len as usize) };
    let b = unsafe { std::slice::from_raw_parts(b, len as usize) };
    cosine(a, b)
}
