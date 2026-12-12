#!/bin/sh
# Builds and starts the SSH fixture, runs the Docker integration suite and
# removes the run's containers and network on exit. The image stays for
# the next run.
#   run.sh [--repeat N] [swift test options...]
# Set DOCKER to the docker CLI if it is not on PATH. Temporary files go
# under TMPDIR.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
package=$(cd "$here/../../.." && pwd)
repeat=1
if [ "${1:-}" = --repeat ]; then
    repeat=${2:?}
    shift 2
fi
if [ -n "${DOCKER:-}" ]; then
    TERMOS_DOCKER=$DOCKER
elif command -v docker >/dev/null 2>&1; then
    TERMOS_DOCKER=$(command -v docker)
else
    TERMOS_DOCKER=/Applications/Docker.app/Contents/Resources/bin/docker
fi
TERMOS_DOCKER_STATE=$(mktemp -d "${TMPDIR:-/tmp}/termos-ssh-docker.XXXXXX")
TERMOS_DOCKER_RUN="termos-ssh-$$"
TERMOS_DOCKER_FIXTURE="$here/fixture.sh"
export TERMOS_DOCKER TERMOS_DOCKER_STATE TERMOS_DOCKER_RUN TERMOS_DOCKER_FIXTURE

cleanup() {
    status=$?
    trap - EXIT INT TERM HUP
    "$TERMOS_DOCKER_FIXTURE" down || status=1
    rm -rf "$TERMOS_DOCKER_STATE"
    exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT TERM HUP

ssh-keygen -q -t ed25519 -N "" -C termos-fixture -f "$TERMOS_DOCKER_STATE/key"
export TERMOS_DOCKER_KEY="$TERMOS_DOCKER_STATE/key"
"$TERMOS_DOCKER_FIXTURE" up
. "$TERMOS_DOCKER_STATE/env"
export TERMOS_DOCKER_TESTS=1

cd "$package"
run=1
while [ "$run" -le "$repeat" ]; do
    echo "run.sh: suite run $run of $repeat"
    swift test "$@" --filter DockerTests
    run=$((run + 1))
done
