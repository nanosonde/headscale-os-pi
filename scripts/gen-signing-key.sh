#!/usr/bin/env bash
# Create a key pair that signs headscale-os-pi upgrade bundles (.hsup).
#   gen-signing-key.sh <basename>      writes <basename>.sec and <basename>.pub
#
# Images trust every public key in config/keys/upgrade/*.pub plus the key that
# signed their own build. For releases:
#   1. scripts/docker-build.sh --run scripts/gen-signing-key.sh build/release-key
#   2. store the CONTENT of build/release-key.sec as the GitHub Actions secret
#      UPGRADE_SIGNING_KEY, then delete the file (or keep it offline)
#   3. commit build/release-key.pub as config/keys/upgrade/<name>.pub
# Needs signify-openbsd (in the build container).
. "$(dirname "$0")/lib.sh"

base="${1:?usage: gen-signing-key.sh <basename>}"
command -v signify-openbsd >/dev/null || die "signify-openbsd not found (run it with: scripts/docker-build.sh --run $0 $base)"
[ -e "$base.sec" ] && die "$base.sec exists"
(umask 077; signify-openbsd -G -n -c "headscale-os-pi upgrade signing key" -p "$base.pub" -s "$base.sec")
log "Key pair: $base.sec (secret), $base.pub (public, fingerprint $(python3 -I "$REPO_ROOT/scripts/signify-pub.py" --fingerprint "$base.pub"))"
