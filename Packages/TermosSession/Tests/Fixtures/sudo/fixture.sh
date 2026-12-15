#!/bin/sh
# Controls the sudo SSH containers of one run: ubuntu (Ubuntu 26.04, sudo-rs), debian
# (Debian 12, classic sudo) and victim (a second Debian server that tests may kill).
# Users tester and nologin both have the password fixture-pass.
#   fixture.sh up        build the images, start the containers, write $TERMOS_DOCKER_STATE/env
#   fixture.sh kill NAME kill one container
#   fixture.sh down      remove the run's containers
# Environment: TERMOS_DOCKER (docker CLI), TERMOS_DOCKER_RUN (unique run name),
# TERMOS_DOCKER_STATE (private directory for env). The images stay.
set -eu
: "${TERMOS_DOCKER:?}" "${TERMOS_DOCKER_RUN:?}" "${TERMOS_DOCKER_STATE:?}"
here=$(cd "$(dirname "$0")" && pwd)
label="termos-sudo-fixture=$TERMOS_DOCKER_RUN"
servers="ubuntu debian victim"

docker() { "$TERMOS_DOCKER" "$@"; }

image_of() {
    case "$1" in
    ubuntu) echo termos-sudo-ubuntu:26.04 ;;
    debian | victim) echo termos-sudo-debian:12 ;;
    esac
}

build() {
    case "$1" in
    ubuntu) base=ubuntu:26.04 package=sudo-rs ;;
    debian) base=debian:bookworm-slim package=sudo ;;
    victim) return 0 ;;
    esac
    docker build -q -t "$(image_of "$1")" --build-arg "BASE=$base" --build-arg "SUDO_PACKAGE=$package" "$here" >/dev/null
}

case "${1:-}" in
up)
    : > "$TERMOS_DOCKER_STATE/env"
    for name in $servers; do
        build "$name"
        docker run -d --name "$TERMOS_DOCKER_RUN-$name" --label "$label" -p 127.0.0.1::22 "$(image_of "$name")" >/dev/null
        tries=0
        port=$(docker port "$TERMOS_DOCKER_RUN-$name" 22/tcp | head -n 1 | sed 's/.*://')
        until ssh-keyscan -T 2 -p "$port" 127.0.0.1 2>/dev/null | grep -q " ssh-"; do
            tries=$((tries + 1))
            if [ "$tries" -gt 60 ]; then
                echo "fixture: $name is not reachable on port $port" >&2
                exit 1
            fi
            sleep 0.5
        done
        echo "export TERMOS_DOCKER_PORT_$(echo "$name" | tr '[:lower:]' '[:upper:]')=$port" >> "$TERMOS_DOCKER_STATE/env"
    done
    ;;
kill)
    docker kill "$TERMOS_DOCKER_RUN-${2:?}" >/dev/null
    ;;
down)
    ids=$(docker ps -aq --filter "label=$label")
    if [ -n "$ids" ]; then
        # shellcheck disable=SC2086
        docker rm -f $ids >/dev/null
    fi
    ;;
*)
    echo "usage: fixture.sh up | kill NAME | down" >&2
    exit 2
    ;;
esac
