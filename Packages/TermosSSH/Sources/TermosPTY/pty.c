#include "TermosPTY.h"
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <fcntl.h>
#include <errno.h>
#include <poll.h>
#include <time.h>
#include <signal.h>
#include <pthread.h>
#include <sys/ioctl.h>
#include <sys/wait.h>
#include <util.h>
#include <crt_externs.h>

int termos_pty_spawn_env(
    char *const *argv, char *const *envp, int *masterFD, int rows, int cols)
{
    struct winsize ws;
    memset(&ws, 0, sizeof(ws));
    ws.ws_row = (unsigned short)rows;
    ws.ws_col = (unsigned short)cols;
    int m = -1;
    pid_t pid = forkpty(&m, NULL, NULL, &ws);
    if (pid < 0) return -1;
    if (pid == 0) {
        signal(SIGWINCH, SIG_DFL);
        {
            sigset_t unblock;
            sigemptyset(&unblock);
            sigaddset(&unblock, SIGWINCH);
            pthread_sigmask(SIG_UNBLOCK, &unblock, NULL);
        }
        execve(argv[0], argv, envp);
        _exit(127);
    }
    if (fcntl(m, F_SETFD, FD_CLOEXEC) < 0 || fcntl(m, F_SETFL, O_NONBLOCK) < 0) {
        close(m);
        kill(pid, SIGKILL);
        while (waitpid(pid, NULL, 0) < 0 && errno == EINTR) {}
        return -1;
    }
    *masterFD = m;
    return (int)pid;
}

int termos_pty_setwinsz(int fd, int rows, int cols) {
    struct winsize ws;
    memset(&ws, 0, sizeof(ws));
    ws.ws_row = (unsigned short)rows;
    ws.ws_col = (unsigned short)cols;
    return ioctl(fd, TIOCSWINSZ, &ws);
}

#include <libproc.h>
#include <sys/stat.h>

int termos_executable_matches(pid_t pid, const char *expected) {
    char path[PROC_PIDPATHINFO_MAXSIZE];
    struct stat actual, wanted;
    return proc_pidpath(pid, path, sizeof(path)) > 0 &&
        stat(path, &actual) == 0 && stat(expected, &wanted) == 0 &&
        actual.st_dev == wanted.st_dev && actual.st_ino == wanted.st_ino;
}
