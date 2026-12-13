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
#include <sys/socket.h>
#include <util.h>
#include <crt_externs.h>

static pthread_mutex_t spawn_lock = PTHREAD_MUTEX_INITIALIZER;

void termos_spawn_lock(void) { pthread_mutex_lock(&spawn_lock); }
void termos_spawn_unlock(void) { pthread_mutex_unlock(&spawn_lock); }

static int close_on_exec(int fd) {
    if (fd >= 0 && fcntl(fd, F_SETFD, FD_CLOEXEC) < 0) {
        int error = errno;
        close(fd);
        errno = error;
        return -1;
    }
    return fd;
}

int termos_local_socket(void) {
    termos_spawn_lock();
    int fd = close_on_exec(socket(AF_UNIX, SOCK_STREAM, 0));
    termos_spawn_unlock();
    return fd;
}

extern int pthread_fchdir_np(int fd);

int termos_bind_in_directory(int fd, const struct sockaddr *addr, socklen_t len, const char *directory) {
    int dir = open(directory, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (dir < 0) return -1;
    int result = pthread_fchdir_np(dir);
    int error = result;
    if (result == 0) {
        result = bind(fd, addr, len);
        error = errno;
        // Passing -1 restores the process working directory for this thread.
        pthread_fchdir_np(-1);
    }
    close(dir);
    errno = error;
    return result == 0 ? 0 : -1;
}

int termos_local_accept(int listener) {
    termos_spawn_lock();
    int fd = close_on_exec(accept(listener, NULL, NULL));
    termos_spawn_unlock();
    return fd;
}

int termos_pty_spawn_env(
    char *const *argv, char *const *envp, int *masterFD, int rows, int cols, int leaseFD,
    const char *directory)
{
    struct winsize ws;
    memset(&ws, 0, sizeof(ws));
    ws.ws_row = (unsigned short)rows;
    ws.ws_col = (unsigned short)cols;
    int m = -1;
    termos_spawn_lock();
    pid_t pid = forkpty(&m, NULL, NULL, &ws);
    if (pid == 0) {
        if (leaseFD >= 0 &&
            (dup2(leaseFD, 3) < 0 || fcntl(3, F_SETFD, 0) < 0)) _exit(127);
        // Descriptors opened by other libraries in this process may still lack
        // close-on-exec; none of them may reach the shell supervisor.
        int first = leaseFD >= 0 ? 4 : 3;
        int limit = getdtablesize();
        for (int fd = first; fd < limit; fd++) close(fd);
        if (directory != NULL && chdir(directory) < 0) _exit(127);
        for (int sig = 1; sig < NSIG; sig++) {
            if (sig != SIGKILL && sig != SIGSTOP) signal(sig, SIG_DFL);
        }
        {
            sigset_t none;
            sigemptyset(&none);
            pthread_sigmask(SIG_SETMASK, &none, NULL);
        }
        execve(argv[0], argv, envp);
        _exit(127);
    }
    int private_fd = pid > 0 ? close_on_exec(m) : -1;
    termos_spawn_unlock();
    if (pid < 0) return -1;
    if (private_fd < 0 || fcntl(m, F_SETFL, O_NONBLOCK) < 0 ||
        fcntl(m, F_SETNOSIGPIPE, 1) < 0) {
        if (private_fd >= 0) close(m);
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
