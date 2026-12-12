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
    char *const *argv, char *const *envp, int *masterFD, int rows, int cols, int leaseFD)
{
    struct winsize ws;
    memset(&ws, 0, sizeof(ws));
    ws.ws_row = (unsigned short)rows;
    ws.ws_col = (unsigned short)cols;
    int m = -1;
    pid_t pid = forkpty(&m, NULL, NULL, &ws);
    if (pid < 0) return -1;
    if (pid == 0) {
        if (leaseFD >= 0 &&
            (dup2(leaseFD, 3) < 0 || fcntl(3, F_SETFD, 0) < 0)) _exit(127);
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
    if (fcntl(m, F_SETFD, FD_CLOEXEC) < 0 || fcntl(m, F_SETFL, O_NONBLOCK) < 0 ||
        fcntl(m, F_SETNOSIGPIPE, 1) < 0) {
        close(m);
        kill(pid, SIGKILL);
        while (waitpid(pid, NULL, 0) < 0 && errno == EINTR) {}
        return -1;
    }
    *masterFD = m;
    return (int)pid;
}

static volatile sig_atomic_t stop_requested;

static void request_stop(int signal_number) {
    (void)signal_number;
    stop_requested = 1;
}

int termos_watch_termination(void) {
    struct sigaction action = {0};
    sigemptyset(&action.sa_mask);
    action.sa_handler = request_stop;
    sigset_t unblocked;
    sigemptyset(&unblocked);
    sigaddset(&unblocked, SIGTERM);
    sigaddset(&unblocked, SIGHUP);
    return sigaction(SIGTERM, &action, NULL) == 0 && sigaction(SIGHUP, &action, NULL) == 0 &&
        pthread_sigmask(SIG_UNBLOCK, &unblocked, NULL) == 0;
}

int termos_termination_requested(void) {
    return stop_requested;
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
