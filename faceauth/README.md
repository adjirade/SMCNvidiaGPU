# pam_faceauth

PAM module that approves `sudo` with face recognition.

- `pam_faceauth.c` is a small PAM module. It never opens the camera. It connects to the app's Unix
  socket `/tmp/smcnvidia-faceauth-<uid>.sock` (owned by the user, mode 0600), sends `AUTH <uid>` and
  waits for `OK` or `NO` (socket timeout 8 s; the app scans for at most 5 s and waits up to 7 s for the
  answer). Any failure returns `PAM_AUTHINFO_UNAVAIL`, so PAM falls through to the normal password
  prompt.
- `build.sh` builds `build/pam_faceauth.so`.
- Install: copy it to `/usr/local/lib/pam/pam_faceauth.so` and add this line to
  `/etc/pam.d/sudo_local`:

  ```
  auth       sufficient     /usr/local/lib/pam/pam_faceauth.so
  ```

- The face scanner lives in the app (`src/app/FaceUnlock.swift`, classes `FaceAuthServer` and
  `FaceUnlockController.verifyForPAM`).

Only `sudo` (and other PAM clients) are covered. GUI administrator password prompts do not use PAM.
