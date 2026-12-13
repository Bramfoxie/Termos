#pragma once
#include <sys/socket.h>
#include <stddef.h>
#include <sys/types.h>

/// `directory`, when not NULL, becomes the child's working directory.
int termos_pty_spawn_env(
    char *const *argv, char *const *envp, int *masterFD, int rows, int cols, int leaseFD,
    const char *directory);
int termos_pty_setwinsz(int fd, int rows, int cols);
int termos_executable_matches(pid_t pid, const char *expected);
int termos_watch_termination(void);
int termos_termination_requested(void);

/// Serializes every fork and spawn in the process with descriptor creation
/// that cannot set close-on-exec atomically, so no child inherits a
/// descriptor in the window between its creation and FD_CLOEXEC.
void termos_spawn_lock(void);
void termos_spawn_unlock(void);
/// A local stream socket with close-on-exec set under the spawn lock.
int termos_local_socket(void);
/// accept(2) with close-on-exec set under the spawn lock.
int termos_local_accept(int listener);

int termos_bind_in_directory(int fd, const struct sockaddr *addr, socklen_t len, const char *directory);

int termos_group_members(pid_t group, pid_t excluded, int signal_number);
