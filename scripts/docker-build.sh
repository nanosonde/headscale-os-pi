#!/usr/bin/env bash
# Run scripts/build.sh inside a clean Debian container (same tooling as CI).
#   scripts/docker-build.sh [target]            build one target (default bcm2710)
#   scripts/docker-build.sh --run CMD [ARGS...]  run any command in the build container
# Passes OPENWRT_VERSION / HEADSCALE_VERSION / HEADSCALE_SERIES / KEYMAP / GITHUB_TOKEN /
# HEADSCALE_OS_VERSION / UPGRADE_SIGNING_KEY / SMOKETEST_UPGRADE / BOOT_TIMEOUT / REQUIRE_RELEASE_KEY through.
. "$(dirname "$0")/lib.sh"

image="headscale-os-pi-builder:latest"
if [ "${1:-}" = --run ]; then
	shift
	cmd=("$@")
else
	cmd=(scripts/build.sh "${1:-bcm2710}")
fi

docker build -q -t "$image" -f "$REPO_ROOT/scripts/Dockerfile.builder" "$REPO_ROOT/scripts" >/dev/null

# ssh and ssh-keygen (smoketest) need a passwd entry for the calling uid
passwd="$(mktemp)"
trap 'rm -f "$passwd"' EXIT
printf 'root:x:0:0:root:/root:/bin/sh\nbuilder:x:%s:%s:builder:/tmp:/bin/sh\n' "$(id -u)" "$(id -g)" > "$passwd"
chmod 0644 "$passwd"

# Low nofile limit: the Image Builder's fakeroot (faked) otherwise spins for
# ages iterating over Docker's huge default fd limit.
docker run --rm \
	--ulimit nofile=1024:1024 \
	-u "$(id -u):$(id -g)" \
	-e HOME=/tmp \
	-e OPENWRT_VERSION -e HEADSCALE_VERSION -e HEADSCALE_SERIES -e KEYMAP -e GITHUB_TOKEN \
	-e HEADSCALE_OS_VERSION -e UPGRADE_SIGNING_KEY -e SMOKETEST_UPGRADE -e BOOT_TIMEOUT -e REQUIRE_RELEASE_KEY \
	-v "$passwd:/etc/passwd:ro" \
	-v "$REPO_ROOT:/src" -w /src \
	"$image" "${cmd[@]}"
