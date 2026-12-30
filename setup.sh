#!/bin/bash
set -e

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
TAPE_UTILS_REPO="${TAPE_UTILS_REPO:-https://github.com/toxichemicals/tape-utils.git}"
TAPE_UTILS_REF="${TAPE_UTILS_REF:-main}"
TAPE_UTILS_DIR="${TAPE_UTILS_DIR:-}"
OWN_TAPE_UTILS_DIR=false
if [ -z "$TAPE_UTILS_DIR" ]; then
    TAPE_UTILS_DIR="$(mktemp -d)"
    OWN_TAPE_UTILS_DIR=true
fi
cleanup_tape_utils() {
    if [ "$OWN_TAPE_UTILS_DIR" = true ]; then rm -rf "$TAPE_UTILS_DIR"; fi
}
trap cleanup_tape_utils EXIT
if [ -d "$TAPE_UTILS_DIR/.git" ]; then
    git -C "$TAPE_UTILS_DIR" fetch --depth 1 origin "$TAPE_UTILS_REF"
    git -C "$TAPE_UTILS_DIR" checkout --detach FETCH_HEAD
else
    git clone --depth 1 --branch "$TAPE_UTILS_REF" "$TAPE_UTILS_REPO" "$TAPE_UTILS_DIR"
fi

# Existing setup continues below. Use SCRIPT_DIR for repo-relative operations.
cd "$SCRIPT_DIR"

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
        --steal) STEAL_CACHYOS=true ;;
    esac
done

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
gcc -static boxd.c -o boxd -lpthread
crystal build --release box.cr -o box
cd ../NetworkD
crystal build --release networkd.cr -o networkd
cd "$TAPE_UTILS_DIR/tape"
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

