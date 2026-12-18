# facecore — pendeteksi dan pengenal wajah (Rust)

Inti untuk fitur buka layar kunci dengan wajah di app SMCNvidiaGPUStatus. Ditulis Rust, jalan di CPU
lewat ONNX Runtime, dan dibuild sebagai `libfacecore.a` (static lib) plus CLI uji `facecore-cli`.

## Isi

| Berkas | Fungsi |
|---|---|
| `src/lib.rs` | `FaceEngine`: deteksi (SCRFD), align 5 titik ke template ArcFace, embedding 512 angka, cosine |
| `src/main.rs` | CLI: `embed` (ukur kecepatan) dan `verify` (nilai kemiripan dua foto) |
| `models/` | Model ONNX dari InsightFace buffalo (lihat di bawah) |
| `vendor/onnxruntime/` | `libonnxruntime.1.22.0.dylib` untuk macOS Intel (dimuat saat run time) |

## Model

| Berkas | Paket | Ukuran | Catatan |
|---|---|---|---|
| `det_500m.onnx` | buffalo_sc | 2,5 MB | detektor cepat (dipakai) |
| `w600k_mbf.onnx` | buffalo_sc | 13 MB | embedding cepat (dipakai) |
| `det_10g.onnx` | buffalo_l | 17 MB | detektor besar (akurasi lebih tinggi) |
| `w600k_r50.onnx` | buffalo_l | 174 MB | embedding R50 (akurasi lebih tinggi, lebih lambat) |

Model berasal dari paket InsightFace buffalo (lisensi riset/non-komersial). Untuk pemakaian pribadi aman.
Model yang dipakai app (`det_500m.onnx`, `w600k_mbf.onnx`) dan dylib ONNX Runtime ikut di repositori.
Model besar `buffalo_l` (`det_10g.onnx`, `w600k_r50.onnx`) tidak di-commit; unduh sendiri ke `models/`
bila ingin memakainya.

## Kenapa ONNX Runtime 1.22 dan `ort` rc.10

- Microsoft berhenti menerbitkan build ONNX Runtime untuk macOS Intel setelah 1.23.0, jadi dylib
  `1.22.0` di-vendor di `vendor/onnxruntime/` dan dimuat saat run time (`load-dynamic`).
- `ort` 2.0.0-rc.10 adalah versi yang cocok dengan ORT 1.22 (ORT_API_VERSION 22). rc.15 minta ORT ≥ 1.31.

## Hasil ukur di mesin ini (i7-13620H, macOS 26.7.3, CPU saja, 8 thread)

| Detektor + embedder | Deteksi | Embedding | Per frame |
|---|---|---|---|
| det_10g + w600k_r50 | 229 ms | 218 ms | 447 ms (~2 fps) |
| det_500m + w600k_r50 | 45 ms | 181 ms | 226 ms (~4,4 fps) |
| **det_500m + w600k_mbf** | **44 ms** | **20 ms** | **64 ms (~16 fps)** |

Waktu muat model: 0,17 detik untuk paket cepat, ~0,9 detik untuk paket R50.

## Cara pakai CLI

```sh
cd src/facecore
export ORT_DYLIB_PATH="$PWD/vendor/onnxruntime/libonnxruntime.1.22.0.dylib"
cargo build --release

# Ukur kecepatan (paket cepat)
FACECORE_THREADS=8 FACECORE_DET=det_500m.onnx FACECORE_REC=w600k_mbf.onnx \
  ./target/release/facecore-cli embed models /path/foto.jpg 10

# Bandingkan dua foto
FACECORE_THREADS=8 FACECORE_DET=det_500m.onnx FACECORE_REC=w600k_mbf.onnx \
  ./target/release/facecore-cli verify models a.jpg b.jpg
```

`embed` mencetak rata-rata dan minimum tiap tahap. `verify` mencetak cosine similarity
(≥ 0,45 dianggap orang yang sama).

Variabel lingkungan: `FACECORE_DET`, `FACECORE_REC` (nama berkas model), `FACECORE_THREADS`.

## Catatan teknis

- Input detektor 640×640 (RGB, (x−127.5)/128), tiga stride (8/16/32), 2 anchor per sel, NMS 0,4.
- Input embedder 112×112, align similarity transform (Umeyama) ke template ArcFace 5 titik.
- Embedding dinormalisasi L2.
- `ort` load-dynamic rusak saat unload di akhir proses (mutex C++ dihancurkan), jadi CLI keluar
  lewat `_exit`. Di app, sesi harus tetap hidup sampai proses berakhir.
