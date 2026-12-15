#!/bin/sh
# Starts the sudo SSH fixture, runs the SudoDockerTests suite of TermosSession and removes
# the run's containers on exit. The images stay: termos-sudo-ubuntu:26.04 and
# termos-sudo-debian:12. Remove them with `docker image rm`.
#   run-docker-sudo.sh [swift test options...]
# Set DOCKER to the docker CLI if it is not on PATH.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
package=$(cd "$here/.." && pwd)
ssh_package=$(cd "$package/../TermosSSH" && pwd)
fixture="$here/Fixtures/sudo/fixture.sh"
if [ -n "${DOCKER:-}" ]; then
    TERMOS_DOCKER=$DOCKER
elif command -v docker >/dev/null 2>&1; then
    TERMOS_DOCKER=$(command -v docker)
else
    TERMOS_DOCKER=/Applications/Docker.app/Contents/Resources/bin/docker
fi
TERMOS_DOCKER_STATE=$(mktemp -d "${TMPDIR:-/tmp}/termos-sudo-docker.XXXXXX")
TERMOS_DOCKER_RUN="termos-sudo-$$"
TERMOS_DOCKER_FIXTURE=$fixture
export TERMOS_DOCKER TERMOS_DOCKER_STATE TERMOS_DOCKER_RUN TERMOS_DOCKER_FIXTURE

cleanup() {
    status=$?
    trap - EXIT INT TERM HUP
    "$fixture" down || status=1
    rm -rf "$TERMOS_DOCKER_STATE"
    exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT TERM HUP

swift build --package-path "$ssh_package" --product termos-askpass "$@"
TERMOS_ASKPASS_PATH="$ssh_package/.build/debug/termos-askpass"
export TERMOS_ASKPASS_PATH

"$fixture" up
. "$TERMOS_DOCKER_STATE/env"
export TERMOS_DOCKER_TESTS=1

swift test --package-path "$package" "$@" --filter "Sudo.*DockerTests"
