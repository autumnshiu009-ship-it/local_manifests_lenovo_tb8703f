#!/usr/bin/env bash
# Build the fixed-signature Treble TWRP 3.7.1_12-0 image for the Lenovo P8.
#
# The P8's locked aboot (TB-8703F / TB-8703N, MSM8953) reads one page at
#   sig_off = page_size * (1 + ceil(kernel/page) + ceil(ramdisk/page)
#                            + ceil(second/page) + ceil(dt/page))
# and requires the stock 1320-byte ASN.1 DER boot.sig exactly there.  A plain
# `cat boot.img boot.sig` only works while the boot image ends exactly at
# sig_off; magiskboot repacks pad their output with zeros, which pushes the
# signature behind the padding and makes aboot assert / reboot to 900E.
#
# This script takes the verified TWRP image that already boots on the device,
# injects the stock signature and a TWRP GUI helper into the ramdisk, patches
# the existing portrait.xml (Sign Boot entry), repacks, truncates to the exact
# sig_off of the *new* header and appends boot.sig there.
#
# Inputs (overridable via env):
#   P8_TWRP_BASE     base signed TWRP image  (default <project>/twrp-base.img)
#   P8_BOOT_SIG      stock boot.sig          (default <project>/boot.sig, or BOOT_SIG)
#   P8_FIX_BOOT_SIGN /sbin helper source     (default scripts/fix_boot_sign.sh)
#   P8_MAGISKBOOT    host magiskboot         (default magiskboot in PATH, or tools/magiskboot)
#   P8_OUT_DIR       output directory        (default <project>/out)
#   P8_TWRP_SIGNBOOT_OUT  explicit output path
#
# Output (default):
#   out/twrp-3.7.1_12-0-treble-signboot-signed.img
#
# The base image, the boot partition and the connected device are never
# modified by this script; everything happens in a temporary directory.
set -euo pipefail

PROJ=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
BASE=${P8_TWRP_BASE:-$PROJ/twrp-base.img}
BOOT_SIG="${P8_BOOT_SIG:-${BOOT_SIG:-$PROJ/boot.sig}}"
FIX_SCRIPT=${P8_FIX_BOOT_SIGN:-$PROJ/scripts/fix_boot_sign.sh}
if [ -n "${P8_MAGISKBOOT:-}" ]; then
    MAGISKBOOT="$P8_MAGISKBOOT"
elif command -v magiskboot >/dev/null 2>&1; then
    MAGISKBOOT="$(command -v magiskboot)"
else
    MAGISKBOOT="$PROJ/tools/magiskboot"
fi
OUT_DIR=${P8_OUT_DIR:-$PROJ/out}
OUT=${P8_TWRP_SIGNBOOT_OUT:-$OUT_DIR/twrp-3.7.1_12-0-treble-signboot-signed.img}

BOOT_SIG_SIZE=1320
BOOT_SIG_SHA256=2168e5a60b042f4960e6058c52756678be29d5a1f74f49d3225cba7d6baf4a8b
BOOT_SIG_HEAD=30820524
BOOT_PART_MAX=67108864   # recovery partition size
MAGISKBOOT_SHA256=599c35fa402977e8e402cfe24a9671d7def386488dbcfe1aa2e47248802eaca4

WORK=$(mktemp -d "${TMPDIR:-/tmp}/p8-twrp-signboot.XXXXXX")
trap 'rm -rf "$WORK"' EXIT

log() { echo "[p8-twrp-signboot] $*"; }
die() { echo "[p8-twrp-signboot] ERROR: $*" >&2; exit 1; }
sha256() { sha256sum "$1" | awk '{print $1}'; }
size() { stat -c%s "$1"; }
hex_at() { od -A n -t x1 -j "$2" -N "$3" "$1" | tr -d '[:space:]' | tr 'A-F' 'a-f'; }

# Print the AOSP v0 header fields the way aboot sees them.  For header v0 the
# u32 at offset 40 is dt_size (aboot); AOSP's mkbootimg calls the same slot
# header_version, which must be 0 here.
parse_boot_header() {
    python3 - "$1" <<'PY'
import hashlib
import struct
import sys

path = sys.argv[1]
data = open(path, "rb").read()
if len(data) < 64 or data[:8] != b"ANDROID!":
    sys.exit(f"{path}: not an Android boot image (bad ANDROID! magic)")

def u32(off):
    return struct.unpack_from("<I", data, off)[0]

kernel_size = u32(8)
ramdisk_size = u32(16)
second_size = u32(24)
page_size = u32(36)
dt_size = u32(40)
if page_size not in (512, 1024, 2048, 4096, 8192, 16384, 32768, 65536):
    sys.exit(f"{path}: invalid page_size {page_size}")
pages = lambda n: (n + page_size - 1) // page_size
sig_page = 1 + pages(kernel_size) + pages(ramdisk_size) + pages(second_size) + pages(dt_size)
# cmdline[512] + extra_cmdline[1024]; id[8] (576..608) is a checksum and
# legitimately changes on repack, so it is excluded.
params_sha = hashlib.sha256(data[64:576] + data[608:1632]).hexdigest()
print(f"KERNEL_SIZE={kernel_size}")
print(f"RAMDISK_SIZE={ramdisk_size}")
print(f"SECOND_SIZE={second_size}")
print(f"PAGE_SIZE={page_size}")
print(f"DT_SIZE={dt_size}")
print(f"SIG_PAGE={sig_page}")
print(f"SIG_OFF={sig_page * page_size}")
print(f"CMDLINE_SHA256={params_sha}")
PY
}

# --- 1. inputs -------------------------------------------------------------
for f in "$BASE" "$BOOT_SIG" "$FIX_SCRIPT"; do
    [ -f "$f" ] || die "missing input: $f"
done
[ -x "$MAGISKBOOT" ] || die "missing executable magiskboot: $MAGISKBOOT"

MB_SHA=$(sha256 "$MAGISKBOOT")
[ "$MB_SHA" = "$MAGISKBOOT_SHA256" ] \
    || die "magiskboot sha256 $MB_SHA != pinned $MAGISKBOOT_SHA256"
[ "$(size "$BOOT_SIG")" -eq "$BOOT_SIG_SIZE" ] || die "boot.sig is not 1320 bytes"
[ "$(sha256 "$BOOT_SIG")" = "$BOOT_SIG_SHA256" ] || die "boot.sig sha256 mismatch"
[ "$(hex_at "$BOOT_SIG" 0 4)" = "$BOOT_SIG_HEAD" ] || die "boot.sig does not start with $BOOT_SIG_HEAD"

[ -d "$OUT_DIR" ] || mkdir -p "$OUT_DIR"

BASE_SIZE=$(size "$BASE")
eval "$(parse_boot_header "$BASE")"
[ "$PAGE_SIZE" -eq 2048 ] || die "base page_size $PAGE_SIZE != 2048"
[ "$DT_SIZE" -eq 0 ] || die "base dt_size/header_version $DT_SIZE != 0"
[ "$BASE_SIZE" -eq $((SIG_OFF + BOOT_SIG_SIZE)) ] \
    || die "base size $BASE_SIZE != sig_off($SIG_OFF) + 1320; unexpected trailing bytes"
dd if="$BASE" bs=1 skip="$SIG_OFF" count="$BOOT_SIG_SIZE" 2>/dev/null | cmp -s - "$BOOT_SIG" \
    || die "base image has no stock boot.sig at sig_off $SIG_OFF"
BASE_SIG_OFF=$SIG_OFF
BASE_CMDLINE_SHA=$CMDLINE_SHA256
log "base: $BASE size=$BASE_SIZE sha256=$(sha256 "$BASE")"
log "base header: kernel=$KERNEL_SIZE ramdisk=$RAMDISK_SIZE page=$PAGE_SIZE sig_off=$BASE_SIG_OFF"
log "base boot.sig at sig_off: OK ($BOOT_SIG_SHA256)"

# Strip the trailing signature before unpacking: magiskboot then never sees
# an over-long image and the component extraction is unambiguous.
STRIPPED=$WORK/base-stripped.img
head -c "$BASE_SIG_OFF" "$BASE" > "$STRIPPED"
[ "$(size "$STRIPPED")" -eq "$BASE_SIG_OFF" ] || die "failed to strip base signature"

# --- 2. unpack (-n keeps kernel+dtb raw and byte-for-byte untouched) -------
UNPACK=$WORK/unpack
mkdir -p "$UNPACK"
if ! ( cd "$UNPACK" && "$MAGISKBOOT" unpack -n "$STRIPPED" ) > "$WORK/unpack.log" 2>&1; then
    cat "$WORK/unpack.log" >&2
    die "magiskboot unpack -n failed"
fi
[ -s "$UNPACK/kernel" ] || die "unpack: kernel missing"
[ -s "$UNPACK/ramdisk.cpio" ] || die "unpack: ramdisk.cpio missing"
# With -n, ramdisk.cpio is still gzip-compressed; decompress only ramdisk.cpio
# while leaving kernel (+ appended dtb) 100% byte-for-byte identical.
mv "$UNPACK/ramdisk.cpio" "$WORK/ramdisk.orig.gz"
gzip -dc "$WORK/ramdisk.orig.gz" > "$UNPACK/ramdisk.cpio"
BASE_KERNEL_SIZE=$KERNEL_SIZE
RAMDISK_SHA_BEFORE=$(sha256 "$UNPACK/ramdisk.cpio")
log "unpacked (-n): raw kernel=$(size "$UNPACK/kernel") (exact base match) ramdisk.cpio=$RAMDISK_SHA_BEFORE"

# --- 3. ramdisk: boot.sig + /sbin/fix_boot_sign.sh -------------------------
"$MAGISKBOOT" cpio "$UNPACK/ramdisk.cpio" \
    "add 0644 /boot.sig $BOOT_SIG" \
    "add 0755 /sbin/fix_boot_sign.sh $FIX_SCRIPT" \
    > "$WORK/cpio-add.log" 2>&1 \
    || { cat "$WORK/cpio-add.log" >&2; die "magiskboot cpio add failed"; }

mkdir -p "$WORK/cpio-check"
"$MAGISKBOOT" cpio "$UNPACK/ramdisk.cpio" \
    "extract boot.sig $WORK/cpio-check/boot.sig" \
    "extract sbin/fix_boot_sign.sh $WORK/cpio-check/fix_boot_sign.sh" \
    > /dev/null 2>&1
cmp -s "$WORK/cpio-check/boot.sig" "$BOOT_SIG" || die "ramdisk /boot.sig differs from stock boot.sig"
cmp -s "$WORK/cpio-check/fix_boot_sign.sh" "$FIX_SCRIPT" || die "ramdisk /sbin/fix_boot_sign.sh differs from source"
log "ramdisk: added /boot.sig (0644, $(size "$BOOT_SIG") B) and /sbin/fix_boot_sign.sh (0755, $(size "$FIX_SCRIPT") B)"

# --- 4. ramdisk: patch the existing twres/portrait.xml ---------------------
"$MAGISKBOOT" cpio "$UNPACK/ramdisk.cpio" \
    "extract twres/portrait.xml $WORK/portrait.orig.xml" > /dev/null 2>&1
[ -s "$WORK/portrait.orig.xml" ] || die "twres/portrait.xml missing from base ramdisk"

python3 - "$WORK/portrait.orig.xml" "$WORK/portrait.xml" <<'PY'
import sys
import xml.etree.ElementTree as ET

src, dst = sys.argv[1], sys.argv[2]
with open(src, "rb") as f:
    raw = f.read()
text = raw.decode("utf-8")

anchor = '<listitem name="{@fix_context_btn=Fix Contexts}">'
if text.count(anchor) != 1:
    sys.exit(f"expected exactly one Fix Contexts listitem, found {text.count(anchor)}")
start = text.find(anchor)
line_start = text.rfind("\n", 0, start) + 1
indent = text[line_start:start]
if indent.strip():
    sys.exit("unexpected text before the Fix Contexts listitem")
end = text.find("</listitem>", start)
if end < 0:
    sys.exit("Fix Contexts listitem has no closing tag")
end += len("</listitem>")

lines = [
    '<listitem name="{@sign_boot_btn=Sign Boot}">',
    '\t<actions>',
    '\t\t<action function="set">tw_back=advanced</action>',
    '\t\t<action function="set">tw_action=cmd</action>',
    '\t\t<action function="set">tw_action_param=/sbin/fix_boot_sign.sh</action>',
    '\t\t<action function="set">tw_text1={@sign_boot_confirm=Sign the boot partition?}</action>',
    '\t\t<action function="set">tw_text2={@sign_boot_note1=Writes the stock Lenovo signature block back into boot.}</action>',
    '\t\t<action function="set">tw_text3={@sign_boot_note2=Needed after flashing a boot image or a ROM.}</action>',
    '\t\t<action function="set">tw_text4={@sign_boot_note3=Only the signature area of boot is touched.}</action>',
    '\t\t<action function="set">tw_action_text1={@signing_boot=Signing boot...}</action>',
    '\t\t<action function="set">tw_complete_text1={@sign_boot_complete=Boot signature written}</action>',
    '\t\t<action function="set">tw_slider_text={@swipe_to_sign=Swipe to Sign}</action>',
    '\t\t<action function="page">confirm_action</action>',
    '\t</actions>',
    '</listitem>',
]
block = "\n".join(indent + line for line in lines)
new_text = text[:end] + "\n" + block + text[end:]

# The whole theme and the new entry must parse before it goes into the image.
root = ET.fromstring(new_text)
advanced = root.find(".//page[@name='advanced']")
if advanced is None:
    sys.exit("page 'advanced' not found after patching")
items = advanced.findall(".//listitem")
sign_items = [it for it in items if "Sign Boot" in (it.get("name") or "")]
if len(sign_items) != 1:
    sys.exit(f"expected one Sign Boot listitem in 'advanced', found {len(sign_items)}")
params = [a.text for a in sign_items[0].findall(".//action") if a.get("function") == "set"]
for want in (
    "tw_back=advanced",
    "tw_action=cmd",
    "tw_action_param=/sbin/fix_boot_sign.sh",
    "tw_text1={@sign_boot_confirm=Sign the boot partition?}",
    "tw_slider_text={@swipe_to_sign=Swipe to Sign}",
):
    if want not in params:
        sys.exit(f"inserted Sign Boot entry is missing {want}")
if sign_items[0].find(".//action[@function='page']") is None \
        or sign_items[0].find(".//action[@function='page']").text != "confirm_action":
    sys.exit("inserted Sign Boot entry does not go to confirm_action")

with open(dst, "wb") as f:
    f.write(new_text.encode("utf-8"))
print(f"portrait.xml: inserted Sign Boot after Fix Contexts "
      f"({len(raw)} -> {len(new_text.encode('utf-8'))} bytes), XML valid")
PY

"$MAGISKBOOT" cpio "$UNPACK/ramdisk.cpio" \
    "add 0644 twres/portrait.xml $WORK/portrait.xml" > /dev/null \
    || die "failed to replace twres/portrait.xml in ramdisk"

"$MAGISKBOOT" cpio "$UNPACK/ramdisk.cpio" \
    "extract twres/portrait.xml $WORK/portrait.check.xml" > /dev/null 2>&1
cmp -s "$WORK/portrait.check.xml" "$WORK/portrait.xml" \
    || die "patched twres/portrait.xml did not land in ramdisk"

# --- 5. repack (-n keeps raw kernel intact), truncate to sig_off, sign -----
cp "$UNPACK/ramdisk.cpio" "$WORK/ramdisk.patched.cpio"
gzip -9c "$WORK/ramdisk.patched.cpio" > "$UNPACK/ramdisk.cpio"
REPACKED=$WORK/repacked.img
if ! ( cd "$UNPACK" && "$MAGISKBOOT" repack -n "$STRIPPED" "$REPACKED" ) \
        > "$WORK/repack.log" 2>&1; then
    cat "$WORK/repack.log" >&2
    die "magiskboot repack -n failed"
fi
REPACKED_SIZE=$(size "$REPACKED")
[ "$REPACKED_SIZE" -le "$BOOT_PART_MAX" ] \
    || die "repacked image $REPACKED_SIZE > recovery partition $BOOT_PART_MAX"

eval "$(parse_boot_header "$REPACKED")"
[ "$PAGE_SIZE" -eq 2048 ] || die "repacked page_size $PAGE_SIZE != 2048"
[ "$DT_SIZE" -eq 0 ] || die "repacked dt_size/header_version $DT_SIZE != 0"
NEW_SIG_OFF=$SIG_OFF
NEW_KERNEL_SIZE=$KERNEL_SIZE
NEW_RAMDISK_SIZE=$RAMDISK_SIZE
[ "$REPACKED_SIZE" -ge "$NEW_SIG_OFF" ] || die "repacked image shorter than sig_off"
PADDING=$((REPACKED_SIZE - NEW_SIG_OFF))
log "repacked: size=$REPACKED_SIZE kernel=$NEW_KERNEL_SIZE ramdisk=$NEW_RAMDISK_SIZE sig_off=$NEW_SIG_OFF trailing=$PADDING B (discarded)"

FINAL=$WORK/final.img
head -c "$NEW_SIG_OFF" "$REPACKED" > "$FINAL"
cat "$BOOT_SIG" >> "$FINAL"

FINAL_SIZE=$(size "$FINAL")
[ "$FINAL_SIZE" -eq $((NEW_SIG_OFF + BOOT_SIG_SIZE)) ] \
    || die "final size $FINAL_SIZE != sig_off($NEW_SIG_OFF) + 1320"
[ "$FINAL_SIZE" -le "$BOOT_PART_MAX" ] \
    || die "final image $FINAL_SIZE > recovery partition $BOOT_PART_MAX"
cmp -n "$BOOT_SIG_SIZE" -i "$NEW_SIG_OFF":0 "$FINAL" "$BOOT_SIG" \
    || die "final image boot.sig is not exactly at sig_off $NEW_SIG_OFF"
[ "$(hex_at "$FINAL" "$NEW_SIG_OFF" 4)" = "$BOOT_SIG_HEAD" ] \
    || die "final image sig_off does not start with $BOOT_SIG_HEAD"

# Header of the final image must keep the base cmdline/name and the sizes of
# the repacked image; the signature must not be part of any size field.
eval "$(parse_boot_header "$FINAL")"
[ "$SIG_OFF" -eq "$NEW_SIG_OFF" ] || die "final header sig_off changed"
[ "$KERNEL_SIZE" -eq "$BASE_KERNEL_SIZE" ] || die "final kernel_size $KERNEL_SIZE != base $BASE_KERNEL_SIZE"
[ "$KERNEL_SIZE" -eq "$NEW_KERNEL_SIZE" ] || die "final kernel_size changed"
[ "$RAMDISK_SIZE" -eq "$NEW_RAMDISK_SIZE" ] || die "final ramdisk_size changed"
[ "$CMDLINE_SHA256" = "$BASE_CMDLINE_SHA" ] || die "final cmdline/id region changed"
[ "$DT_SIZE" -eq 0 ] || die "final dt_size/header_version $DT_SIZE != 0"
log "final header: magic=ANDROID! header_version=0 page=$PAGE_SIZE kernel=$KERNEL_SIZE ramdisk=$RAMDISK_SIZE"
log "final: size=$FINAL_SIZE sig_off=$NEW_SIG_OFF sig_at_offset=OK (sha256 $BOOT_SIG_SHA256)"

# --- 6. re-unpack the final image and verify the ramdisk contents ----------
VERIFY=$WORK/verify-unpack
mkdir -p "$VERIFY"
if ! ( cd "$VERIFY" && "$MAGISKBOOT" unpack "$FINAL" ) > "$WORK/verify-unpack.log" 2>&1; then
    cat "$WORK/verify-unpack.log" >&2
    die "final image cannot be unpacked"
fi
[ "$(sha256 "$VERIFY/ramdisk.cpio")" = "$(sha256 "$WORK/ramdisk.patched.cpio")" ] \
    || die "final ramdisk.cpio differs from the built ramdisk"

"$MAGISKBOOT" cpio "$VERIFY/ramdisk.cpio" \
    "extract boot.sig $VERIFY/root-boot.sig" \
    "extract sbin/fix_boot_sign.sh $VERIFY/sbin-fix_boot_sign.sh" \
    "extract twres/portrait.xml $VERIFY/twres-portrait.xml" \
    > /dev/null 2>&1
cmp -s "$VERIFY/root-boot.sig" "$BOOT_SIG" || die "final ramdisk /boot.sig mismatch"
cmp -s "$VERIFY/sbin-fix_boot_sign.sh" "$FIX_SCRIPT" || die "final ramdisk /sbin/fix_boot_sign.sh mismatch"
cmp -s "$VERIFY/twres-portrait.xml" "$WORK/portrait.xml" || die "final ramdisk twres/portrait.xml mismatch"

python3 - "$VERIFY/ramdisk.cpio" <<'PY'
import sys

data = open(sys.argv[1], "rb").read()
want = {
    "boot.sig": 0o100644,
    "sbin/fix_boot_sign.sh": 0o100755,
    "twres/portrait.xml": 0o100644,
}
seen = {}
off = 0
while off + 110 <= len(data):
    if data[off:off + 6] not in (b"070701", b"070702"):
        sys.exit(f"bad newc magic at {off}")
    fields = [int(data[off + 6 + i * 8:off + 14 + i * 8], 16) for i in range(13)]
    namesize, filesize = fields[11], fields[6]
    name = data[off + 110:off + 110 + namesize - 1].decode()
    if name in want:
        seen[name] = fields[1]
    off = (off + 110 + namesize + 3) & ~3
    off = (off + filesize + 3) & ~3
    if name == "TRAILER!!!":
        break
for name, mode in want.items():
    if name not in seen:
        sys.exit(f"cpio entry {name} missing")
    if seen[name] != mode:
        sys.exit(f"cpio entry {name} mode {seen[name]:o} != {mode:o}")
    print(f"cpio entry {name}: mode {mode:o} OK")
PY

# --- 7. install the result ------------------------------------------------
FINAL_SHA=$(sha256 "$FINAL")
cp -f "$FINAL" "$OUT.tmp.$$"
mv -f "$OUT.tmp.$$" "$OUT"
chmod 644 "$OUT"
[ "$(sha256 "$OUT")" = "$FINAL_SHA" ] || die "installed image hash mismatch"
log "wrote $OUT"
log "size=$(size "$OUT") sha256=$FINAL_SHA"
log "sig_off=$NEW_SIG_OFF boot_sig_sha256=$BOOT_SIG_SHA256"
