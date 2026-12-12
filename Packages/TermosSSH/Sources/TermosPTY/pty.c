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

int termos_pty_spawn(char *const *argv, int *masterFD, int rows, int cols) {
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
        execvp(argv[0], argv);
        _exit(127);
    }
    *masterFD = m;
    return (int)pid;
}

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
        char ***envpp = _NSGetEnviron();
        char **env0 = envpp ? *envpp : NULL;
        const char *errpath = NULL;
        for (char **p = env0; p && *p; p++) {
            if (strncmp(*p, "TERMOS_PTY_CHILD_STDERR=", 24) == 0) {
                errpath = *p + 24;
                break;
            }
        }
        if (errpath && *errpath) {
            int efd = open(errpath, O_WRONLY | O_CREAT | O_APPEND, 0600);
            if (efd >= 0) {
                dup2(efd, STDERR_FILENO);
                if (efd != STDERR_FILENO) close(efd);
            }
        }
        char **e = envpp ? *envpp : NULL;
        while (e && *e) {
            char *eq = strchr(*e, '=');
            if (!eq) {
                e++;
                continue;
            }
            size_t nlen = (size_t)(eq - *e);
            char *name = strndup(*e, nlen);
            if (name) {
                unsetenv(name);
                free(name);
            }
            e = envpp ? *envpp : NULL;
        }
        for (char *const *q = envp; q && *q; q++) {
            char *eq = strchr(*q, '=');
            if (!eq) continue;
            size_t nlen = (size_t)(eq - *q);
            char *name = strndup(*q, nlen);
            if (name) {
                setenv(name, eq + 1, 1);
                free(name);
            }
        }
        execvp(argv[0], argv);
        _exit(127);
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

ssize_t termos_pty_read(int fd, char *buf, size_t len, int timeoutMs) {
    struct pollfd pfd;
    pfd.fd = fd;
    pfd.events = POLLIN;
    pfd.revents = 0;
    int r = poll(&pfd, 1, timeoutMs);
    if (r < 0) return -2;
    if (r == 0) return 0;
    if (pfd.revents & (POLLERR | POLLNVAL)) return -3;
    ssize_t n = read(fd, buf, len);
    if (n < 0) {
        if (errno == EAGAIN || errno == EWOULDBLOCK) return 0;
        if (errno == EIO) return -4;
        return -2;
    }
    return n;
}

ssize_t termos_pty_write_all(int fd, const char *buf, size_t len) {
    size_t off = 0;
    while (off < len) {
        ssize_t n = write(fd, buf + off, len - off);
        if (n < 0) {
            if (errno == EINTR) continue;
            return -1;
        }
        off += (size_t)n;
    }
    return (ssize_t)off;
}

int termos_pty_waitpid(int pid, int *status, int timeoutMs) {
    struct timespec start, now;
    clock_gettime(CLOCK_MONOTONIC, &start);
    for (;;) {
        int st = 0;
        pid_t r = waitpid(pid, &st, WNOHANG);
        if (r < 0) {
            if (errno == EINTR) continue;
            return -1;
        }
        if (r == pid) {
            *status = st;
            return 1;
        }
        clock_gettime(CLOCK_MONOTONIC, &now);
        long elapsed = (long)(now.tv_sec - start.tv_sec) * 1000L
            + (long)(now.tv_nsec - start.tv_nsec) / 1000000L;
        if (elapsed >= timeoutMs) return 0;
        struct timespec ts;
        ts.tv_sec = 0;
        ts.tv_nsec = 20 * 1000000L;
        nanosleep(&ts, NULL);
    }
}
