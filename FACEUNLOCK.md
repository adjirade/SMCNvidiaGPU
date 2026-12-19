# Face Unlock — unlock the lock screen and approve `sudo` with your face

Face Unlock is built into the `SMCNvidiaGPUStatus` menu bar app, inspired by Glance but implemented
inside this project.

- **Face recognition in Rust** (`facecore/`): SCRFD detection + ArcFace embedding on the CPU through
  ONNX Runtime. It is built as `libfacecore.a` and linked into the Swift app. See
  [`facecore/README.md`](facecore/README.md).
- **Lock screen**: when the screen is locked, the app turns on the camera (640×480, poll every 0.2 s)
  and compares the face with the enrolled embeddings. Two consecutive matching frames with a score
  above the threshold (and a passed liveness check, or a fallback after 8 polls) make the app type the
  saved login password with `CGEvent` and press Return. It needs **Accessibility** permission. The
  camera turns off after 20 s; if the screen is still locked, a new scan starts after a 2 s pause. The
  camera also turns off as soon as the screen unlocks.
- **Sleep, display sleep and long lock recovery** (app 2.23):
  - The app listens for system sleep, wake, display sleep, display wake, screen lock and screen unlock.
  - On sleep or display sleep it stops the camera and the scan. On wake it resets the scan state and
    waits 1.5 s so the lock screen can settle.
  - The first scan after wake rebuilds the `AVCaptureSession` from scratch instead of reusing a session
    that may still report `running` but deliver no frames.
  - The camera session also listens for interruption, interruption-ended and runtime-error
    notifications, and rebuilds the session when one fires.
  - A frame watchdog restarts the camera if no fresh frame arrives; stale frames from before sleep are
    dropped. A poll watchdog breaks a stuck frame processing call after 3 s.
  - While a scan is active, the app asks macOS not to throttle it with App Nap. This does not prevent
    the laptop from sleeping.
  - After a match, the password is typed up to three times with increasing delays if the lock screen
    is still locked.
  - Every event is written to `face-unlock.log` for diagnostics.
- **sudo (PAM)**: `pam_faceauth.so` asks the app over the Unix socket
  `/tmp/smcnvidia-faceauth-<uid>.sock` (owned by the user, mode 0600). The app scans for at most 5 s
  (module timeout 8 s) and answers OK or NO. Any failure returns to the normal password prompt. Only
  `sudo` and other PAM clients are covered; GUI administrator password prompts do not use PAM.

## Stored data

Stored in `~/Library/Application Support/SMCNvidiaGPUStatus/`:

| File | Content |
|---|---|
| `faces.dat` | face embeddings (9 samples × 512 floats), AES-GCM encrypted with the 256-bit key in `keys/faces.key` (mode 0600) |
| `password.dat` | login password, AES-GCM encrypted with the separate key `keys/password-key.key` (mode 0600) |
| `face-unlock.log` | diagnostic log (lock/wake events, scan results, PAM answers); rotated at 200 KB |

Camera images are never stored.

## Setup

1. Open the app panel → **Face → Enroll face…** → allow Camera → capture the 9 poses (automatic when
   you hold the pose, or use **Capture now**).
2. Enter the login password → **Save password**.
3. Enable **Unlock the lock screen with my face** and allow **Accessibility** for the app.
4. Enable **Approve sudo with my face** (the PAM server starts immediately; the status shows
   "PAM service is listening").

Install the PAM module once (needs admin):

```sh
faceauth/build.sh
sudo mkdir -p /usr/local/lib/pam
sudo cp faceauth/build/pam_faceauth.so /usr/local/lib/pam/pam_faceauth.so
printf 'auth       sufficient     /usr/local/lib/pam/pam_faceauth.so\n' | sudo tee /etc/pam.d/sudo_local
```

## App signing and TCC permissions

The app is signed with the local certificate "SMCNvidiaGPUStatus Local Signing" (keychain
`~/Library/Keychains/facesign.keychain-db`). The requirement is certificate-based, not a binary hash,
so Camera and Accessibility permissions stay valid after a rebuild. Without that certificate
`build.sh` falls back to an ad-hoc signature and permissions must be granted again after every build.

On this Hackintosh the TCC prompt sometimes does not appear. Camera and microphone permissions can be
granted with the 1401 tool:

```sh
/Applications/1401.app/Contents/Resources/nullmoth-tcc-grant ~/Applications/SMCNvidiaGPUStatus.app
```

Note: that tool only updates an existing row; if the binary changes without the certificate, delete
the old row first in `~/Library/Application Support/com.apple.TCC/TCC.db`. The Accessibility record is
in `/Library/Application Support/com.apple.TCC/TCC.db` (needs admin).

## Limitations

- Liveness uses small head-landmark movement (yaw/pitch) with a fallback after 8 polls. It rejects a
  still photo but is not a strong anti-spoofing system; for `sudo` it is equivalent to granting root
  access, so consider carefully before enabling it.
- The default cosine threshold is 0.42 (model `w600k_mbf`). It can be changed in the panel slider.
- GUI administrator password prompts are not covered.
- The camera watchdog rebuilds the session when the camera stops sending frames, but a broken camera
  device itself still needs a reconnect or reboot.

## Testing

```sh
# speed and accuracy (CLI)
cd facecore
ORT_DYLIB_PATH="$PWD/vendor/onnxruntime/libonnxruntime.1.22.0.dylib" \
  FACECORE_THREADS=8 FACECORE_DET=det_500m.onnx FACECORE_REC=w600k_mbf.onnx \
  ./target/release/facecore-cli verify models photo1.jpg photo2.jpg

# camera scan without typing anything (installed app)
"$HOME/Applications/SMCNvidiaGPUStatus.app/Contents/MacOS/SMCNvidiaGPUStatus" --face-scan-test 5 /tmp/scan.log

# face engine self test inside the app
"$HOME/Applications/SMCNvidiaGPUStatus.app/Contents/MacOS/SMCNvidiaGPUStatus" --face-test photo.jpg

# lock screen: lock (Ctrl+Cmd+Q), look at the camera, check face-unlock.log
# sudo: sudo -k; sudo true  (look at the camera)
```

Typical log lines for the sleep fix:

```
wake event: locked=true
scan start: threshold 0.42 rebuild=true
camera: rebuild requested (scan start after wake/display)
camera: rebuilding session (scan start after wake/display)
camera: configured HD Webcam
camera: session running=true
camera: rebuilt running=true
```
