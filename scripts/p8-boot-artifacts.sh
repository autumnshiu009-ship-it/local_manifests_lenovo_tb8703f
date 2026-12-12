#!/usr/bin/env bash
# build63 post-processing: derive the two signed boot artifacts from an OTA.
#
# Usage:
#   scripts/p8-boot-artifacts.sh <build> [ota-zip]
#
#   <build>     build label used in output names, e.g. 63 (or 62 for a dry run)
#   [ota-zip]   OTA zip; if omitted, out/lineage-*-build<build>.zip is used.
#
# Outputs (in $P8_OUT_DIR, default <project>/out):
#   boot-signed-<build>.img         unsigned OTA boot.img + stock boot.sig (no root)
#                                   This is the default and the only image a
#                                   build65+ release uses.
#   boot-magisk-<build>.img         optional Magisk-patched boot.img (unsigned),
#                                   only with P8_ROOT_PATCH=1
#   boot-signed-magisk-<build>.img  optional Magisk-patched + stock boot.sig,
#                                   only with P8_ROOT_PATCH=1
#   boot-<build>-manifest.txt       sizes/sha256 of every input and output
#
# build65: Magisk was removed from the image (boot-level root enters 900e on
# this locked bootloader). The default run does NOT produce the Magisk images;
# P8_ROOT_PATCH=1 re-enables them for historical records/comparison only.
#
# The OTA itself is never modified: it keeps the unsigned boot.img and its
# signature. Root lives only in the separate boot images.
#
# Root patching is opt-in (P8_ROOT_PATCH=1; P8_REQUIRE_ROOT=1 also enables it)
# and uses the project device-derived config at docs/boot-patch.env
# (P8_PATCH_CONFIG overrides) with:
#   KEEPVERITY=... KEEPFORCEENCRYPT=... RECOVERYMODE=... LEGACYSAR=...
#   PATCHVBMETAFLAG=... PREINITDEVICE=...
# PREINITDEVICE must come from the device-side Magisk patch (for example
# `magisk --preinit-device`); this script refuses to guess it. The config is
# shared by every build; a per-build override can still be passed via
# P8_PATCH_CONFIG. Without a complete config the script produces only
# boot-signed-<build>.img (set P8_REQUIRE_ROOT=1 to make that fatal).
#
# Flash flow (build65+): flash boot-signed-<build>.img (no-root). There is no
# root boot by default. If P8_ROOT_PATCH=1 produced the optional Magisk images,
# they are for records/comparison only and are not the default flash target.
set -euo pipefail

PROJ=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
BUILD=${1:-}
if [ -z "$BUILD" ]; then
    echo "usage: $0 <build> [ota-zip]" >&2
    exit 2
fi

OUT_DIR=${P8_OUT_DIR:-$PROJ/out}
BOOT_SIG="${P8_BOOT_SIG:-${BOOT_SIG:-$PROJ/../tb8703f/backups/2026-12-02/boot.sig}}"
MAGISK_APK=${P8_MAGISK_APK:-$PROJ/src/device/lenovo/msm8953-common/prebuilts/apps/Magisk.apk}
MAGISKBOOT=${P8_MAGISKBOOT:-$PROJ/tools/magiskboot-v31.1}
PATCH_CONFIG=${P8_PATCH_CONFIG:-$PROJ/docs/boot-patch.env}

BOOT_SIG_SHA256=2168e5a60b042f4960e6058c52756678be29d5a1f74f49d3225cba7d6baf4a8b
MAGISK_APK_SIZE=10679283
MAGISK_APK_SHA256=89cefac0a318afa39fb3880c45c87b036c05bc1ebf02a7a715b7f8d7c26ac6e7
MAGISKBOOT_SHA256=599c35fa402977e8e402cfe24a9671d7def386488dbcfe1aa2e47248802eaca4
MAGISK_PATCHED_MAX_SIZE=21112832   # stock boot.sig authenticated length
BOOT_PARTITION_MAX_SIZE=67108864   # 64 MiB boot partition

ZIP=${2:-}
if [ -z "$ZIP" ]; then
    shopt -s nullglob
    candidates=("$OUT_DIR"/P8-8703f-*"$BUILD"*.zip "$OUT_DIR"/lineage-*"$BUILD"*.zip)
    shopt -u nullglob
    if [ ${#candidates[@]} -gt 0 ]; then
        ZIP=$(ls -1t -- "${candidates[@]}" | sed -n '1p')
    fi
fi
if [ -z "${ZIP:-}" ] || [ ! -f "$ZIP" ]; then
    echo "FATAL: no OTA zip (or boot.img) for build $BUILD; pass it as the second argument" >&2
    exit 1
fi
ZIP=$(realpath "$ZIP")
mkdir -p "$OUT_DIR"

WORK=$(mktemp -d "$OUT_DIR/.boot-artifacts-$BUILD.XXXXXX")
trap 'rm -rf "$WORK"' EXIT

log() { echo "[p8-boot] $*"; }
die() { echo "[p8-boot] ERROR: $*" >&2; exit 1; }
sha256() { sha256sum "$1" | awk '{print $1}'; }
size() { stat -c%s "$1"; }

# Parse and validate the AOSP boot header. Prints shell assignments; values
# are numeric and come from the header, not from arbitrary image bytes.
parse_boot_header() {
    python3 - "$1" <<'PY'
import struct
import sys

path = sys.argv[1]
data = open(path, "rb").read()
if len(data) < 64:
    sys.exit("boot image too small")
if data[:8] != b"ANDROID!":
    sys.exit("missing ANDROID! magic")
kernel_size = struct.unpack_from("<I", data, 8)[0]
ramdisk_size = struct.unpack_from("<I", data, 16)[0]
page_size = struct.unpack_from("<I", data, 36)[0]
header_version = struct.unpack_from("<I", data, 40)[0]
if header_version != 0:
    sys.exit(f"unsupported header_version={header_version}")
if page_size != 2048:
    sys.exit(f"unsupported page_size={page_size}")
if ramdisk_size == 0:
    sys.exit("no ramdisk")
ramdisk_off = page_size + ((kernel_size + page_size - 1) // page_size) * page_size
if data[ramdisk_off:ramdisk_off + 2] != b"\x1f\x8b":
    sys.exit(f"ramdisk at {ramdisk_off} is not gzip")
print(f"KERNEL_SIZE={kernel_size}")
print(f"RAMDISK_SIZE={ramdisk_size}")
print(f"PAGE_SIZE={page_size}")
print(f"HEADER_VERSION={header_version}")
print(f"RAMDISK_OFFSET={ramdisk_off}")
PY
}

# Read a KEY=VALUE line from the device-derived patch config without executing
# the file (values are passed to the official boot_patch.sh as environment).
cfg_get() {
    sed -n "s/^$1=//p" "$PATCH_CONFIG" | tr -d '\r' | tail -1
}

record() {
    printf '%s\n' "$*" >> "$MANIFEST_TMP"
}

commit_manifest() {
    mv -f "$MANIFEST_TMP" "$MANIFEST"
}

# --- 1. extract and validate boot.img -------------------------------------
BOOT_IMG=$WORK/boot.img
INPUT_IS_RAW_BOOT=0
if [ "$(head -c 8 "$ZIP" | tr -d '\0')" = "ANDROID!" ]; then
    INPUT_IS_RAW_BOOT=1
    cp "$ZIP" "$BOOT_IMG"
else
    unzip -p "$ZIP" boot.img > "$BOOT_IMG"
fi
[ -s "$BOOT_IMG" ] || die "input has no valid boot.img"
BOOT_SIZE=$(size "$BOOT_IMG")
BOOT_SHA=$(sha256 "$BOOT_IMG")
HDR=$(parse_boot_header "$BOOT_IMG") || die "invalid boot.img header"
eval "$HDR"
log "boot.img: size=$BOOT_SIZE sha256=$BOOT_SHA header=v$HEADER_VERSION page=$PAGE_SIZE kernel=$KERNEL_SIZE ramdisk=$RAMDISK_SIZE"

[ "$BOOT_SIZE" -lt "$MAGISK_PATCHED_MAX_SIZE" ] \
    || die "boot.img size $BOOT_SIZE >= stock boot.sig authenticated limit $MAGISK_PATCHED_MAX_SIZE"
[ $((BOOT_SIZE + 1320)) -le "$BOOT_PARTITION_MAX_SIZE" ] \
    || die "signed boot size $((BOOT_SIZE + 1320)) > boot partition max $BOOT_PARTITION_MAX_SIZE"

# --- 2. stock boot.sig and no-root rescue image ---------------------------
[ -f "$BOOT_SIG" ] || die "missing stock boot.sig: $BOOT_SIG"
[ "$(size "$BOOT_SIG")" -eq 1320 ] || die "boot.sig is not 1320 bytes"
[ "$(sha256 "$BOOT_SIG")" = "$BOOT_SIG_SHA256" ] || die "boot.sig sha256 mismatch"

SIGNED_TMP=$WORK/boot-signed-$BUILD.img
SIGNED=$OUT_DIR/boot-signed-$BUILD.img
cat "$BOOT_IMG" "$BOOT_SIG" > "$SIGNED_TMP"
SIGNED_SIZE=$(size "$SIGNED_TMP")
[ "$SIGNED_SIZE" -eq $((BOOT_SIZE + 1320)) ] || die "signed boot total size mismatch"
[ "$SIGNED_SIZE" -le "$BOOT_PARTITION_MAX_SIZE" ] || die "signed boot size $SIGNED_SIZE > boot partition max $BOOT_PARTITION_MAX_SIZE"
tail -c 1320 "$SIGNED_TMP" | cmp -s - "$BOOT_SIG" || die "signed boot tail != boot.sig"
SIGNED_SHA=$(sha256 "$SIGNED_TMP")
mv -f "$SIGNED_TMP" "$SIGNED"
log "wrote $SIGNED size=$SIGNED_SIZE sha256=$SIGNED_SHA"

MANIFEST=$OUT_DIR/boot-$BUILD-manifest.txt
MANIFEST_TMP=$WORK/boot-$BUILD-manifest.txt
: > "$MANIFEST_TMP"
record "# build $BUILD boot artifacts"
record "date_utc=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
if [ "$INPUT_IS_RAW_BOOT" -eq 1 ]; then
    record "ota=none"
    record "boot_img=$ZIP"
else
    record "ota=$ZIP"
    record "ota_size=$(size "$ZIP")"
    record "ota_sha256=$(sha256 "$ZIP")"
    record "boot_img=ota:boot.img"
fi
record "boot_size=$BOOT_SIZE"
record "boot_sha256=$BOOT_SHA"
record "header_version=$HEADER_VERSION"
record "page_size=$PAGE_SIZE"
record "kernel_size=$KERNEL_SIZE"
record "ramdisk_size=$RAMDISK_SIZE"
record "ramdisk_offset=$RAMDISK_OFFSET"
record "boot_sig=$BOOT_SIG"
record "boot_sig_size=$(size "$BOOT_SIG")"
record "boot_sig_sha256=$(sha256 "$BOOT_SIG")"
record "signed_no_root=$SIGNED"
record "signed_no_root_size=$SIGNED_SIZE"
record "signed_no_root_sha256=$SIGNED_SHA"

# --- 3. root patch gate (build65 ships no Magisk; default no-root) --------
if [ "${P8_ROOT_PATCH:-0}" != "1" ] && [ "${P8_REQUIRE_ROOT:-0}" != "1" ]; then
    record "root_patch=SKIPPED_DISABLED"
    commit_manifest
    log "root patch disabled by default (build65 ships no Magisk); wrote only boot-signed-$BUILD.img"
    log "set P8_ROOT_PATCH=1 to generate the optional historical Magisk images from docs/boot-patch.env"
    log "manifest: $MANIFEST"
    exit 0
fi

# --- 4. Magisk payload / host magiskboot (only when P8_ROOT_PATCH=1) ------

[ -f "$MAGISK_APK" ] || die "missing Magisk APK: $MAGISK_APK"
[ "$(size "$MAGISK_APK")" -eq "$MAGISK_APK_SIZE" ] || die "Magisk APK size mismatch"
[ "$(sha256 "$MAGISK_APK")" = "$MAGISK_APK_SHA256" ] || die "Magisk APK sha256 mismatch"
[ -x "$MAGISKBOOT" ] || die "missing executable host magiskboot: $MAGISKBOOT"
MB_SHA=$(sha256 "$MAGISKBOOT")
if [ "$MB_SHA" != "$MAGISKBOOT_SHA256" ]; then
    log "WARNING: host magiskboot sha256 $MB_SHA != pinned $MAGISKBOOT_SHA256"
fi
record "magisk_apk=$MAGISK_APK"
record "magisk_apk_size=$(size "$MAGISK_APK")"
record "magisk_apk_sha256=$(sha256 "$MAGISK_APK")"
record "host_magiskboot=$MAGISKBOOT"
record "host_magiskboot_size=$(size "$MAGISKBOOT")"
record "host_magiskboot_sha256=$MB_SHA"

# --- 5. root patch (requires device-derived config) -----------------------
if [ ! -f "$PATCH_CONFIG" ]; then
    record "root_patch=SKIPPED_MISSING_DEVICE_CONFIG"
    commit_manifest
    log "root patch skipped: $PATCH_CONFIG not found"
    log "create it from the device-side Magisk v31.1 patch of this exact boot.img; PREINITDEVICE must not be guessed"
    log "manifest: $MANIFEST"
    if [ "${P8_REQUIRE_ROOT:-0}" = "1" ]; then
        die "root patch required but config is missing"
    fi
    exit 0
fi

KEEPVERITY=$(cfg_get KEEPVERITY)
KEEPFORCEENCRYPT=$(cfg_get KEEPFORCEENCRYPT)
RECOVERYMODE=$(cfg_get RECOVERYMODE)
LEGACYSAR=$(cfg_get LEGACYSAR)
PATCHVBMETAFLAG=$(cfg_get PATCHVBMETAFLAG)
[ -n "$PATCHVBMETAFLAG" ] || PATCHVBMETAFLAG=false
PREINITDEVICE=$(cfg_get PREINITDEVICE)

for key in KEEPVERITY KEEPFORCEENCRYPT RECOVERYMODE LEGACYSAR PREINITDEVICE; do
    eval "val=\$$key"
    [ -n "$val" ] || die "patch config is missing $key (device-derived; not guessed)"
done
# Magisk accepts either a block device name (mmcblk0p49, as printed by
# `magisk --preinit-device`) or an explicit path; reject anything else.
case "$PREINITDEVICE" in
    *[!A-Za-z0-9_./:-]*) die "PREINITDEVICE must be a block device name or path, got '$PREINITDEVICE'" ;;
esac
for key in KEEPVERITY KEEPFORCEENCRYPT RECOVERYMODE LEGACYSAR PATCHVBMETAFLAG; do
    eval "val=\$$key"
    case "$val" in
        true|false) ;;
        *) die "$key must be true or false, got '$val'" ;;
    esac
done

PATCHDIR=$WORK/patch
mkdir -p "$PATCHDIR"
unzip -p "$MAGISK_APK" assets/boot_patch.sh > "$PATCHDIR/boot_patch.sh"
unzip -p "$MAGISK_APK" assets/util_functions.sh > "$PATCHDIR/util_functions.sh"
unzip -p "$MAGISK_APK" lib/arm64-v8a/libmagisk.so > "$PATCHDIR/magisk"
unzip -p "$MAGISK_APK" lib/arm64-v8a/libmagiskinit.so > "$PATCHDIR/magiskinit"
unzip -p "$MAGISK_APK" lib/arm64-v8a/libinit-ld.so > "$PATCHDIR/init-ld"
cp "$MAGISKBOOT" "$PATCHDIR/magiskboot"
chmod 755 "$PATCHDIR/boot_patch.sh" "$PATCHDIR/util_functions.sh" "$PATCHDIR/magiskboot"
[ -s "$PATCHDIR/magisk" ] && [ -s "$PATCHDIR/magiskinit" ] && [ -s "$PATCHDIR/init-ld" ] \
    || die "Magisk payload extraction failed"

record "patch_config=$PATCH_CONFIG"
record "patch_config_sha256=$(sha256 "$PATCH_CONFIG")"
record "keep_verity=$KEEPVERITY"
record "keep_forceencrypt=$KEEPFORCEENCRYPT"
record "recovery_mode=$RECOVERYMODE"
record "legacy_sar=$LEGACYSAR"
record "patch_vbmeta_flag=$PATCHVBMETAFLAG"
record "preinit_device=$PREINITDEVICE"
record "boot_patch_sh_sha256=$(sha256 "$PATCHDIR/boot_patch.sh")"
record "magisk_payload_sha256=$(sha256 "$PATCHDIR/magisk")"
record "magiskinit_sha256=$(sha256 "$PATCHDIR/magiskinit")"
record "init_ld_sha256=$(sha256 "$PATCHDIR/init-ld")"

log "running official assets/boot_patch.sh with host magiskboot (BOOTMODE=false)"
if ! ( cd "$PATCHDIR" && \
    BOOTMODE=false OUTFD=2 \
    KEEPVERITY="$KEEPVERITY" KEEPFORCEENCRYPT="$KEEPFORCEENCRYPT" \
    RECOVERYMODE="$RECOVERYMODE" LEGACYSAR="$LEGACYSAR" \
    PATCHVBMETAFLAG="$PATCHVBMETAFLAG" PREINITDEVICE="$PREINITDEVICE" \
    bash ./boot_patch.sh "$BOOT_IMG" > "$WORK/boot_patch.log" 2>&1 ); then
    tail -40 "$WORK/boot_patch.log" >&2 || true
    die "boot_patch.sh failed (see above)"
fi
PATCHED=$PATCHDIR/new-boot.img
[ -s "$PATCHED" ] || die "boot_patch.sh did not produce new-boot.img"
PATCHED_SIZE=$(size "$PATCHED")
[ "$PATCHED_SIZE" -lt "$MAGISK_PATCHED_MAX_SIZE" ] \
    || die "patched boot size $PATCHED_SIZE >= $MAGISK_PATCHED_MAX_SIZE"
[ "$PATCHED_SIZE" -lt "$BOOT_PARTITION_MAX_SIZE" ] \
    || die "patched boot size $PATCHED_SIZE >= boot partition"
HDR=$(parse_boot_header "$PATCHED") || die "patched boot header invalid"
eval "$HDR"
log "patched boot: size=$PATCHED_SIZE header=v$HEADER_VERSION page=$PAGE_SIZE kernel=$KERNEL_SIZE ramdisk=$RAMDISK_SIZE"

# Prove the patched prefix can be unpacked by the same host tool.
CHECK=$WORK/check
mkdir -p "$CHECK"
( cd "$CHECK" && "$MAGISKBOOT" unpack "$PATCHED" > "$WORK/unpack.log" 2>&1 ) \
    || { tail -20 "$WORK/unpack.log" >&2; die "host magiskboot cannot unpack patched image"; }
[ -s "$CHECK/kernel" ] || die "patched image kernel missing after unpack"
[ -s "$CHECK/ramdisk.cpio" ] || die "patched image ramdisk missing after unpack"

PATCHED_TMP=$WORK/boot-magisk-$BUILD.img
PATCHED_OUT=$OUT_DIR/boot-magisk-$BUILD.img
cp "$PATCHED" "$PATCHED_TMP"

SIGNED_MAGISK_TMP=$WORK/boot-signed-magisk-$BUILD.img
SIGNED_MAGISK=$OUT_DIR/boot-signed-magisk-$BUILD.img
cat "$PATCHED" "$BOOT_SIG" > "$SIGNED_MAGISK_TMP"
SIGNED_MAGISK_SIZE=$(size "$SIGNED_MAGISK_TMP")
[ "$SIGNED_MAGISK_SIZE" -eq $((PATCHED_SIZE + 1320)) ] \
    || die "signed magisk boot total size mismatch"
[ "$SIGNED_MAGISK_SIZE" -le "$BOOT_PARTITION_MAX_SIZE" ] \
    || die "signed magisk boot size $SIGNED_MAGISK_SIZE > boot partition max $BOOT_PARTITION_MAX_SIZE"
tail -c 1320 "$SIGNED_MAGISK_TMP" | cmp -s - "$BOOT_SIG" \
    || die "signed magisk boot tail != boot.sig"

PATCHED_OUT_SHA=$(sha256 "$PATCHED_TMP")
SIGNED_MAGISK_SHA=$(sha256 "$SIGNED_MAGISK_TMP")
mv -f "$PATCHED_TMP" "$PATCHED_OUT"
mv -f "$SIGNED_MAGISK_TMP" "$SIGNED_MAGISK"

record "patched=$PATCHED_OUT"
record "patched_size=$PATCHED_SIZE"
record "patched_sha256=$PATCHED_OUT_SHA"
record "signed_magisk=$SIGNED_MAGISK"
record "signed_magisk_size=$SIGNED_MAGISK_SIZE"
record "signed_magisk_sha256=$SIGNED_MAGISK_SHA"
record "root_patch=GENERATED"
commit_manifest

log "wrote $PATCHED_OUT size=$PATCHED_SIZE sha256=$PATCHED_OUT_SHA"
log "wrote $SIGNED_MAGISK size=$SIGNED_MAGISK_SIZE sha256=$SIGNED_MAGISK_SHA"
log "manifest: $MANIFEST"
log "OPTIONAL historical Magisk images written; build65+ default remains boot-signed-$BUILD.img (no root)"
