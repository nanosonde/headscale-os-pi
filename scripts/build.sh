#!/usr/bin/env bash
# Build headscale-os-pi for one target with the official OpenWrt Image Builder.
#
#   scripts/build.sh [target]            (default: bcm2710 = Zero 2 W / Pi 3)
#
# Environment:
#   OPENWRT_VERSION      OpenWrt release or "latest" (default latest stable)
#   HEADSCALE_VERSION    headscale release or "latest" (default latest of HEADSCALE_SERIES)
#   KEYMAP               default console keyboard layout (default de-latin1-nodeadkeys;
#                        "us" or empty = the kernel's built-in US layout)
#   UPGRADE_SIGNING_KEY  usign/signify secret key (file content) that signs the
#                        upgrade bundle. Unset: build/upgrade-signing.sec, created on
#                        first use (see scripts/gen-signing-key.sh).
#   BUILD_DIR            work/cache directory (default ./build)
#   OUT_DIR              output directory (default ./out/<target>)
#
# Outputs (in OUT_DIR):
#   headscale-os-pi-<target>.img.xz          SD card image (Raspberry Pi Imager, Etcher, dd)
#   headscale-os-pi-<target>.hsup            signed A/B upgrade bundle
#   headscale-os-pi-<target>.manifest        installed OpenWrt packages
#   headscale-os-pi-<target>-build-info.env  resolved versions
#   SHA256SUMS
. "$(dirname "$0")/lib.sh"

load_target "${1:-bcm2710}"
BUILD_DIR="$(realpath -m "${BUILD_DIR:-$REPO_ROOT/build}")"
OUT_DIR="$(realpath -m "${OUT_DIR:-$REPO_ROOT/out/$TARGET}")"

KEYMAP="${KEYMAP-de-latin1-nodeadkeys}"
[[ "$KEYMAP" =~ ^[A-Za-z0-9_.+-]*$ ]] || die "invalid KEYMAP '$KEYMAP'"

eval "$("$REPO_ROOT/scripts/resolve-versions.sh" "${OPENWRT_VERSION:-latest}" "${HEADSCALE_VERSION:-latest}")"
GIT_SHA="$(git -C "$REPO_ROOT" rev-parse --short HEAD 2>/dev/null || echo unknown)"
BUILD_DATE="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
HEADSCALE_OS_VERSION="${HEADSCALE_OS_VERSION:-owrt${OPENWRT_VERSION}-hs${HEADSCALE_VERSION}-${GIT_SHA}}"
NAME="headscale-os-pi-$TARGET"
log "Target $TARGET ($IB_TARGET, $BOARDS): OpenWrt $OPENWRT_VERSION, headscale $HEADSCALE_VERSION, keymap ${KEYMAP:-us (kernel default)}"

mkdir -p "$BUILD_DIR/cache" "$OUT_DIR"
rm -f "$OUT_DIR"/*

# --- 0. upgrade signing key ------------------------------------------------------
keydir="$BUILD_DIR/keys-$TARGET"
rm -rf "$keydir"
mkdir -p "$keydir"
chmod 0700 "$keydir"
if [ -n "${UPGRADE_SIGNING_KEY:-}" ]; then
	printf '%s\n' "$UPGRADE_SIGNING_KEY" > "$keydir/signing.sec"
	log "Upgrade bundles are signed with UPGRADE_SIGNING_KEY"
else
	if [ ! -s "$BUILD_DIR/upgrade-signing.sec" ]; then
		"$REPO_ROOT/scripts/gen-signing-key.sh" "$BUILD_DIR/upgrade-signing" >/dev/null
		log "Created a local upgrade signing key: $BUILD_DIR/upgrade-signing.sec"
	fi
	cp "$BUILD_DIR/upgrade-signing.sec" "$keydir/signing.sec"
	log "Upgrade bundles are signed with the LOCAL key $BUILD_DIR/upgrade-signing.sec"
fi
python3 -I "$REPO_ROOT/scripts/signify-pub.py" "$keydir/signing.sec" > "$keydir/signing.pub" \
	|| die "UPGRADE_SIGNING_KEY is not a usign/signify secret key without passphrase"

# --- 1. Image Builder ----------------------------------------------------------
ib_tar="$("$REPO_ROOT/scripts/fetch-imagebuilder.sh" "$OPENWRT_VERSION" "$IB_TARGET" "$BUILD_DIR/cache")"
ib_dir="$BUILD_DIR/ib-$OPENWRT_VERSION-$IB_TARGET_DASH"
rm -rf "$ib_dir"
mkdir -p "$ib_dir"
log "Extracting Image Builder"
tar -xf "$ib_tar" -C "$ib_dir" --strip-components=1
mkdir -p "$ib_dir/tmp"
# Only the squashfs image is used; room for headscale in OpenWrt's rootfs partition.
sed -i -e 's/^CONFIG_TARGET_ROOTFS_EXT4FS=y/# CONFIG_TARGET_ROOTFS_EXT4FS is not set/' \
	-e 's/^CONFIG_TARGET_ROOTFS_PARTSIZE=.*/CONFIG_TARGET_ROOTFS_PARTSIZE=240/' "$ib_dir/.config"
# Image Builder 25.12.6 takes everything between the first two "=" of a package's tags as its
# ABI version. Since the feeds carry more tags ("openwrt:abiversion=20201210 openwrt:section=libs"),
# that yields a bogus package "openwrt:section". Read only the ABI version. No-op once fixed upstream.
sed -i "s/| grep openwrt:abiversion | awk -F= '{print \$\$2; exit}'/| grep -o 'openwrt:abiversion=[^ ]*' | head -n 1 | cut -d= -f2/" "$ib_dir/Makefile"

# --- 2. rootfs overlay -----------------------------------------------------------
overlay="$BUILD_DIR/overlay-$TARGET"
rm -rf "$overlay"
cp -a "$REPO_ROOT/files" "$overlay"
"$REPO_ROOT/scripts/fetch-headscale.sh" "$HEADSCALE_VERSION" "$HEADSCALE_ARCH" "$overlay/usr/bin/headscale"
cat > "$overlay/etc/headscale-os-release" <<EOF
HEADSCALE_OS_VERSION="$HEADSCALE_OS_VERSION"
HEADSCALE_OS_TARGET="$TARGET"
HEADSCALE_OS_BOARDS="$BOARDS"
HEADSCALE_OS_TRYBOOT="$TRYBOOT"
OPENWRT_VERSION="$OPENWRT_VERSION"
HEADSCALE_VERSION="$HEADSCALE_VERSION"
GIT_SHA="$GIT_SHA"
BUILD_DATE="$BUILD_DATE"
EOF
"$REPO_ROOT/scripts/mk-keymaps.sh" "$overlay/usr/share/keymaps"
if [ -n "$KEYMAP" ]; then
	[ -f "$overlay/usr/share/keymaps/$KEYMAP.bmap" ] || die "unknown KEYMAP '$KEYMAP' (available: $overlay/usr/share/keymaps/)"
	mkdir -p "$overlay/etc/headscale-os"
	echo "$KEYMAP" > "$overlay/etc/headscale-os/keymap"
fi
# trusted upgrade keys: the repository's plus the one signing this build
mkdir -p "$overlay/etc/headscale-os/upgrade-keys"
for k in "$REPO_ROOT"/config/keys/upgrade/*.pub "$keydir/signing.pub"; do
	[ -f "$k" ] || continue
	cp "$k" "$overlay/etc/headscale-os/upgrade-keys/$(python3 -I "$REPO_ROOT/scripts/signify-pub.py" --fingerprint "$k")"
done
chmod -R go-w "$overlay"

# --- 3. packages -----------------------------------------------------------------
packages="$(sed -e 's/#.*//' "$REPO_ROOT/config/packages.common" | xargs) ${TARGET_PACKAGES:-}"
log "Packages: $packages"

# --- 4. make image ---------------------------------------------------------------
log "Running Image Builder"
make -C "$ib_dir" image \
	PROFILE="$PROFILE" \
	PACKAGES="$packages" \
	FILES="$overlay" \
	EXTRA_IMAGE_NAME=headscale-os \
	>"$BUILD_DIR/imagebuilder-$TARGET.log" 2>&1 \
	|| { tail -n 40 "$BUILD_DIR/imagebuilder-$TARGET.log" >&2; die "Image Builder failed (full log: $BUILD_DIR/imagebuilder-$TARGET.log)"; }

bin="$ib_dir/bin/targets/$IB_TARGET"
factory="$(ls "$bin"/*-headscale-os-*"$PROFILE"-squashfs-factory.img.gz 2>/dev/null | head -n1)"
manifest="$(ls "$bin"/*-headscale-os-*"$PROFILE".manifest 2>/dev/null | head -n1)"
[ -f "$factory" ] || die "squashfs factory image not produced (see $BUILD_DIR/imagebuilder-$TARGET.log)"
cp "$manifest" "$OUT_DIR/$NAME.manifest"

# --- 5. SD card image + upgrade payload ---------------------------------------------
work="$BUILD_DIR/image-$TARGET"
"$REPO_ROOT/scripts/mk-sdimage.sh" "$factory" "$work" "$OUT_DIR/$NAME.img" "$HEADSCALE_OS_VERSION"

# --- 6. upgrade bundle -----------------------------------------------------------------
"$REPO_ROOT/scripts/mk-upgrade-bundle.sh" "$work" "$keydir/signing.sec" "$OUT_DIR/$NAME.hsup" \
	"$TARGET" "$HEADSCALE_OS_VERSION" "$OPENWRT_VERSION" "$HEADSCALE_VERSION"

log "Compressing SD card image"
xz -T0 -6 -f "$OUT_DIR/$NAME.img"

# --- 7. metadata -----------------------------------------------------------------
cat > "$OUT_DIR/$NAME-build-info.env" <<EOF
TARGET=$TARGET
HEADSCALE_OS_VERSION=$HEADSCALE_OS_VERSION
OPENWRT_VERSION=$OPENWRT_VERSION
HEADSCALE_VERSION=$HEADSCALE_VERSION
KEYMAP=$KEYMAP
GIT_SHA=$GIT_SHA
BUILD_DATE=$BUILD_DATE
UPGRADE_KEY=$(python3 -I "$REPO_ROOT/scripts/signify-pub.py" --fingerprint "$keydir/signing.pub")
EOF
rm -rf "$keydir"
(cd "$OUT_DIR" && sha256sum -- * > SHA256SUMS.tmp && mv SHA256SUMS.tmp SHA256SUMS)

log "Done:"
ls -lh "$OUT_DIR" >&2
