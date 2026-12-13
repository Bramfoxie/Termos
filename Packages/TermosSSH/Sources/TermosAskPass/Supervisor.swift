import Foundation
import TermosPTY

func supervise(_ arguments: [String], owner: pid_t, attached: Bool) -> Never {
    guard getppid() == owner, let executable = arguments.first else { exit(126) }
    let group = getpid()
    guard getpgrp() == group || setpgid(0, 0) == 0 else { exit(126) }
    guard termos_watch_termination() != 0 else { exit(126) }
    var argv = arguments.map { strdup($0) } + [nil]
    var actions: posix_spawn_file_actions_t?
    var attrs: posix_spawnattr_t?
    var pid: pid_t = 0
    var mask = sigset_t()
    sigemptyset(&mask)
    var defaults = sigset_t()
    sigemptyset(&defaults)
    sigaddset(&defaults, SIGTERM)
    sigaddset(&defaults, SIGHUP)
    sigaddset(&defaults, SIGWINCH)
    guard posix_spawn_file_actions_init(&actions) == 0,
        posix_spawnattr_init(&attrs) == 0,
        posix_spawnattr_setsigmask(&attrs, &mask) == 0,
        posix_spawnattr_setsigdefault(&attrs, &defaults) == 0,
        posix_spawnattr_setflags(
            &attrs,
            Int16(POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF)
        ) == 0,
        (attached
            ? posix_spawn_file_actions_addinherit_np(&actions, 0)
            : posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)) == 0,
        (attached
            ? posix_spawn_file_actions_addinherit_np(&actions, 1)
            : posix_spawn_file_actions_addopen(&actions, 1, "/dev/null", O_WRONLY, 0)) == 0,
        posix_spawn_file_actions_addinherit_np(&actions, 2) == 0,
        attached || fcntl(1, F_SETNOSIGPIPE, 1) == 0,
        termos_termination_requested() == 0, getppid() == owner,
        posix_spawn(&pid, executable, &actions, &attrs, &argv, environ) == 0
    else { exit(126) }
    var stopping = false
    if !attached {
        var reported = pid
        stopping = write(1, &reported, 4) != 4
        close(1)
    }
    var input = pollfd(fd: 0, events: Int16(POLLIN), revents: 0)
    var status: Int32 = 0
    var resultCode: Int32?
    var escalation: ContinuousClock.Instant?
    var deadline: ContinuousClock.Instant?
    while true {
        if resultCode == nil {
            let result = waitpid(pid, &status, WNOHANG)
            if result == pid {
                resultCode = status & 127 == 0 ? (status >> 8) & 255 : 128 + (status & 127)
            } else if result < 0 && errno != EINTR {
                resultCode = 126
            }
        }
        if let resultCode, termos_group_members(group, group, 0) == 0 { exit(resultCode) }
        if deadline == nil,
            resultCode != nil || stopping || termos_termination_requested() != 0 || getppid() != owner
        {
            kill(-group, SIGTERM)
            escalation = .now + .milliseconds(250)
            deadline = .now + .seconds(1)
        }
        if let time = escalation, .now >= time {
            _ = termos_group_members(group, group, SIGKILL)
        }
        if let deadline, .now >= deadline { exit(125) }
        if attached || deadline != nil {
            usleep(10000)
        } else {
            let n = poll(&input, 1, 20)
            stopping = n > 0 || (n < 0 && errno != EINTR)
        }
    }
}
