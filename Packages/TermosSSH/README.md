# TermosSSH

TermosSSH runs the system OpenSSH client. Runtime directories have mode
`0700` and belong to the app's account. Askpass checks the peer UID and
process identity. Processes with unrestricted access under the same
account can use OpenSSH's master and agent sockets. The runtime directory
and its exact-pin trust store are private to the package.

Pass secrets through exec stdin. OpenSSH takes remote command text as a
process argument. Stream callers must consume stdout and stderr and close
stdin when input ends.

Forwards listen on 127.0.0.1 unless the caller names another numeric
address. A listener on another address, and a dynamic forward in
particular, accepts connections from every host that can reach it. The
server's GatewayPorts setting decides where a remote forward listens.
