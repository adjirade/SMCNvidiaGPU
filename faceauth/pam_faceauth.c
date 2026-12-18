// pam_faceauth.c — PAM module for face approval of `sudo`.
//
// Loaded by sudo through /etc/pam.d/sudo_local as:
//     auth  sufficient  /usr/local/lib/pam/pam_faceauth.so
//
// It never opens the camera itself. It asks the user's face-unlock app on a Unix socket
// (/tmp/smcnvidia-faceauth-<uid>.sock, owned by the user, mode 0600). The app scans the face and
// answers OK or NO. Any failure (no app, no socket, timeout, no match) returns
// PAM_AUTHINFO_UNAVAIL, so PAM falls through to the normal password prompt.

#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <sys/un.h>
#include <unistd.h>

#include <security/pam_appl.h>
#include <security/pam_modules.h>

#define SOCKET_TIMEOUT_SEC 8

static int ask_app(uid_t uid)
{
    char path[128];
    snprintf(path, sizeof(path), "/tmp/smcnvidia-faceauth-%d.sock", (int)uid);

    /* The socket must be a real socket owned by this user and closed to everyone else. */
    struct stat st;
    if (lstat(path, &st) != 0) return 0;
    if (!S_ISSOCK(st.st_mode) || st.st_uid != uid || (st.st_mode & 0077) != 0) return 0;

    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) return 0;

    struct timeval tv = { SOCKET_TIMEOUT_SEC, 0 };
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));

    struct sockaddr_un addr;
    memset(&addr, 0, sizeof(addr));
    addr.sun_family = AF_UNIX;
    strlcpy(addr.sun_path, path, sizeof(addr.sun_path));

    if (connect(fd, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
        close(fd);
        return 0;
    }

    char request[64];
    int length = snprintf(request, sizeof(request), "AUTH %d\n", (int)uid);
    if (length <= 0 || write(fd, request, (size_t)length) != length) {
        close(fd);
        return 0;
    }

    char reply[16];
    memset(reply, 0, sizeof(reply));
    ssize_t got = read(fd, reply, sizeof(reply) - 1);
    close(fd);
    return got > 0 && strncmp(reply, "OK", 2) == 0;
}

PAM_EXTERN int pam_sm_authenticate(pam_handle_t *pamh, int flags, int argc, const char **argv)
{
    (void)flags;
    (void)argc;
    (void)argv;
    /* For sudo the real uid is the invoking user; the app runs in that user's session. */
    uid_t uid = getuid();
    if (uid == 0) return PAM_AUTHINFO_UNAVAIL;
    /* Make sure PAM can still report a username to the modules that follow. */
    const char *user = NULL;
    if (pam_get_user(pamh, &user, NULL) != PAM_SUCCESS) return PAM_AUTHINFO_UNAVAIL;
    return ask_app(uid) ? PAM_SUCCESS : PAM_AUTHINFO_UNAVAIL;
}

PAM_EXTERN int pam_sm_setcred(pam_handle_t *pamh, int flags, int argc, const char **argv)
{
    (void)pamh;
    (void)flags;
    (void)argc;
    (void)argv;
    return PAM_SUCCESS;
}
