#!/system/bin/sh
# fix_boot_sign.sh - restore the stock Lenovo boot.sig in a boot image.
#
# Device: Lenovo P8 TB-8703F / TB-8703N (MSM8953, locked aboot).
#
# aboot reads one page at
#   sig_off = page_size * (1
#              + ceil(kernel_size  / page_size)
#              + ceil(ramdisk_size / page_size)
#              + ceil(second_size  / page_size)
#              + ceil(dt_size      / page_size))
# If the first byte there is 0x30 (the stock 1320-byte ASN.1 DER boot.sig)
# aboot boots the image; if that page is all zero (magiskboot pads its output
# with zeros, so the signature ends up behind the padding) aboot hits
# ASSERT(0) and reboots into Qualcomm 900E.
#
# This script writes only the 1320-byte signature at sig_off; no other byte of
# the boot partition is touched.
#
# Usage:
#   fix_boot_sign.sh [TARGET] [SIG]
#     TARGET  boot partition or a boot image file
#             (default /dev/block/bootdevice/by-name/boot)
#     SIG     stock boot.sig (default /boot.sig, shipped in the TWRP ramdisk)
#
# Only POSIX tools are used (Toybox / BusyBox / GNU): od -A n -t u4 -j -N,
# dd conv=notrunc, tr, head, wc, cmp, sync.
set -eu

TARGET=${1:-/dev/block/bootdevice/by-name/boot}
SIG=${2:-/boot.sig}

SIG_SIZE=1320
SIG_HEAD=30820524
BOOT_SIG_AUTH_MAX=21112832
BOOT_PART_MAX=67108864

die() {
    echo "fix_boot_sign: ERROR: $*" >&2
    exit 1
}

[ -r "$TARGET" ] || die "cannot read $TARGET"
[ -r "$SIG" ] || die "cannot read $SIG"
[ "$(wc -c < "$SIG" | tr -d ' \t\r\n')" = "$SIG_SIZE" ] \
    || die "$SIG is not $SIG_SIZE bytes"

# Little-endian u32 from the boot image header.  POSIX od options only:
# Toybox's od rejects non-standard flags such as -D.
u32() {
    od -A n -t u4 -j "$1" -N 4 "$TARGET" | tr -d ' \t\r\n'
}

hex4() {
    od -A n -t x1 -j "$1" -N 4 "$2" | tr -d ' \t\r\n' | tr 'A-F' 'a-f'
}

[ "$(head -c 8 "$TARGET")" = "ANDROID!" ] \
    || die "$TARGET does not start with the ANDROID! magic"

KERNEL_SIZE=$(u32 8)
RAMDISK_SIZE=$(u32 16)
SECOND_SIZE=$(u32 24)
PAGE_SIZE=$(u32 36)
DT_SIZE=$(u32 40)

for field in "$KERNEL_SIZE" "$RAMDISK_SIZE" "$SECOND_SIZE" "$PAGE_SIZE" "$DT_SIZE"; do
    case "$field" in
        ''|*[!0-9]*) die "boot header field is not a number: '$field'" ;;
    esac
done

case "$PAGE_SIZE" in
    2048|4096|8192|16384|32768|65536) ;;
    *) die "invalid page_size '$PAGE_SIZE'" ;;
esac
[ "$KERNEL_SIZE" -gt 0 ] || die "kernel_size is zero"
[ "$RAMDISK_SIZE" -gt 0 ] || die "ramdisk_size is zero"

# ceil(size / page_size), POSIX shell arithmetic.
pages() {
    echo $(( ($1 + PAGE_SIZE - 1) / PAGE_SIZE ))
}

SIG_PAGE=$(( 1 + $(pages "$KERNEL_SIZE") + $(pages "$RAMDISK_SIZE") \
              + $(pages "$SECOND_SIZE") + $(pages "$DT_SIZE") ))
SIG_OFF=$(( SIG_PAGE * PAGE_SIZE ))

[ "$SIG_OFF" -le "$BOOT_SIG_AUTH_MAX" ] \
    || die "computed sig_off $SIG_OFF exceeds stock boot.sig authenticated limit $BOOT_SIG_AUTH_MAX"
[ $(( SIG_OFF + SIG_SIZE )) -le "$BOOT_PART_MAX" ] \
    || die "computed sig_off $SIG_OFF is outside the 64 MiB boot partition"

# The stock signature always starts with the same ASN.1 DER header.
[ "$(hex4 0 "$SIG")" = "$SIG_HEAD" ] \
    || die "$SIG does not start with $SIG_HEAD"

echo "fix_boot_sign: target=$TARGET"
echo "fix_boot_sign: sig=$SIG"
echo "fix_boot_sign: kernel=$KERNEL_SIZE ramdisk=$RAMDISK_SIZE second=$SECOND_SIZE dt=$DT_SIZE page=$PAGE_SIZE"
echo "fix_boot_sign: writing $SIG_SIZE bytes at sig_off=$SIG_OFF (page $SIG_PAGE)"

# Toybox dd supports conv=notrunc; keep a fallback for tools that do not
# (without it a regular-file target would be truncated after the signature,
# which is still the correct layout, but notrunc is safer).
if dd if=/dev/null of=/dev/null bs=1 count=0 conv=notrunc 2>/dev/null; then
    dd if="$SIG" of="$TARGET" bs="$PAGE_SIZE" seek="$SIG_PAGE" conv=notrunc
else
    dd if="$SIG" of="$TARGET" bs="$PAGE_SIZE" seek="$SIG_PAGE"
fi
sync

READBACK=$(hex4 "$SIG_OFF" "$TARGET")
[ "$READBACK" = "$SIG_HEAD" ] \
    || die "readback at $SIG_OFF is '$READBACK', expected $SIG_HEAD"

# Full 1320-byte readback when cmp is available (Toybox, BusyBox and GNU
# all support reading FILE1 from stdin as '-'). Read one page-aligned block
# instead of bs=1 skip=$SIG_OFF so block devices are fast and aligned.
if command -v cmp >/dev/null 2>&1; then
    dd if="$TARGET" bs="$PAGE_SIZE" skip="$SIG_PAGE" count=1 2>/dev/null \
        | head -c "$SIG_SIZE" \
        | cmp -s - "$SIG" \
        || die "readback of $SIG_SIZE bytes at $SIG_OFF does not match $SIG"
fi

echo "fix_boot_sign: OK, boot.sig written at $SIG_OFF"
exit 0
