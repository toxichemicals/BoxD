#!/usr/bin/env bash
set -euo pipefail

TARGET_DIR="./slapinroot"
ARCHIVE="./slapinroot-large.tar.zst"
THRESHOLD_BYTES=73400320 # 70 * 1024 * 1024

if [ ! -d "$TARGET_DIR" ]; then
echo "Error: $TARGET_DIR does not exist in current directory ($(pwd))." >&2
exit 1
fi

listfile="$(mktemp)"
relfile="$(mktemp)"
trap 'rm -f "$listfile" "$relfile"' EXIT

find "$TARGET_DIR" -type f -size +"${THRESHOLD_BYTES}c" \
| sed 's|^\./||' \
| sort -u > "$listfile"

count="$(wc -l < "$listfile")"
if [ "$count" -eq 0 ]; then
echo "No files larger than 70MB found in $TARGET_DIR."
exit 0
fi

echo "Found $count file(s) larger than 70MB:"
while IFS= read -r file; do
size_bytes="$(stat -c '%s' "./$file")"
size_mb="$(awk -v b="$size_bytes" 'BEGIN { printf "%.2f", b / 1048576 }')"
printf "  %s MB  ./%s\n" "$size_mb" "$file"
sed 's|^\./slapinroot/||' <<< "./$file" >> "$relfile"
done < "$listfile"

tar --zstd -cf "$ARCHIVE" -C "$TARGET_DIR" -T "$relfile"

while IFS= read -r file; do
if git ls-files --error-unmatch "./$file" >/dev/null 2>&1; then
    git rm --cached -- "./$file"
fi
if [ ! -f "./.gitignore" ] || ! grep -qxF "$file" "./.gitignore"; then
    printf '%s\n' "$file" >> "./.gitignore"
fi
done < "$listfile"

if [ ! -f "./.gitignore" ] || ! grep -qxF "$ARCHIVE" "./.gitignore"; then
printf '%s\n' "$ARCHIVE" >> "./.gitignore"
fi

echo "Packed $count file(s) into $ARCHIVE ($(du -h "$ARCHIVE" | awk '{print $1}')) and untracked them from Git."
