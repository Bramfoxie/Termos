#ifndef TermosTerminalPTY_h
#define TermosTerminalPTY_h

#include <sys/types.h>

int tterm_pty_spawn(const char *path, char *const *argv, char *const *envp,
                    const char *cwd, int rows, int cols,
                    int *masterFD, pid_t *childPID);
int tterm_pty_set_size(int masterFD, int rows, int cols);

#endif
