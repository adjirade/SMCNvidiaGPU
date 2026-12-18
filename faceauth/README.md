# pam_faceauth

Modul PAM untuk menyetujui `sudo` dengan wajah.

- `pam_faceauth.c` — modul PAM kecil. Tidak membuka kamera. Ia menghubungi socket
  `/tmp/smcnvidia-faceauth-<uid>.sock` milik app (pemilik user, mode 0600), mengirim `AUTH <uid>`,
  lalu menunggu `OK` atau `NO` (timeout 8 detik; app scan maksimal 5 detik, tunggu jawaban 7 detik).
  Gagal apa pun → `PAM_AUTHINFO_UNAVAIL` → PAM lanjut ke password biasa.
- `build.sh` — build `build/pam_faceauth.so`.
- Pasang: salin ke `/usr/local/lib/pam/pam_faceauth.so` dan tambahkan baris di
  `/etc/pam.d/sudo_local`: `auth sufficient /usr/local/lib/pam/pam_faceauth.so`.
- Pembaca wajahnya ada di app (`src/app/FaceUnlock.swift`, kelas `FaceAuthServer` dan
  `FaceUnlockController.verifyForPAM`).

Hanya `sudo` (dan hal lain yang memakai PAM) yang tercakup. Prompt admin GUI tidak lewat PAM.
