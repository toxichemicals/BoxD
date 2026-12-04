#!/bin/bash
set -e

echo "[!] Warning, if you have not installed the kernel modules before, the download may take a while (~3 gb). This script will then continue to then compile the OS."
read -p "[?] Run with QEMU? (y = QEMU, n = build ISO): " ans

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

STEAL_CACHYOS=false
for arg in "$@"; do
    case $arg in
        --steal)
            STEAL_CACHYOS=true
            ;;
    esac
done

echo "[+] Checking for kernel modules in slapinroot..."
if [ ! -d "slapinroot/lib/modules" ]; then
    ARCHIVE=""
    if [ -f "BoxDModules.tar.gz" ]; then
        ARCHIVE="BoxDModules.tar.gz"
    elif [ -f "BoxDModules.tar" ]; then
        ARCHIVE="BoxDModules.tar"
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

# Heyyy
# If you're reading this, and are confused. 
# The explanation, is Xorg needs it. I don't know why this directory isn't automatically put into the git history.
# It's not in .gitignore.
# But we need it.
mkdir -p ./slapinroot/var/log
mkdir -p ./slapinroot/tmp/runtime-root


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
gcc -static boxd.c -o boxd -lpthread
crystal build --release box.cr -o box
cd ..
cd NetworkD
crystal build --release networkd.cr -o networkd
cd ../
cd Tape
cd tape
shards install
crystal build --release tape.cr -o tape
cd ../
cd tapepack
crystal build --release tapepack.cr -o tapepack
cd ../../../
echo "[+] Staging binaries into slapinroot..."
mkdir -p slapinroot/bin slapinroot/usr/bin slapinroot/services

cp BoxdStuff/BoxD/boxd slapinroot/init
chmod +x slapinroot/init

cp BoxdStuff/BoxD/box slapinroot/bin/box
cp BoxdStuff/NetworkD/networkd slapinroot/bin/networkd
chmod +x slapinroot/bin/box slapinroot/bin/networkd

cp BoxdStuff/Tape/tape/tape slapinroot/bin/tape
cp BoxdStuff/Tape/tapepack/tapepack slapinroot/bin/tapepack
chmod +x slapinroot/bin/tape slapinroot/bin/tapepack

# NOTE: neededboot is NOT merged into slapinroot here.
# QEMU path: merged below (single-partition disk, no initramfs).
# ISO path: kept separate; neededboot becomes the initramfs.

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

# QEMU path: unchanged behaviour, neededboot is still merged into the root.
if [ -d "neededboot" ]; then
    cp -r neededboot/. slapinroot/
fi

echo "[+] Creating 4GB partitioned disk image..."
rm -f "$IMG"
dd if=/dev/zero of="$IMG" bs=1M count=4096

echo "[+] Setting up GPT partition table..."
parted -s "$IMG" mklabel gpt
parted -s "$IMG" mkpart ESP fat32 1MiB 512MiB
parted -s "$IMG" mkpart primary ext4 512MiB 100%
parted -s "$IMG" set 1 esp on

echo "[+] Setting up loop device..."
LOOPDEV=$(sudo losetup --find --show -P "$IMG")

cleanup() {
    set +e
    sudo umount "$MNT_ESP" 2>/dev/null || true
    sudo umount "$MNT_ROOT" 2>/dev/null || true
    sudo losetup -d "$LOOPDEV" 2>/dev/null || true
}
trap cleanup EXIT

echo "[+] Formatting partitions..."
sudo mkfs.fat -F32 "${LOOPDEV}p1"
sudo mkfs.ext4 -F "${LOOPDEV}p2"

echo "[+] Mounting partitions..."
mkdir -p "$MNT_ESP" "$MNT_ROOT"
sudo mount "${LOOPDEV}p1" "$MNT_ESP"
sudo mount "${LOOPDEV}p2" "$MNT_ROOT"

echo "[+] Copying slapinroot directly into root partition..."
sudo cp -a slapinroot/. "$MNT_ROOT/"

echo "[+] Installing GRUB EFI on ESP..."
sudo grub-install --target=x86_64-efi --efi-directory="$MNT_ESP" --boot-directory="$MNT_ESP/boot" --removable --no-nvram

echo "[+] Copying kernel to ESP..."
sudo mkdir -p "$MNT_ESP/boot"
sudo cp -L "$KERNEL_SRC" "$MNT_ESP/boot/vmlinuz"

echo "[+] Writing GRUB configuration..."
sudo mkdir -p "$MNT_ESP/boot/grub"
sudo bash -c "cat << 'EOF' > '$MNT_ESP/boot/grub/grub.cfg'
set timeout=5
set default=0

menuentry \"BoxedOS (UEFI + BoxD + Native RootFS)\" {
    linux /boot/vmlinuz root=/dev/vda2 init=/init rw quiet
}
EOF"

echo "[+] Unmounting and cleaning up..."
sudo umount "$MNT_ESP"
sudo umount "$MNT_ROOT"
sudo losetup -d "$LOOPDEV"
trap - EXIT

echo "SUCCESS! Partitioned UEFI disk image ready at '$IMG'."
echo "welcome to boxd os"

qemu-system-x86_64 \
    -enable-kvm \
    -cpu host \
    -m 2048M \
    -drive if=pflash,format=raw,readonly=on,file=./OVMF_CODE_4M.fd \
    -drive file=BoxedOS/disk.img,format=raw,if=none,id=hd0 \
    -device virtio-blk-pci,drive=hd0 \
    -netdev user,id=net0,hostfwd=tcp:127.0.0.1:2222-:22 \
    -device e1000,netdev=net0 \
    -device qemu-xhci \
    -device usb-tablet
else

# ISO path: neededboot = initramfs, slapinroot = separate root partition.
ISO_DIR="iso_build"
OUTPUT_ISO="BoxedOS.iso"
INITRAMFS_SRC="BoxedOS/initramfs.cpio.gz"
INITRAMFS_STAGE="BoxedOS/initramfs_stage"
ROOT_IMG="BoxedOS/slapinroot.ext4"
ROOT_LABEL="SLAPINROOT"

if [ ! -d "neededboot" ]; then
    echo "[!] Error: 'neededboot' directory not found (needed for the initramfs)."
    exit 1
fi

echo "[*] Staging initramfs (neededboot + boxd as /init)..."
rm -rf "$INITRAMFS_STAGE"
mkdir -p "$INITRAMFS_STAGE"
cp -a neededboot/. "$INITRAMFS_STAGE/"
if [ -e "$INITRAMFS_STAGE/init" ]; then
    echo "[!] neededboot already had /init, overriding it with boxd"
fi
cp BoxdStuff/BoxD/boxd "$INITRAMFS_STAGE/init"
chmod +x "$INITRAMFS_STAGE/init"
touch "$INITRAMFS_STAGE/.boxd-initramfs"      # tells boxd to run in switch_root mode
mkdir -p "$INITRAMFS_STAGE"/{proc,sys,dev,newroot}

echo "[*] Packing initramfs (neededboot only, nothing from slapinroot)..."
(cd "$INITRAMFS_STAGE" && find . | cpio -o -H newc --quiet) | gzip -9 > "$INITRAMFS_SRC"

echo "[*] Building slapinroot root-partition image (ext4, label=$ROOT_LABEL)..."
ROOT_BYTES=$(sudo du -sb slapinroot | cut -f1)
# 25% headroom + 256MiB slack, rounded up to whole MiB
ROOT_MIB=$(( (ROOT_BYTES * 125 / 100 / 1048576) + 256 ))
rm -f "$ROOT_IMG"
truncate -s "${ROOT_MIB}M" "$ROOT_IMG"
sudo mkfs.ext4 -F -L "$ROOT_LABEL" -d slapinroot "$ROOT_IMG"
sudo chown "$(id -u):$(id -g)" "$ROOT_IMG"

echo "[*] Preparing ISO staging directory..."
rm -rf "$ISO_DIR"
mkdir -p "$ISO_DIR/boot/grub"

cp -L "$KERNEL_SRC" "$ISO_DIR/boot/bzImage"
cp "$INITRAMFS_SRC" "$ISO_DIR/boot/initramfs.cpio.gz"

echo "[*] Writing GRUB configuration..."
cat << EOF > "$ISO_DIR/boot/grub/grub.cfg"
set timeout=3
set default=0

menuentry "BoxedOS (Custom Linux Init)" {
    linux /boot/bzImage console=tty1 console=ttyS0 root=LABEL=${ROOT_LABEL} rootfstype=ext4 rootwait rw quiet
    initrd /boot/initramfs.cpio.gz
}
EOF

echo "[*] Generating hybrid bootable ISO with slapinroot as its own partition..."
grub-mkrescue -o "$OUTPUT_ISO" "$ISO_DIR" -- \
    -append_partition 3 0x83 "$ROOT_IMG"

echo "[+] Success! ISO generated: $OUTPUT_ISO"
echo "[+] Flash it directly with dd (the slapinroot partition is part of the image)."
echo "[+] Ventoy / -cdrom boots will NOT expose the appended root partition."

fi
