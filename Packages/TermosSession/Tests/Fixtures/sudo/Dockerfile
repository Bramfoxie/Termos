# SSH servers with a real sudo for the TermosSession live suite. Built and removed by
# run-docker-sudo.sh; nothing here is meant for production use.
#   BASE          image to start from
#   SUDO_PACKAGE  package that provides sudo: sudo-rs on Ubuntu 26.04, sudo on Debian
ARG BASE
FROM ${BASE}
ARG SUDO_PACKAGE
RUN rm -f /etc/dpkg/dpkg.cfg.d/docker /etc/dpkg/dpkg.cfg.d/*exclude* \
    && apt-get update \
    && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
        openssh-server ${SUDO_PACKAGE} locales tmux screen procps \
    && rm -rf /var/lib/apt/lists/* \
    && sed -i 's/^# *ru_RU.UTF-8/ru_RU.UTF-8/' /etc/locale.gen \
    && locale-gen
RUN mkdir -p /run/sshd \
    && useradd -m -s /bin/bash tester \
    && useradd -m -s /usr/sbin/nologin nologin \
    && echo 'tester:fixture-pass' | chpasswd \
    && echo 'nologin:fixture-pass' | chpasswd \
    && echo 'tester ALL=(ALL:ALL) ALL' > /etc/sudoers.d/tester \
    && chmod 440 /etc/sudoers.d/tester \
    && ssh-keygen -A
EXPOSE 22
CMD ["/usr/sbin/sshd", "-D", "-e"]
