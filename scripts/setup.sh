#!/bin/bash
set -e

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
TAPE_UTILS_REPO="${TAPE_UTILS_REPO:-https://github.com/toxichemicals/tape-utils.git}"
TAPE_UTILS_REF="${TAPE_UTILS_REF:-main}"
TAPE_UTILS_DIR="${TAPE_UTILS_DIR:-}"
BOXD_INIT_REPO="${BOXD_INIT_REPO:-https://github.com/toxichemicals/BoxD-init.git}"
BOXD_INIT_REF="${BOXD_INIT_REF:-main}"
BOXD_INIT_DIR="${BOXD_INIT_DIR:-}"
OWN_TAPE_UTILS_DIR=false
OWN_BOXD_INIT_DIR=false
if [ -z "$TAPE_UTILS_DIR" ]; then
    TAPE_UTILS_DIR="$(mktemp -d)"
    OWN_TAPE_UTILS_DIR=true
fi
if [ -z "$BOXD_INIT_DIR" ]; then
    BOXD_INIT_DIR="$(mktemp -d)"
    OWN_BOXD_INIT_DIR=true
fi
cleanup_tape_utils() {
    if [ "$OWN_TAPE_UTILS_DIR" = true ]; then rm -rf "$TAPE_UTILS_DIR"; fi
}
cleanup_boxd_init() {
    if [ "$OWN_BOXD_INIT_DIR" = true ]; then rm -rf "$BOXD_INIT_DIR"; fi
}
trap 'cleanup_tape_utils; cleanup_boxd_init' EXIT
if [ -d "$TAPE_UTILS_DIR/.git" ]; then
    git -C "$TAPE_UTILS_DIR" fetch --depth 1 origin "$TAPE_UTILS_REF"
    git -C "$TAPE_UTILS_DIR" checkout --detach FETCH_HEAD
else
    git clone --depth 1 --branch "$TAPE_UTILS_REF" "$TAPE_UTILS_REPO" "$TAPE_UTILS_DIR"
fi
if [ -d "$BOXD_INIT_DIR/.git" ]; then
    git -C "$BOXD_INIT_DIR" fetch --depth 1 origin "$BOXD_INIT_REF"
    git -C "$BOXD_INIT_DIR" checkout --detach FETCH_HEAD
else
    git clone --depth 1 --branch "$BOXD_INIT_REF" "$BOXD_INIT_REPO" "$BOXD_INIT_DIR"
fi

# Run all project-relative build steps from the repository root.
cd "$SCRIPT_DIR"

echo "[!] Warning, if you have not installed the kernel modules before, the download may take a while (~3 gb). This script will then continue to then compile the OS."
RUN_QEMU=false
STEAL_CACHYOS=false
ans=""
for arg in "$@"; do
    case "$arg" in
        --qemu) RUN_QEMU=true ;;
        --steal) STEAL_CACHYOS=true ;;
    esac
done
if [ "$RUN_QEMU" = true ]; then
    ans=y
else
    read -p "[?] Run with QEMU? (y = QEMU, n = build ISO): " ans
fi

varurl='https://drive.usercontent.google.com/download?id=1uV118dbrWDvCm7_wlwjNoe5K174Ib80v&export=download&authuser=0&confirm=t&uuid=4aebb446-6549-4e5b-aa26-c3383fa6d0a6&at=AMrWOn2A_9VrQqCf-bgmkUBfHA8Q%3A1791116325640'
varout='BoxDModules.tar.gz'

if [ -f "$varout" ]; then
    echo "[+] Kernel modules already present, skipping download"
else
    echo "[+] Downloading kernel modules..."
    curl -L --fail --progress-bar "$varurl" -o "$varout"
    echo "[+] Downloaded: $varout"
fi

large_id='1mDO0Y3geMe_w8Y8ozDwNp2ITgtmLN6sS'
large_url="https://drive.usercontent.google.com/download?id=${large_id}&export=download&confirm=t"
large_out='slapinroot-large.tar.zst'

if [ -f "$large_out" ]; then
    echo "[+] Large slapinroot archive already present, skipping download"
else
    echo "[+] Downloading large slapinroot archive..."
    curl -L --fail --progress-bar "$large_url" -o "$large_out"
    echo "[+] Downloaded: $large_out"
fi

icons_id='1B9bQRzlXhtfWAMli7wSoL0lcjnWHalRO'
icons_url="https://drive.usercontent.google.com/download?id=${icons_id}&export=download&confirm=t"
icons_out='icons.tar.zst'

if [ -f "$icons_out" ]; then
    echo "[+] Icons archive already present, skipping download"
else
    echo "[+] Downloading icons archive..."
    curl -L --fail --progress-bar "$icons_url" -o "$icons_out"
    echo "[+] Downloaded: $icons_out"
fi

mkdir -p BoxedOS
WORK_DIR="BoxedOS"
IMG="$WORK_DIR/disk.img"
MNT_ESP="$WORK_DIR/esp_mnt"
MNT_ROOT="$WORK_DIR/root_mnt"

echo "[+] Checking for kernel modules in slapinroot..."
if [ ! -d "slapinroot/lib/modules" ]; then
    ARCHIVE=""
    if [ -f "BoxDModules.tar.gz" ]; then ARCHIVE="BoxDModules.tar.gz"
    elif [ -f "BoxDModules.tar" ]; then ARCHIVE="BoxDModules.tar"
    fi
    if [ -n "$ARCHIVE" ]; then
        echo "[+] Found $ARCHIVE, extracting modules..."
        tar -xf "$ARCHIVE"
        mkdir -p slapinroot/lib
        if [ -d "BoxDModules/lib/modules" ]; then
            cp -r BoxDModules/lib/modules slapinroot/lib/
            rm -rf BoxDModules
        elif [ -d "lib/modules" ]; then
            cp -r lib/modules slapinroot/lib/
            rm -rf lib
        else
            echo "[!] Warning: Extracted structure unexpected, attempting direct move..."
            mv lib/modules slapinroot/lib/ 2>/dev/null || true
        fi
    else
        echo "[!] Error: Kernel modules not found at 'slapinroot/lib/modules' and archive is missing."
        exit 1
    fi
fi

mkdir -p ./slapinroot/var/log ./slapinroot/tmp/runtime-root

echo "[+] Checking for large files (>70MB) in slapinroot..."
if [ -f "slapinroot-large.tar.zst" ] && [ -z "$(find slapinroot -type f -size +73400320c 2>/dev/null | head -n 1)" ]; then
    echo "[+] Extracting slapinroot-large.tar.zst into slapinroot..."
    mkdir -p slapinroot
    tar --zstd -xf slapinroot-large.tar.zst -C slapinroot
fi

echo "[+] Checking for icons in slapinroot..."
if [ -f "$icons_out" ] && [ -z "$(ls -A slapinroot/usr/share/icons 2>/dev/null)" ]; then
    echo "[+] Extracting $icons_out into slapinroot..."
    mkdir -p slapinroot
    tar --zstd -xf "$icons_out" -C slapinroot
fi

echo "[+] Building BoxD components..."
cd BoxdStuff/BoxD
gcc -static "$BOXD_INIT_DIR/boxd.c" -o boxd -lpthread
crystal build --release "$BOXD_INIT_DIR/box.cr" -o box
cd ../NetworkD
crystal build --release networkd.cr -o networkd
cd "$TAPE_UTILS_DIR"
./build.sh
cd "$SCRIPT_DIR"

echo "[+] Staging binaries into slapinroot..."
mkdir -p slapinroot/bin slapinroot/usr/bin slapinroot/services
cp BoxdStuff/BoxD/boxd slapinroot/init
chmod +x slapinroot/init
cp BoxdStuff/BoxD/box slapinroot/bin/box
cp BoxdStuff/NetworkD/networkd slapinroot/bin/networkd
chmod +x slapinroot/bin/box slapinroot/bin/networkd
cp "$TAPE_UTILS_DIR/builds/tape" slapinroot/bin/tape
cp "$TAPE_UTILS_DIR/builds/tapepack" slapinroot/bin/tapepack
chmod +x slapinroot/bin/tape slapinroot/bin/tapepack

echo "[+] Building shared libraries from Arch and XLibre package sources..."
SHARED_LIBS_DIR="$SCRIPT_DIR/scripts/SharedLibs"
(
    cd "$SHARED_LIBS_DIR"
    "$TAPE_UTILS_DIR/builds/tapepack"
)
SHARED_LIBS_PACKAGE="$SHARED_LIBS_DIR/boxd-shared-libs.tar.zst"
SHARED_LIBS_STAGE="$(mktemp -d)"
trap 'rm -rf "$SHARED_LIBS_STAGE"; cleanup_tape_utils; cleanup_boxd_init' EXIT
tar --zstd -xf "$SHARED_LIBS_PACKAGE" -C "$SHARED_LIBS_STAGE"
echo "[+] Replacing old shared-library files with source-built package outputs..."
if [ ! -f "$SHARED_LIBS_STAGE/remove-old-paths.txt" ]; then
    echo "[!] Shared-library package is missing remove-old-paths.txt" >&2
    exit 1
fi
while IFS= read -r old_library; do
    [ -n "$old_library" ] || continue
    case "$old_library" in
        /*) relative_library="${old_library#/}" ;;
        *) echo "[!] Invalid shared-library path in remove list: $old_library" >&2; exit 1 ;;
    esac
    case "/$relative_library/" in
        */../*|*//*) echo "[!] Unsafe shared-library path in remove list: $old_library" >&2; exit 1 ;;
    esac
    rm -f -- "slapinroot/$relative_library"
done < "$SHARED_LIBS_STAGE/remove-old-paths.txt"
tar --zstd -xf "$SHARED_LIBS_STAGE/rootfs-libs.tar.zst" -C slapinroot
rm -rf "$SHARED_LIBS_STAGE"

if [ -d "neededboot" ]; then
    cp -r neededboot/. slapinroot/
fi

if [ "$STEAL_CACHYOS" = true ]; then
    echo "[+] Stealing CachyOS kernel from host..."
    KERNEL_SRC="/boot/vmlinuz-linux-cachyos"
    if [ ! -f "$KERNEL_SRC" ]; then
        echo "[!] Error: CachyOS kernel not found at $KERNEL_SRC"
        exit 1
    fi
else
    echo "[+] Using default custom NewKernel..."
    KERNEL_SRC="NewKernel"
    if [ ! -f "$KERNEL_SRC" ]; then
        echo "[!] Error: 'NewKernel' not found in project root."
        exit 1
    fi
fi

if [ "$ans" = "y" ] || [ "$ans" = "Y" ]; then
    echo "[+] Creating 4GB partitioned disk image..."
    rm -f "$IMG"
    dd if=/dev/zero of="$IMG" bs=1M count=4096
    parted -s "$IMG" mklabel gpt
    parted -s "$IMG" mkpart ESP fat32 1MiB 512MiB
    parted -s "$IMG" mkpart primary ext4 512MiB 100%
    parted -s "$IMG" set 1 esp on

    LOOPDEV=$(sudo losetup --find --show -P "$IMG")
    cleanup() {
        set +e
        sudo umount "$MNT_ESP" 2>/dev/null || true
        sudo umount "$MNT_ROOT" 2>/dev/null || true
        sudo losetup -d "$LOOPDEV" 2>/dev/null || true
    }
    trap cleanup EXIT

    sudo mkfs.fat -F32 "${LOOPDEV}p1"
    sudo mkfs.ext4 -F "${LOOPDEV}p2"
    mkdir -p "$MNT_ESP" "$MNT_ROOT"
    sudo mount "${LOOPDEV}p1" "$MNT_ESP"
    sudo mount "${LOOPDEV}p2" "$MNT_ROOT"
    sudo cp -a slapinroot/. "$MNT_ROOT/"
    sudo grub-install --target=x86_64-efi --efi-directory="$MNT_ESP" --boot-directory="$MNT_ESP/boot" --removable --no-nvram
    sudo mkdir -p "$MNT_ESP/boot/grub"
    sudo cp -L "$KERNEL_SRC" "$MNT_ESP/boot/vmlinuz"
    sudo bash -c "cat > '$MNT_ESP/boot/grub/grub.cfg' <<'GRUBCFG'
set timeout=5
set default=0
menuentry 'BoxedOS (UEFI + BoxD + Native RootFS)' {
    linux /boot/vmlinuz root=/dev/vda2 init=/init rw quiet
}
GRUBCFG"
    cleanup
    trap - EXIT
    echo "[+] Disk image ready at $IMG; launching QEMU..."
    qemu-system-x86_64 \
        -enable-kvm -cpu host -m 2048M \
        -drive if=pflash,format=raw,readonly=on,file="$SCRIPT_DIR/OVMF_CODE_4M.fd" \
        -drive file="$IMG",format=raw,if=virtio \
        -netdev user,id=net0 -device e1000,netdev=net0
else
    ISO_DIR="iso_build"
    OUTPUT_ISO="BoxedOS.iso"
    INITRAMFS_SRC="$WORK_DIR/initramfs.cpio"
    echo "[*] Packing slapinroot into initramfs..."
    (cd slapinroot && find . | cpio -o -H newc --quiet) > "$INITRAMFS_SRC"
    rm -rf "$ISO_DIR"
    mkdir -p "$ISO_DIR/boot/grub"
    cp -L "$KERNEL_SRC" "$ISO_DIR/boot/bzImage"
    cp "$INITRAMFS_SRC" "$ISO_DIR/boot/initramfs.cpio"
    cat > "$ISO_DIR/boot/grub/grub.cfg" <<'GRUBCFG'
set timeout=3
set default=0
menuentry 'BoxedOS (Custom Linux Init)' {
    linux /boot/bzImage console=tty1 console=ttyS0 quiet
    initrd /boot/initramfs.cpio
}
GRUBCFG
    grub-mkrescue -o "$OUTPUT_ISO" "$ISO_DIR"
    echo "[+] Success! ISO generated: $OUTPUT_ISO"
fi
