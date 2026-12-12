#include "TermosTerminalPTY.h"

#include <errno.h>
#include <fcntl.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <unistd.h>
#include <util.h>

int tterm_pty_spawn(const char *path, char *const *argv, char *const *envp,
                    const char *cwd, int rows, int cols,
                    int *masterFD, pid_t *childPID) {
    if (path == NULL || argv == NULL || masterFD == NULL || childPID == NULL) {
        errno = EINVAL;
        return -1;
    }
    struct winsize ws;
    memset(&ws, 0, sizeof(ws));
    ws.ws_row = (unsigned short)rows;
    ws.ws_col = (unsigned short)cols;

    int master = open("/dev/ptmx", O_RDWR | O_NOCTTY | O_CLOEXEC | O_NONBLOCK);
    if (master < 0) return -1;
    char name[128];
    int slave = -1;
    if (grantpt(master) || unlockpt(master) || ioctl(master, TIOCPTYGNAME, name))
        goto failed;
    slave = open(name, O_RDWR | O_NOCTTY | O_CLOEXEC);
    if (slave < 0 || ioctl(slave, TIOCSWINSZ, &ws)) goto failed;

    pid_t pid = fork();
    if (pid < 0) goto failed;
    if (pid == 0) {
        close(master);
        if (setsid() < 0 || ioctl(slave, TIOCSCTTY, 0)) _exit(127);
        for (int i = 0; i <= STDERR_FILENO; i++) {
            if (dup2(slave, i) < 0 || fcntl(i, F_SETFD, 0) < 0) _exit(127);
        }
        if (slave > STDERR_FILENO) close(slave);
        if (cwd && *cwd && chdir(cwd)) _exit(127);
        execve(path, argv, envp);
        _exit(127);
    }
    close(slave);
    *masterFD = master;
    *childPID = pid;
    return 0;

failed: {
    int error = errno;
    if (slave >= 0) close(slave);
    close(master);
    errno = error;
    return -1;
}
}

int tterm_pty_set_size(int masterFD, int rows, int cols) {
    struct winsize ws;
    memset(&ws, 0, sizeof(ws));
    ws.ws_row = (unsigned short)rows;
    ws.ws_col = (unsigned short)cols;
    return ioctl(masterFD, TIOCSWINSZ, &ws);
}
