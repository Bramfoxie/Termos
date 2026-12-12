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

    int master = -1;
    pid_t pid = forkpty(&master, NULL, NULL, &ws);
    if (pid < 0) {
        return -1;
    }
    if (pid == 0) {
        if (cwd != NULL && cwd[0] != '\0') {
            if (chdir(cwd) != 0) {
                _exit(127);
            }
        }
        if (envp != NULL) {
            execve(path, argv, envp);
        } else {
            execvp(path, argv);
        }
        _exit(127);
    }
    int flags = fcntl(master, F_GETFD, 0);
    if (flags >= 0) {
        (void)fcntl(master, F_SETFD, flags | FD_CLOEXEC);
    }
    *masterFD = master;
    *childPID = pid;
    return 0;
}

int tterm_pty_set_size(int masterFD, int rows, int cols) {
    struct winsize ws;
    memset(&ws, 0, sizeof(ws));
    ws.ws_row = (unsigned short)rows;
    ws.ws_col = (unsigned short)cols;
    return ioctl(masterFD, TIOCSWINSZ, &ws);
}
