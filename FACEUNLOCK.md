# Face unlock — buka layar kunci dan sudo dengan wajah

Fitur ini mengikuti ide Glance, tetapi dibuat sendiri di dalam app menu bar
`SMCNvidiaGPUStatus`:

- **Pengenalan wajah di Rust** (`src/facecore/`): SCRFD deteksi + ArcFace embedding (ONNX Runtime di
  CPU), dibuild jadi `libfacecore.a` lalu di-link ke app Swift. Lihat `facecore/README.md`.
- **Layar kunci**: saat layar terkunci, app menyalakan kamera (640×480, polling 0,2 detik) dan
  mencocokkan wajah. Kalau cocok dua frame berturut-turut (dan lulus liveness atau menunggu maksimal
  8 poll), app mengetik password login (lewat CGEvent) lalu Return, dengan satu kali coba ulang bila
  layar belum terbuka. Butuh izin **Accessibility**. Kamera mati lagi setelah 20 detik; bila layar
  masih terkunci, scan dimulai lagi setelah jeda 2 detik. Kamera juga mati segera saat layar dibuka.
- **sudo (PAM)**: `pam_faceauth.so` bertanya ke app lewat socket Unix
  `/tmp/smcnvidia-faceauth-<uid>.sock` (pemilik user, mode 0600). App scan wajah maksimal 5 detik
  (timeout modul 8 detik), jawab OK/NO. Kalau gagal, tidak ada app, atau timeout, sudo kembali ke
  prompt password biasa. Hanya berlaku untuk `sudo` di Terminal; prompt admin GUI (System Settings,
  installer) tidak lewat PAM.

## Data yang disimpan

Disimpan di `~/Library/Application Support/SMCNvidiaGPUStatus/`:

| Berkas | Isi |
|---|---|
| `faces.dat` | embedding wajah (9 sampel × 512 angka), AES-GCM, kunci 256-bit di file `keys/faces.key` (mode 0600) |
| `password.dat` | password login, AES-GCM, kunci terpisah `keys/password-key.key` (mode 0600) |
| `face-unlock.log` | log diagnostik (event kunci, hasil scan, jawaban PAM); dipotong di 200 KB |

Foto kamera tidak pernah disimpan.

## Setup

1. Panel app → **Face → Enroll face…** → izinkan kamera → ambil 9 pose (otomatis saat pose ditahan, ada tombol Capture now).
2. Isi password login → **Save password**.
3. Nyalakan **Unlock the lock screen with my face**, izinkan **Accessibility** untuk app.
4. Nyalakan **Approve sudo with my face** (server PAM langsung jalan, indikatornya
   "PAM service is listening").

Pasang modul PAM (sekali, butuh admin):

```sh
faceauth/build.sh
sudo mkdir -p /usr/local/lib/pam
sudo cp faceauth/build/pam_faceauth.so /usr/local/lib/pam/pam_faceauth.so
printf 'auth       sufficient     /usr/local/lib/pam/pam_faceauth.so\n' | sudo tee /etc/pam.d/sudo_local
```

## Tanda tangan app dan izin TCC

App ditandatangani sertifikat lokal "SMCNvidiaGPUStatus Local Signing" (keychain
`~/Library/Keychains/facesign.keychain-db`). Requirement-nya berbasis sertifikat, bukan hash binary,
jadi izin kamera dan Accessibility tetap sah setelah rebuild. Tanpa sertifikat itu `build.sh`
kembali ke tanda tangan ad-hoc, dan izin harus diberikan ulang tiap build.

Di mesin ini prompt TCC kadang tidak muncul (khas hackintosh). Izin kamera/mikrofon bisa diberikan
dengan tool 1401:

```sh
/Applications/1401.app/Contents/Resources/nullmoth-tcc-grant ~/Applications/SMCNvidiaGPUStatus.app
```

Catatan: tool itu hanya memperbarui baris yang sudah ada; kalau binary berubah tanpa sertifikat,
hapus dulu baris lamanya di `~/Library/Application Support/com.apple.TCC/TCC.db`.
Record Accessibility ada di `/Library/Application Support/com.apple.TCC/TCC.db` (butuh admin).

## Batasan

- Liveness memakai pergeseran landmark kepala (yaw/pitch) dengan batas kecil dan fallback setelah 8
  poll. Ini menolak foto diam, tetapi belum setara deteksi liveness anti-spoofing kuat; untuk sudo
  ini tetap setara memberi akses root, pertimbangkan sebelum mengaktifkannya.
- Threshold cosine default 0,42 (model `w600k_mbf`). Bisa diubah di slider panel.
- Prompt password administrator GUI tidak tercakup.

## Uji

```sh
# kecepatan & akurasi (CLI)
cd facecore
ORT_DYLIB_PATH="$PWD/vendor/onnxruntime/libonnxruntime.1.22.0.dylib" \
  FACECORE_THREADS=8 FACECORE_DET=det_500m.onnx FACECORE_REC=w600k_mbf.onnx \
  ./target/release/facecore-cli verify models foto1.jpg foto2.jpg

# scan kamera tanpa mengetik apa pun (aplikasi terpasang)
"$HOME/Applications/SMCNvidiaGPUStatus.app/Contents/MacOS/SMCNvidiaGPUStatus" --face-scan-test 5 /tmp/scan.log

# self test mesin wajah di dalam app
"$HOME/Applications/SMCNvidiaGPUStatus.app/Contents/MacOS/SMCNvidiaGPUStatus" --face-test foto.jpg

# layar kunci: kunci (Ctrl+Cmd+Q), lihat kamera, lihat face-unlock.log
# sudo: sudo -k; sudo true  (lihat kamera)
```
