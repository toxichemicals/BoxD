#!/bin/bash
# Loads every plausible input-related kernel module, then re-triggers udev.

KVER=$(uname -r)
MODDIR="/lib/modules/$KVER"

# Modules to skip (underscore form). hid_steam takes over the Deck's built-in
# controls and turns off their keyboard/mouse emulation, so it's skipped by default.
SKIP_RE='^(hid_steam)$'

echo "[InputMods] Starting..."

if [ ! -d "$MODDIR" ]; then
    echo "[InputMods] ERROR: $MODDIR not found."
    exit 0
fi

[ -f "$MODDIR/modules.dep" ] || { echo "[InputMods] running depmod..."; depmod -a || true; }

echo "[InputMods] Core input modules..."
for m in evdev mousedev joydev uinput hid hid_generic usbhid i2c_hid i2c_hid_acpi \
         atkbd psmouse i8042 serio_raw; do
    modprobe -q "$m" 2>/dev/null || true
done

echo "[InputMods] Pass 1: drivers matched to detected hardware..."
find /sys/devices -name modalias -type f 2>/dev/null \
    -exec cat {} + 2>/dev/null | sort -u | \
    xargs -r modprobe -b -a -q 2>/dev/null || true

echo "[InputMods] Pass 2: USB host controllers, HID, and input drivers..."
for sub in drivers/usb/host drivers/hid drivers/input; do
    [ -d "$MODDIR/kernel/$sub" ] || continue
    find "$MODDIR/kernel/$sub" -type f -name '*.ko*' | while read -r f; do
        m=$(basename "$f")
        m=${m%.zst}; m=${m%.xz}; m=${m%.gz}; m=${m%.ko}
        m=${m//-/_}
        [[ "$m" =~ $SKIP_RE ]] && continue
        modprobe -q "$m" 2>/dev/null || true
    done
done

echo "[InputMods] Re-triggering udev for input devices..."
udevadm trigger --action=add --subsystem-match=input --subsystem-match=hid 2>/dev/null || true
udevadm settle --timeout=10 2>/dev/null || true

echo "[InputMods] Input devices now present:"
grep -E "Name=" /proc/bus/input/devices
echo "[InputMods] Done."
