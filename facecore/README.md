# facecore — face detector and recognizer (Rust)

Core of the Face Unlock feature in the SMCNvidiaGPUStatus app. It is written in Rust, runs on the CPU
through ONNX Runtime, and is built as a static library `libfacecore.a` plus a test CLI `facecore-cli`.

## Contents

| File | Function |
|---|---|
| `src/lib.rs` | `FaceEngine`: detection (SCRFD), 5-point alignment to the ArcFace template, 512-float embedding, cosine similarity |
| `src/main.rs` | CLI: `embed` (measure speed) and `verify` (compare two photos) |
| `models/` | ONNX models from the InsightFace buffalo pack (see below) |
| `vendor/onnxruntime/` | `libonnxruntime.1.22.0.dylib` for Intel macOS (loaded at run time) |

## Models

| File | Pack | Size | Notes |
|---|---|---|---|
| `det_500m.onnx` | buffalo_sc | 2.5 MB | fast detector (used by the app) |
| `w600k_mbf.onnx` | buffalo_sc | 13 MB | fast embedder (used by the app) |
| `det_10g.onnx` | buffalo_l | 17 MB | large detector (higher accuracy) |
| `w600k_r50.onnx` | buffalo_l | 174 MB | R50 embedder (higher accuracy, slower) |

The models come from the InsightFace buffalo pack (research/non-commercial licence; fine for personal
use). The models used by the app (`det_500m.onnx`, `w600k_mbf.onnx`) and the ONNX Runtime dylib are
included in the repository. The large `buffalo_l` models (`det_10g.onnx`, `w600k_r50.onnx`) are not
committed; download them into `models/` if you want to use them.

## Why ONNX Runtime 1.22 and `ort` rc.10

- Microsoft stopped publishing ONNX Runtime builds for Intel macOS after 1.23.0, so dylib `1.22.0` is
  vendored in `vendor/onnxruntime/` and loaded at run time (`load-dynamic`).
- `ort` 2.0.0-rc.10 matches ORT 1.22 (ORT_API_VERSION 22). rc.15 requires ORT ≥ 1.31.

## Measured on this laptop (i7-13620H, macOS 26.7.3, CPU only, 8 threads)

| Detector + embedder | Detection | Embedding | Per frame |
|---|---|---|---|
| det_10g + w600k_r50 | 229 ms | 218 ms | 447 ms (~2 fps) |
| det_500m + w600k_r50 | 45 ms | 181 ms | 226 ms (~4.4 fps) |
| **det_500m + w600k_mbf** | **44 ms** | **20 ms** | **64 ms (~16 fps)** |

Model load time: 0.17 s for the fast pack, ~0.9 s for the R50 pack.

Tested device: MSI Katana 15 B13VFK (MS-1585), Intel Core i7-13620H, 16 GB DDR5-5200, NVIDIA RTX 4060
Laptop 8 GB, macOS 26.7.3 (25G342).

## CLI usage

```sh
cd src/facecore
export ORT_DYLIB_PATH="$PWD/vendor/onnxruntime/libonnxruntime.1.22.0.dylib"
cargo build --release

# measure speed (fast pack)
FACECORE_THREADS=8 FACECORE_DET=det_500m.onnx FACECORE_REC=w600k_mbf.onnx \
  ./target/release/facecore-cli embed models /path/photo.jpg 10

# compare two photos
FACECORE_THREADS=8 FACECORE_DET=det_500m.onnx FACECORE_REC=w600k_mbf.onnx \
  ./target/release/facecore-cli verify models a.jpg b.jpg
```

`embed` prints the mean and minimum time for each stage. `verify` prints the cosine similarity
(≥ 0.45 is treated as the same person).

Environment variables: `FACECORE_DET`, `FACECORE_REC` (model file names), `FACECORE_THREADS`.

## Technical notes

- Detector input 640×640 (RGB, (x−127.5)/128), three strides (8/16/32), 2 anchors per cell, NMS 0.4.
- Embedder input 112×112, similarity transform (Umeyama) alignment to the 5-point ArcFace template.
- Embeddings are L2-normalized.
- `ort` load-dynamic crashes when unloading at process exit (a C++ mutex is destroyed), so the CLI
  exits via `_exit`. In the app, the session must stay alive until the process ends.
