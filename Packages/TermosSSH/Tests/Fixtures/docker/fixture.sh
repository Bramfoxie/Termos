#!/bin/sh
# Controls the SSH fixture containers of one run.
#   fixture.sh up              build the image, start every container, write $TERMOS_DOCKER_STATE/env
#   fixture.sh kill NAME       kill one container
#   fixture.sh recreate NAME   replace a container on the same port, with new host keys
#   fixture.sh down            remove the run's containers and network
# Environment: TERMOS_DOCKER (docker CLI), TERMOS_DOCKER_RUN (unique run
# name), TERMOS_DOCKER_STATE (private directory holding key and env).
set -eu
: "${TERMOS_DOCKER:?}" "${TERMOS_DOCKER_RUN:?}" "${TERMOS_DOCKER_STATE:?}"
here=$(cd "$(dirname "$0")" && pwd)
image=termos-ssh-fixture:latest
network="$TERMOS_DOCKER_RUN-inner"
label="termos-ssh-fixture=$TERMOS_DOCKER_RUN"
published="password kbdint keypass jump loss rotate pin noforward"

docker() { "$TERMOS_DOCKER" "$@"; }

container() { echo "$TERMOS_DOCKER_RUN-$1"; }

port_of() { docker port "$(container "$1")" 22/tcp | head -n 1 | sed 's/.*://'; }

variable_of() { echo "TERMOS_DOCKER_PORT_$1" | tr '[:lower:]' '[:upper:]'; }

# A stopped container no longer reports its port, so recreate reads the
# port recorded by up.
recorded_port() { sed -n "s/^export $(variable_of "$1")=//p" "$TERMOS_DOCKER_STATE/env"; }

wait_ready() {
    target=$(container "$1")
    tries=0
    until docker logs "$target" 2>&1 | grep -q "Server listening on 0.0.0.0 port 22"; do
        tries=$((tries + 1))
        if [ "$tries" -gt 120 ] || [ "$(docker inspect -f '{{.State.Running}}' "$target")" != true ]; then
            docker logs "$target" >&2 || :
            echo "fixture: $1 did not start" >&2
            exit 1
        fi
        sleep 0.25
    done
    [ "$1" = inner ] && return 0
    port=$(port_of "$1")
    tries=0
    until ssh-keyscan -T 2 -p "$port" 127.0.0.1 2>/dev/null | grep -q " ssh-"; do
        tries=$((tries + 1))
        if [ "$tries" -gt 40 ]; then
            echo "fixture: $1 is not reachable on port $port" >&2
            exit 1
        fi
        sleep 0.25
    done
}

start() {
    name=$1
    publish="-p 127.0.0.1:${2:-}:22"
    case "$name" in
    password | loss | rotate | pin) set -- -e ROLE=password -e PASSWORD=fixture-pass ;;
    noforward) set -- -e ROLE=password -e PASSWORD=fixture-pass -e FORWARDING=no ;;
    kbdint) set -- -e ROLE=kbdint -e PASSWORD=kbd-pass -e CODE=424242 ;;
    keypass) set -- -e ROLE=keypass -e PASSWORD=second-pass -e AUTHORIZED_KEY ;;
    jump) set -- -e ROLE=password -e PASSWORD=jump-pass -e OTHER_PASSWORD=other-pass ;;
    inner)
        set -- -e ROLE=password -e PASSWORD=inner-pass --network "$network" --network-alias inner
        publish=
        ;;
    *)
        echo "fixture: unknown container $name" >&2
        exit 2
        ;;
    esac
    # shellcheck disable=SC2086
    docker run -d --name "$(container "$name")" --label "$label" $publish "$@" "$image" >/dev/null
    if [ "$name" = jump ]; then
        docker network connect "$network" "$(container jump)"
    fi
    wait_ready "$name"
}

case "${1:-}" in
up)
    AUTHORIZED_KEY=$(cat "$TERMOS_DOCKER_STATE/key.pub")
    export AUTHORIZED_KEY
    docker build -q -t "$image" "$here" >/dev/null
    docker network create --internal --label "$label" "$network" >/dev/null
    for name in inner $published; do start "$name"; done
    : > "$TERMOS_DOCKER_STATE/env"
    for name in $published; do
        echo "export $(variable_of "$name")=$(port_of "$name")" >> "$TERMOS_DOCKER_STATE/env"
    done
    ;;
kill)
    docker kill "$(container "${2:?}")" >/dev/null
    ;;
recreate)
    AUTHORIZED_KEY=$(cat "$TERMOS_DOCKER_STATE/key.pub")
    export AUTHORIZED_KEY
    port=$(recorded_port "${2:?}")
    if [ -z "$port" ]; then
        echo "fixture: no recorded port for $2" >&2
        exit 1
    fi
    docker rm -f "$(container "$2")" >/dev/null
    start "$2" "$port"
    ;;
down)
    ids=$(docker ps -aq --filter "label=$label")
    if [ -n "$ids" ]; then
        # shellcheck disable=SC2086
        docker rm -f $ids >/dev/null
    fi
    if docker network inspect "$network" >/dev/null 2>&1; then
        docker network rm "$network" >/dev/null
    fi
    ;;
*)
    echo "usage: fixture.sh up | kill NAME | recreate NAME | down" >&2
    exit 2
    ;;
esac
