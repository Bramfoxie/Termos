#!/bin/sh
# Starts the SSH fixture of TermosSSH, runs the Docker suite of TermosSession
# and removes the run's containers and network on exit. The image stays.
#   run-docker.sh [swift test options...]
# Set DOCKER to the docker CLI if it is not on PATH. Temporary files go under
# TMPDIR. Pass --cache-path to keep SwiftPM caches in a chosen place.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
package=$(cd "$here/.." && pwd)
ssh_package=$(cd "$package/../TermosSSH" && pwd)
fixture="$ssh_package/Tests/Fixtures/docker/fixture.sh"
if [ -n "${DOCKER:-}" ]; then
    TERMOS_DOCKER=$DOCKER
elif command -v docker >/dev/null 2>&1; then
    TERMOS_DOCKER=$(command -v docker)
else
    TERMOS_DOCKER=/Applications/Docker.app/Contents/Resources/bin/docker
fi
TERMOS_DOCKER_STATE=$(mktemp -d "${TMPDIR:-/tmp}/termos-session-docker.XXXXXX")
TERMOS_DOCKER_RUN="termos-session-$$"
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

ssh-keygen -q -t ed25519 -N "" -C termos-fixture -f "$TERMOS_DOCKER_STATE/key"
export TERMOS_DOCKER_KEY="$TERMOS_DOCKER_STATE/key"
"$fixture" up
. "$TERMOS_DOCKER_STATE/env"
export TERMOS_DOCKER_TESTS=1

swift test --package-path "$package" "$@" --filter DockerTests
