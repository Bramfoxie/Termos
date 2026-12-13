#!/bin/sh
# Configures sshd for one role and runs it in the foreground.
# Environment: ROLE (password, kbdint, keypass), PASSWORD, CODE for
# kbdint, AUTHORIZED_KEY for keypass, OTHER_PASSWORD to unlock the
# second account, and FORWARDING=no to refuse TCP forwarding. Host keys
# are generated on first start, so a recreated container presents new
# keys. A line echo service listens on 127.0.0.1:7000 for forward tests.
set -eu
: "${ROLE:?}" "${PASSWORD:?}"
ssh-keygen -A >/dev/null
echo "tester:$PASSWORD" | chpasswd >/dev/null 2>&1
if [ -n "${OTHER_PASSWORD:-}" ]; then
    echo "other:$OTHER_PASSWORD" | chpasswd >/dev/null 2>&1
fi
sshd=/usr/sbin/sshd
pubkey=no
password=no
interactive=no
case "$ROLE" in
password)
    password=yes
    methods=password
    ;;
kbdint)
    : "${CODE:?}"
    sshd=/usr/sbin/sshd.pam
    interactive=yes
    methods=keyboard-interactive
    cat > /etc/pam.d/sshd <<PAM
auth required pam_twofactor.so password=$PASSWORD code=$CODE
account required pam_permit.so
password required pam_deny.so
session required pam_permit.so
PAM
    ;;
keypass)
    : "${AUTHORIZED_KEY:?}"
    mkdir -p /home/tester/.ssh
    echo "$AUTHORIZED_KEY" > /home/tester/.ssh/authorized_keys
    chown -R tester:tester /home/tester/.ssh
    chmod 700 /home/tester/.ssh
    chmod 600 /home/tester/.ssh/authorized_keys
    pubkey=yes
    password=yes
    methods=publickey,password
    ;;
*)
    echo "unknown role $ROLE" >&2
    exit 2
    ;;
esac
config=/etc/ssh/sshd_config.role
cat > "$config" <<CONF
Port 22
ListenAddress 0.0.0.0
PermitRootLogin no
PerSourcePenalties no
MaxAuthTries 10
MaxSessions 32
AllowTcpForwarding ${FORWARDING:-yes}
GatewayPorts clientspecified
PubkeyAuthentication $pubkey
PasswordAuthentication $password
KbdInteractiveAuthentication $interactive
AuthenticationMethods $methods
Subsystem sftp internal-sftp
CONF
if [ "$sshd" = /usr/sbin/sshd.pam ]; then
    echo "UsePAM yes" >> "$config"
fi
nc -lk -s 127.0.0.1 -p 7000 -e /bin/cat &
exec "$sshd" -D -e -f "$config"
