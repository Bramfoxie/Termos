# SSH servers for the TermosSSH integration suite. Built and removed by
# run.sh; nothing here is meant for production use.
FROM alpine:3.22 AS build
RUN apk add --no-cache gcc musl-dev linux-pam-dev
COPY pam_twofactor.c /src/
RUN gcc -shared -fPIC -O2 -Wall -Werror -o /src/pam_twofactor.so /src/pam_twofactor.c -lpam

FROM alpine:3.22
RUN apk add --no-cache openssh-server openssh-server-pam linux-pam \
    && rm -f /etc/ssh/ssh_host_* \
    && adduser -D -s /bin/sh tester \
    && adduser -D -s /bin/sh other
COPY --from=build /src/pam_twofactor.so /usr/lib/security/pam_twofactor.so
COPY start.sh /usr/local/bin/start.sh
EXPOSE 22
ENTRYPOINT ["/bin/sh", "/usr/local/bin/start.sh"]
