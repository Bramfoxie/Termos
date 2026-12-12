#pragma once
#include <stddef.h>
#include <sys/types.h>

int termos_pty_spawn(char *const *argv, int *masterFD, int rows, int cols);
int termos_pty_spawn_env(
    char *const *argv, char *const *envp, int *masterFD, int rows, int cols);
int termos_pty_setwinsz(int fd, int rows, int cols);
ssize_t termos_pty_read(int fd, char *buf, size_t len, int timeoutMs);
ssize_t termos_pty_write_all(int fd, const char *buf, size_t len);
int termos_pty_waitpid(int pid, int *status, int timeoutMs);
