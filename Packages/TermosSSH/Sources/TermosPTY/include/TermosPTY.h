#pragma once
#include <stddef.h>
#include <sys/types.h>

int termos_pty_spawn_env(
    char *const *argv, char *const *envp, int *masterFD, int rows, int cols, int leaseFD);
int termos_pty_setwinsz(int fd, int rows, int cols);
int termos_executable_matches(pid_t pid, const char *expected);
int termos_watch_termination(void);
int termos_termination_requested(void);
