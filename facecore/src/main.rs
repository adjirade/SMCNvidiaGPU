//! facecore-cli — measure and check the face pipeline from a terminal.
//!
//!     facecore-cli embed  <models-dir> <image> [repeat]
//!     facecore-cli verify <models-dir> <image-a> <image-b>
//!
//! `embed` prints the detector and embedder times, so the speed on this machine is a number, not a guess.

use anyhow::{anyhow, Result};
use facecore::{cosine, load_rgb, FaceEngine};
use std::time::Instant;

fn main() -> Result<()> {
    let args: Vec<String> = std::env::args().collect();
    if args.len() < 4 {
        eprintln!("usage: facecore-cli embed <models-dir> <image> [repeat]");
        eprintln!("       facecore-cli verify <models-dir> <image-a> <image-b>");
        std::process::exit(2);
    }
    let command = args[1].as_str();
    let models = &args[2];
    /* Model files can be swapped from the environment, so one build measures every pack. */
    let det_name = std::env::var("FACECORE_DET").unwrap_or_else(|_| "det_10g.onnx".into());
    let rec_name = std::env::var("FACECORE_REC").unwrap_or_else(|_| "w600k_r50.onnx".into());
    let det = format!("{models}/{det_name}");
    let rec = format!("{models}/{rec_name}");

    let threads: usize = std::env::var("FACECORE_THREADS").ok().and_then(|v| v.parse().ok())
        .unwrap_or_else(|| std::thread::available_parallelism().map(|n| n.get()).unwrap_or(4));
    let started = Instant::now();
    let mut engine = FaceEngine::new(&det, &rec, threads)?;
    println!("models loaded in {} ms ({} threads)", started.elapsed().as_millis(), engine.threads());

    match command {
        "embed" => {
            let image = load_rgb(&args[3])?;
            let repeat: usize = args.get(4).and_then(|v| v.parse().ok()).unwrap_or(1);
            println!("image {}×{}", image.width(), image.height());

            let mut detect_ms = Vec::new();
            let mut embed_ms = Vec::new();
            let mut last = None;
            for _ in 0..repeat {
                let t0 = Instant::now();
                let faces = engine.detect(&image)?;
                detect_ms.push(t0.elapsed().as_secs_f64() * 1000.0);
                let Some(face) = faces.into_iter().next() else {
                    println!("no face found");
                    return Ok(());
                };
                let t1 = Instant::now();
                let vector = engine.embed(&image, &face)?;
                embed_ms.push(t1.elapsed().as_secs_f64() * 1000.0);
                last = Some((face, vector));
            }

            let (face, vector) = last.ok_or_else(|| anyhow!("no run"))?;
            println!(
                "face: score {:.3} box {:.0},{:.0} {:.0}×{:.0}",
                face.score, face.x1, face.y1, face.width(), face.height()
            );
            println!("detect: {} runs, avg {:.1} ms, min {:.1} ms", detect_ms.len(), mean(&detect_ms), min(&detect_ms));
            println!("embed:  {} runs, avg {:.1} ms, min {:.1} ms", embed_ms.len(), mean(&embed_ms), min(&embed_ms));
            println!("total per frame: {:.1} ms (≈{:.0} fps)", mean(&detect_ms) + mean(&embed_ms),
                     1000.0 / (mean(&detect_ms) + mean(&embed_ms)).max(0.001));
            println!("embedding: {} numbers, first {:.3} {:.3} {:.3}", vector.len(), vector[0], vector[1], vector[2]);
        }
        "verify" => {
            let a = load_rgb(&args[3])?;
            let b = load_rgb(&args[4])?;
            let (_, va) = engine.embed_largest(&a)?.ok_or_else(|| anyhow!("no face in {}", args[3]))?;
            let (_, vb) = engine.embed_largest(&b)?.ok_or_else(|| anyhow!("no face in {}", args[4]))?;
            let score = cosine(&va, &vb);
            println!("cosine {:.4} → {}", score, if score >= 0.45 { "same person" } else { "different" });
        }
        other => return Err(anyhow!("unknown command {other}")),
    }
    /* ONNX Runtime's tear-down crashes on exit in this load-dynamic build (a static mutex is destroyed
     * while the library is being unloaded). `_exit` skips the atexit handlers and leaves the library alone. */
    unsafe { libc::_exit(0) };
}

fn mean(values: &[f64]) -> f64 {
    if values.is_empty() { 0.0 } else { values.iter().sum::<f64>() / values.len() as f64 }
}

fn min(values: &[f64]) -> f64 {
    values.iter().cloned().fold(f64::INFINITY, f64::min)
}
