# Build environment for headscale-os-pi (used locally and by GitHub Actions).
FROM debian:trixie-slim
ENV DEBIAN_FRONTEND=noninteractive
RUN apt-get update && apt-get install -y --no-install-recommends \
      build-essential file gawk gettext git libncurses-dev libssl-dev \
      python3 python3-setuptools rsync unzip wget curl ca-certificates zstd xz-utils \
      xsltproc gnupg gpgv cpio \
    # SD card image assembly (rootless): partition table, FAT32, squashfs
      fdisk dosfstools mtools squashfs-tools e2fsprogs \
    # upgrade bundle signatures (usign-compatible)
      signify-openbsd \
    # smoketest (QEMU raspi3b machine)
      openssh-client qemu-system-arm qemu-utils device-tree-compiler \
    # running the image's own arm64 tools on the upgrade bundle (scripts/check-image.sh)
      proot qemu-user \
    # console keymap sources + loadkeys to compile them (scripts/mk-keymaps.sh)
      kbd console-data \
    && rm -rf /var/lib/apt/lists/*
RUN git config --system --add safe.directory '*'
