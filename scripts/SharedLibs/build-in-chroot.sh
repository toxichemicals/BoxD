#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
WORK="$ROOT/work"
BOOTSTRAP="$WORK/archlinux-bootstrap-x86_64.tar.zst"
CHROOT="$WORK/root.x86_64"
BOOTSTRAP_URL="${ARCH_BOOTSTRAP_URL:-https://geo.mirror.pkgbuild.com/iso/latest/archlinux-bootstrap-x86_64.tar.zst}"

if [ "$(id -u)" -eq 0 ]; then
    echo "Run this script as your normal user; it uses sudo only to manage the temporary chroot." >&2
    exit 1
fi
command -v sudo >/dev/null || { echo "sudo is required" >&2; exit 1; }
command -v curl >/dev/null || { echo "curl is required" >&2; exit 1; }
command -v tar >/dev/null || { echo "tar is required" >&2; exit 1; }
command -v zstd >/dev/null || { echo "zstd is required" >&2; exit 1; }

mkdir -p "$WORK"
if [ ! -f "$CHROOT/.boxd-bootstrap-ready" ]; then
    if [ ! -f "$BOOTSTRAP" ]; then
        echo "[shared-libs] Downloading portable Arch build root..."
        curl -fL --retry 3 "$BOOTSTRAP_URL" -o "$BOOTSTRAP"
    fi
    echo "[shared-libs] Extracting the bootstrap as root..."
    sudo rm -rf "$CHROOT"
    sudo tar --zstd -xpf "$BOOTSTRAP" -C "$WORK"
    if [ ! -x "$CHROOT/usr/bin/pacman" ]; then
        echo "Bootstrap archive did not contain $CHROOT/usr/bin/pacman" >&2
        exit 1
    fi
    sudo touch "$CHROOT/.boxd-bootstrap-ready"
fi

KEY="$WORK/xlibre-archlinux.asc"
if [ ! -f "$KEY" ]; then
    curl -fL --retry 3 https://xlibre-arch.github.io/xlibre-archlinux.asc -o "$KEY"
fi

# The bootstrap has no resolver service of its own. Share the host resolver file;
# chroot keeps the host network namespace, so a 127.0.0.53 stub remains reachable.
sudo rm -f "$CHROOT/etc/resolv.conf"
sudo cp -L /etc/resolv.conf "$CHROOT/etc/resolv.conf"

sudo mkdir -p "$CHROOT/mnt/shared"
cleanup_mounts() {
    sudo umount -R "$CHROOT/dev" 2>/dev/null || true
    sudo umount "$CHROOT/proc" 2>/dev/null || true
    sudo umount -R "$CHROOT/sys" 2>/dev/null || true
    sudo umount "$CHROOT/mnt/shared" 2>/dev/null || true
    sudo umount "$CHROOT" 2>/dev/null || true
}
trap cleanup_mounts EXIT INT TERM
# Pacman checks the filesystem mount containing its cache. Make the chroot root
# a mountpoint so that checkspace resolves the correct host filesystem.
sudo mount --bind "$CHROOT" "$CHROOT"
sudo mount --bind "$ROOT" "$CHROOT/mnt/shared"
if [ ! -f "$CHROOT/mnt/shared/sources.txt" ]; then
    echo "Failed to mount the SharedLibs source directory into the bootstrap chroot" >&2
    exit 1
fi
sudo install -m 0644 "$KEY" "$CHROOT/root/xlibre-archlinux.asc"
sudo mount --rbind /dev "$CHROOT/dev"
sudo mount --make-rslave "$CHROOT/dev"
sudo mount -t proc proc "$CHROOT/proc"
sudo mount --rbind /sys "$CHROOT/sys"
sudo mount --make-rslave "$CHROOT/sys"

sudo tee "$CHROOT/etc/pacman.d/mirrorlist" >/dev/null <<'EOF_MIRROR'
Server = https://geo.mirror.pkgbuild.com/$repo/os/$arch
EOF_MIRROR
if ! sudo grep -q '^\[xlibre-stable\]' "$CHROOT/etc/pacman.conf"; then
    sudo tee -a "$CHROOT/etc/pacman.conf" >/dev/null <<'EOF_REPO'

[xlibre-stable]
Server = https://packages.xlibre.net/arch/stable/$arch
SigLevel = Required DatabaseOptional
EOF_REPO
fi
HOST_UID="$(id -u)"
sudo chroot "$CHROOT" /usr/bin/bash -lc "
    set -e
    if [ ! -f /etc/pacman.d/gnupg/trustdb.gpg ]; then pacman-key --init; fi
    pacman-key --populate archlinux
    pacman-key --add /root/xlibre-archlinux.asc
    pacman-key --lsign-key B97F7C613F359424
    pacman -Sy --noconfirm archlinux-keyring
    pacman -Syu --noconfirm --needed base-devel git python sudo
    if ! id builder >/dev/null 2>&1; then useradd -m -u '$HOST_UID' builder; fi
    install -d -m 0755 /etc/sudoers.d
    printf 'builder ALL=(root) NOPASSWD: /usr/bin/pacman\\n' > /etc/sudoers.d/boxd-build
    chmod 0440 /etc/sudoers.d/boxd-build
"
sudo chroot "$CHROOT" /usr/bin/runuser -u builder -- /usr/bin/bash -lc \
    'cd /mnt/shared && python3 build-libraries.py --inside-chroot'
