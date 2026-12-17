#!/usr/bin/env bash
# Unified safe flashing & chunked-push tool for Lenovo P8 (TB-8703F / LineageOS 22.2)
#
# Usage:
#   scripts/p8-flash.sh [-s <serial>] push <local-file> <remote-path> [--chunk-size 16M]
#   scripts/p8-flash.sh [-s <serial>] boot <signed-boot.img> [--reboot]
#   scripts/p8-flash.sh [-s <serial>] rom <ota.zip> <signed-boot.img> [--wipe-data] [--yes] [--reboot]
#
# Safety guarantees:
#   - Chunked adb push with per-chunk SHA256 verification + retries + full-file SHA256 assertion
#   - Boot image preflight: ANDROID! magic, size <= 21112832 + 1320 (<= 64 MiB), trailing 1320B boot.sig SHA256
#   - Recovery state enforcement (adb get-state == recovery) before any partition write
#   - Exact byte-count readback SHA256 verification after flashing /dev/block/bootdevice/by-name/boot
#   - No exit-code masking pipes on twrp install or mke2fs
#   - Userdata format is strictly opt-in (--wipe-data) with interactive confirmation unless --yes
set -euo pipefail

BOOT_SIG_SHA256="2168e5a60b042f4960e6058c52756678be29d5a1f74f49d3225cba7d6baf4a8b"
BOOT_SIG_LEN=1320
BOOT_MAX_UNSIGNED=21112832
BOOT_MAX_SIGNED=$((BOOT_MAX_UNSIGNED + BOOT_SIG_LEN))
BOOT_PARTITION_MAX=67108864
BOOT_DEV="/dev/block/bootdevice/by-name/boot"
USERDATA_DEV="/dev/block/bootdevice/by-name/userdata"
MAX_RETRIES=8

SERIAL="${ANDROID_SERIAL:-}"
ADB="${ADB:-$(command -v adb 2>/dev/null || echo adb)}"
HOST_WORK=""
REMOTE_CLEANUP_PATHS=()

log() { printf '[p8-flash] %s\n' "$*"; }
die() { printf '[p8-flash] ERROR: %s\n' "$*" >&2; exit 1; }
sha256_local() { sha256sum "$1" | awk '{print $1}'; }
size_local() { stat -c%s "$1"; }

adb_cmd() {
    if [ -n "$SERIAL" ]; then
        "$ADB" -s "$SERIAL" "$@"
    else
        "$ADB" "$@"
    fi
}

cleanup() {
    if [ -n "$HOST_WORK" ] && [ -d "$HOST_WORK" ]; then
        rm -rf "$HOST_WORK"
    fi
    if [ ${#REMOTE_CLEANUP_PATHS[@]} -gt 0 ]; then
        local p
        for p in "${REMOTE_CLEANUP_PATHS[@]}"; do
            [ -n "$p" ] && adb_cmd shell "rm -rf '$p'" >/dev/null 2>&1 || true
        done
    fi
}
trap cleanup EXIT

usage() {
    cat <<'EOF'
Usage:
  p8-flash.sh [-s <serial>] push <local-file> <remote-path> [--chunk-size <size>]
  p8-flash.sh [-s <serial>] boot <signed-boot.img> [--chunk-size <size>] [--reboot]
  p8-flash.sh [-s <serial>] rom <ota.zip> <signed-boot.img> [--wipe-data] [--yes] [--chunk-size <size>] [--reboot]

Global options:
  -s, --serial <serial>   Target adb device serial (default: $ANDROID_SERIAL)
  -h, --help              Show this help message

Subcommands:
  push    Chunked adb push with per-chunk SHA256 retries and full-file SHA256 assertion.
          Default chunk size: 2M for files <= 64 MiB, 16M for larger files.
  boot    Validate signed boot.img (magic, size, boot.sig SHA256), require recovery mode,
          chunked-push, flash boot partition, and assert exact-length readback SHA256.
  rom     Require recovery mode, chunked-push OTA zip + signed boot.img, run twrp install
          (checking exit code + log), flash & readback-verify boot, and optionally format
          userdata ONLY when --wipe-data is explicitly passed (prompts unless --yes).
EOF
}

require_recovery() {
    local state
    state="$(adb_cmd get-state 2>/dev/null | tr -d '\r' || true)"
    if [ "$state" != "recovery" ]; then
        die "device must be in recovery mode (adb get-state returned '${state:-none}')"
    fi
    log "recovery state verified (serial=${SERIAL:-default})"
}

validate_signed_boot() {
    local img="$1"
    [ -f "$img" ] || die "boot image not found: $img"
    local sz magic tail_sha
    sz="$(size_local "$img")"
    [ "$sz" -gt $((2048 + BOOT_SIG_LEN)) ] || die "boot image too small: $sz bytes"
    [ "$sz" -le "$BOOT_MAX_SIGNED" ] || die "boot image size $sz exceeds max signed limit $BOOT_MAX_SIGNED ($BOOT_MAX_UNSIGNED + $BOOT_SIG_LEN)"
    [ "$sz" -le "$BOOT_PARTITION_MAX" ] || die "boot image size $sz exceeds boot partition size $BOOT_PARTITION_MAX"

    magic="$(head -c 8 "$img" | tr -d '\0')"
    [ "$magic" = "ANDROID!" ] || die "boot image missing ANDROID! header magic: $img"

    local sig_off
    sig_off="$(python3 - "$img" "$BOOT_SIG_LEN" "$BOOT_MAX_UNSIGNED" <<'PY'
import struct, sys
path, sig_len, max_unsigned = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
with open(path, "rb") as f:
    hdr = f.read(64)
if len(hdr) < 64 or hdr[:8] != b"ANDROID!":
    sys.exit("invalid ANDROID! header")
kernel_size = struct.unpack_from("<I", hdr, 8)[0]
ramdisk_size = struct.unpack_from("<I", hdr, 16)[0]
second_size = struct.unpack_from("<I", hdr, 24)[0]
page_size = struct.unpack_from("<I", hdr, 36)[0]
dt_size = struct.unpack_from("<I", hdr, 40)[0]
if page_size != 2048:
    sys.exit(f"unsupported page_size={page_size}")
if dt_size != 0:
    sys.exit(f"unsupported header_version/dt_size={dt_size}")
if kernel_size == 0 or ramdisk_size == 0:
    sys.exit("kernel_size or ramdisk_size is zero")
pages = lambda n: (n + page_size - 1) // page_size
sig_off = page_size * (1 + pages(kernel_size) + pages(ramdisk_size) + pages(second_size) + pages(dt_size))
if sig_off > max_unsigned:
    sys.exit(f"sig_off {sig_off} exceeds max unsigned limit {max_unsigned}")
print(sig_off)
PY
)" || die "boot image header validation failed: $img"

    if [ "$sz" -ne $((sig_off + BOOT_SIG_LEN)) ]; then
        die "boot image size $sz != aboot sig_off($sig_off) + $BOOT_SIG_LEN (zero-padding before boot.sig will trigger 900E); refusing to flash"
    fi

    tail_sha="$(tail -c "$BOOT_SIG_LEN" "$img" | sha256sum | awk '{print $1}')"
    if [ "$tail_sha" != "$BOOT_SIG_SHA256" ]; then
        die "boot image trailing ${BOOT_SIG_LEN}B SHA256 ($tail_sha) != stock boot.sig ($BOOT_SIG_SHA256); refusing to flash unsigned/mismatched boot on locked bootloader"
    fi
    log "validated signed boot image: $img (size=$sz, sig_off=$sig_off, boot.sig OK)"
}

validate_ota_zip() {
    local zip="$1"
    [ -f "$zip" ] || die "OTA zip not found: $zip"
    local sz magic
    sz="$(size_local "$zip")"
    [ "$sz" -gt 1048576 ] || die "OTA zip looks too small: $sz bytes"
    magic="$(head -c 2 "$zip" | tr -d '\0')"
    [ "$magic" = "PK" ] || die "OTA file is not a ZIP archive: $zip"
    log "validated OTA zip: $zip (size=$sz)"
}

chunked_push() {
    local local_file="$1"
    local remote_path="$2"
    local chunk_size="${3:-}"

    [ -f "$local_file" ] || die "local file not found: $local_file"
    case "$remote_path" in
        *\'*|*\"*|*\$*|*\`*) die "unsafe characters in remote path: $remote_path" ;;
    esac

    local fsize fsha
    fsize="$(size_local "$local_file")"
    fsha="$(sha256_local "$local_file")"

    if [ -z "$chunk_size" ]; then
        if [ "$fsize" -le 67108864 ]; then
            chunk_size="2M"
        else
            chunk_size="16M"
        fi
    fi

    if [ -z "$HOST_WORK" ]; then
        HOST_WORK="$(mktemp -d "${TMPDIR:-/tmp}/p8-flash.XXXXXX")"
    fi
    local split_dir="$HOST_WORK/chunks-$(basename "$local_file")-$$"
    rm -rf "$split_dir"
    mkdir -p "$split_dir"

    split -b "$chunk_size" -d -a 4 "$local_file" "$split_dir/chunk_"

    local remote_parent remote_dir remote_assembled
    remote_parent="$(dirname "$remote_path")"
    remote_dir="${remote_parent%/}/.p8-flash-$$-$(date +%s)"
    remote_assembled="$remote_dir/assembled"
    REMOTE_CLEANUP_PATHS+=("$remote_dir")

    adb_cmd shell "mkdir -p '$remote_dir' && : > '$remote_assembled'" \
        || die "failed to prepare remote temp dir: $remote_dir"

    shopt -s nullglob
    local chunks=("$split_dir"/chunk_*)
    shopt -u nullglob
    [ ${#chunks[@]} -gt 0 ] || die "split produced no chunks for $local_file"

    log "pushing $(basename "$local_file") ($fsize bytes, ${#chunks[@]} chunks x $chunk_size) -> $remote_path"

    local idx=0 chunk base csha rsha ok attempt
    for chunk in "${chunks[@]}"; do
        idx=$((idx + 1))
        base="$(basename "$chunk")"
        csha="$(sha256_local "$chunk")"
        ok=0
        for attempt in $(seq 1 "$MAX_RETRIES"); do
            adb_cmd push "$chunk" "$remote_dir/$base" >/dev/null 2>&1 || true
            rsha="$(adb_cmd shell "sha256sum '$remote_dir/$base' 2>/dev/null" 2>/dev/null | tr -d '\r' | awk '{print $1}' || true)"
            if [ "$rsha" = "$csha" ]; then
                ok=1
                break
            fi
            log "  chunk $idx/${#chunks[@]} ($base) attempt $attempt/$MAX_RETRIES mismatch (got=${rsha:-empty}), retrying..."
            adb_cmd shell "rm -f '$remote_dir/$base'" >/dev/null 2>&1 || true
            sleep 1
        done
        if [ "$ok" -ne 1 ]; then
            die "chunk $base failed after $MAX_RETRIES attempts"
        fi
        adb_cmd shell "cat '$remote_dir/$base' >> '$remote_assembled' && rm -f '$remote_dir/$base'" \
            || die "failed to append chunk $base on device"
        log "  chunk $idx/${#chunks[@]} OK (attempt $attempt)"
    done

    log "verifying full-file SHA256 on device..."
    local remote_sha
    remote_sha="$(adb_cmd shell "sync && sha256sum '$remote_assembled'" 2>/dev/null | tr -d '\r' | awk '{print $1}' || true)"
    if [ "$remote_sha" != "$fsha" ]; then
        die "full-file SHA256 mismatch for $remote_path: local=$fsha remote=${remote_sha:-empty}"
    fi

    adb_cmd shell "mv -f '$remote_assembled' '$remote_path' && { rmdir '$remote_dir' 2>/dev/null || rm -rf '$remote_dir'; }" \
        || die "failed to move assembled file to $remote_path"
    rm -rf "$split_dir"
    log "push verified OK: $remote_path (sha256=$fsha)"
}

wait_bcb_cleared() {
    # TWRP writes "boot-recovery" to misc BCB on early start and clears it
    # once its GUI finishes initializing (~10-20s). Rebooting before misc is
    # cleared bounces straight back into TWRP.
    local misc_dev="/dev/block/bootdevice/by-name/misc"
    local i bcb
    for i in $(seq 1 25); do
        if ! bcb="$(adb_cmd shell "dd if='$misc_dev' bs=64 count=1 2>/dev/null | tr -dc 'a-zA-Z0-9_-'" 2>/dev/null)"; then
            sleep 1
            continue
        fi
        bcb="$(printf '%s' "$bcb" | tr -d '\r')"
        case "$bcb" in
            *boot-recovery*)
                if [ "$i" -eq 1 ]; then
                    log "waiting for TWRP to clear misc BCB ($bcb) before reboot..."
                fi
                sleep 1
                ;;
            *)
                [ "$i" -gt 1 ] && log "misc BCB cleared after ${i}s"
                return 0
                ;;
        esac
    done
    log "WARNING: misc BCB still contains '$bcb' after 25s; rebooting anyway"
}

flash_boot_remote() {
    local remote_boot="$1"
    local expected_size="$2"
    local expected_sha="$3"

    log "flashing $BOOT_DEV from $remote_boot ($expected_size bytes)..."
    adb_cmd shell "dd if='$remote_boot' of='$BOOT_DEV' bs=4096 && sync" \
        || die "dd write to $BOOT_DEV failed"

    log "reading back exact $expected_size bytes from $BOOT_DEV for SHA256 verification..."
    local blocks=$((expected_size / 4096))
    local rem=$((expected_size % 4096))
    local readback_sha
    readback_sha="$(adb_cmd shell "
        if head -c 1 /dev/zero >/dev/null 2>&1; then
            head -c $expected_size '$BOOT_DEV' | sha256sum
        else
            {
                dd if='$BOOT_DEV' bs=4096 count=$blocks 2>/dev/null
                if [ $rem -gt 0 ]; then
                    dd if='$BOOT_DEV' bs=1 skip=$((blocks * 4096)) count=$rem 2>/dev/null
                fi
            } | sha256sum
        fi
    " 2>/dev/null | tr -d '\r' | awk '{print $1}' || true)"

    if [ "$readback_sha" != "$expected_sha" ]; then
        die "BOOT READBACK SHA256 MISMATCH! expected=$expected_sha got=${readback_sha:-empty} — DO NOT REBOOT; retry flashing!"
    fi
    log "boot partition readback SHA256 verified OK ($readback_sha)"
}

cmd_push() {
    local local_file="" remote_path="" chunk_size=""
    while [ $# -gt 0 ]; do
        case "$1" in
            --chunk-size)
                [ $# -ge 2 ] || die "--chunk-size requires a value"
                chunk_size="$2"; shift 2 ;;
            -h|--help) usage; exit 0 ;;
            -*) die "unknown option for push: $1" ;;
            *)
                if [ -z "$local_file" ]; then
                    local_file="$1"
                elif [ -z "$remote_path" ]; then
                    remote_path="$1"
                else
                    die "unexpected argument for push: $1"
                fi
                shift ;;
        esac
    done
    [ -n "$local_file" ] && [ -n "$remote_path" ] || die "usage: p8-flash.sh push <local-file> <remote-path> [--chunk-size <size>]"
    chunked_push "$local_file" "$remote_path" "$chunk_size"
}

cmd_boot() {
    local boot_img="" chunk_size="" do_reboot=0
    while [ $# -gt 0 ]; do
        case "$1" in
            --chunk-size)
                [ $# -ge 2 ] || die "--chunk-size requires a value"
                chunk_size="$2"; shift 2 ;;
            --reboot) do_reboot=1; shift ;;
            -h|--help) usage; exit 0 ;;
            -*) die "unknown option for boot: $1" ;;
            *)
                [ -z "$boot_img" ] || die "unexpected argument for boot: $1"
                boot_img="$1"; shift ;;
        esac
    done
    [ -n "$boot_img" ] || die "usage: p8-flash.sh boot <signed-boot.img> [--reboot]"

    validate_signed_boot "$boot_img"
    require_recovery

    local boot_size boot_sha remote_boot
    boot_size="$(size_local "$boot_img")"
    boot_sha="$(sha256_local "$boot_img")"
    remote_boot="/tmp/p8-boot-$$.img"
    REMOTE_CLEANUP_PATHS+=("$remote_boot")

    chunked_push "$boot_img" "$remote_boot" "${chunk_size:-2M}"
    flash_boot_remote "$remote_boot" "$boot_size" "$boot_sha"

    adb_cmd shell "rm -f '$remote_boot'" >/dev/null 2>&1 || true

    if [ "$do_reboot" -eq 1 ]; then
        wait_bcb_cleared
        log "rebooting device..."
        adb_cmd reboot
    else
        log "boot flash complete. Run 'adb reboot' when ready."
    fi
}

cmd_rom() {
    local ota_zip="" boot_img="" chunk_size="" wipe_data=0 assume_yes=0 do_reboot=0
    while [ $# -gt 0 ]; do
        case "$1" in
            --wipe-data) wipe_data=1; shift ;;
            --yes)       assume_yes=1; shift ;;
            --reboot)    do_reboot=1; shift ;;
            --chunk-size)
                [ $# -ge 2 ] || die "--chunk-size requires a value"
                chunk_size="$2"; shift 2 ;;
            -h|--help) usage; exit 0 ;;
            -*) die "unknown option for rom: $1" ;;
            *)
                if [ -z "$ota_zip" ]; then
                    ota_zip="$1"
                elif [ -z "$boot_img" ]; then
                    boot_img="$1"
                else
                    die "unexpected argument for rom: $1"
                fi
                shift ;;
        esac
    done
    [ -n "$ota_zip" ] && [ -n "$boot_img" ] || die "usage: p8-flash.sh rom <ota.zip> <signed-boot.img> [--wipe-data] [--yes] [--reboot]"

    validate_ota_zip "$ota_zip"
    validate_signed_boot "$boot_img"

    if [ "$wipe_data" -eq 1 ] && [ "$assume_yes" -ne 1 ]; then
        printf '[p8-flash] WARNING: --wipe-data will FORMAT %s (all user data erased).\n' "$USERDATA_DEV" >&2
        if [ ! -t 0 ]; then
            die "--wipe-data requires interactive confirmation or --yes"
        fi
        local reply
        read -r -p "Type WIPE to confirm formatting userdata: " reply
        [ "$reply" = "WIPE" ] || die "aborted by user"
    fi

    require_recovery

    HOST_WORK="$(mktemp -d "${TMPDIR:-/tmp}/p8-flash.XXXXXX")"

    local boot_size boot_sha remote_ota remote_boot
    boot_size="$(size_local "$boot_img")"
    boot_sha="$(sha256_local "$boot_img")"
    remote_ota="/sdcard/p8-ota-$$.zip"
    remote_boot="/tmp/p8-boot-$$.img"
    REMOTE_CLEANUP_PATHS+=("$remote_ota" "$remote_boot")

    adb_cmd shell "test -d /sdcard && touch /sdcard/.p8-write-test-$$ && rm -f /sdcard/.p8-write-test-$$" >/dev/null 2>&1 \
        || die "/sdcard is not mounted or not writable in TWRP; mount/decrypt /data or format userdata first"

    chunked_push "$ota_zip" "$remote_ota" "${chunk_size:-16M}"
    chunked_push "$boot_img" "$remote_boot" "2M"

    log "installing OTA zip via twrp install..."
    local twrp_log="$HOST_WORK/twrp-install.log"
    local rc=0
    adb_cmd shell "twrp install '$remote_ota'" > "$twrp_log" 2>&1 || rc=$?
    tail -n 20 "$twrp_log" || true
    if [ "$rc" -ne 0 ] || grep -qE 'Error installing zip file|Updater process ended with ERROR|Failed to map file' "$twrp_log"; then
        local saved_log="${TMPDIR:-/tmp}/p8-twrp-install-failed-$$.log"
        cp -f "$twrp_log" "$saved_log" 2>/dev/null || true
        if [ "$rc" -ne 0 ]; then
            die "twrp install exited with status $rc (full log saved to $saved_log)"
        fi
        die "twrp install reported an error in output; refusing to proceed (full log saved to $saved_log)"
    fi
    log "twrp install succeeded"

    flash_boot_remote "$remote_boot" "$boot_size" "$boot_sha"

    adb_cmd shell "rm -f '$remote_ota' '$remote_boot'" >/dev/null 2>&1 || true

    if [ "$wipe_data" -eq 1 ]; then
        log "unmounting /sdcard and /data before formatting userdata..."
        adb_cmd shell "umount /sdcard 2>/dev/null || true; umount /data 2>/dev/null || true" || true
        if adb_cmd shell "grep -q ' /data ' /proc/mounts" 2>/dev/null; then
            die "/data is still mounted after umount; refusing to run mke2fs"
        fi
        log "formatting $USERDATA_DEV (ext4, 4096B, -I 512, -O encrypt)..."
        local mkfs_log="$HOST_WORK/mke2fs.log"
        local mkfs_rc=0
        adb_cmd shell "mke2fs -t ext4 -b 4096 -I 512 -O encrypt '$USERDATA_DEV'" > "$mkfs_log" 2>&1 || mkfs_rc=$?
        tail -n 15 "$mkfs_log" || true
        if [ "$mkfs_rc" -ne 0 ]; then
            die "mke2fs failed with exit code $mkfs_rc"
        fi
        log "userdata formatted successfully"
    fi

    if [ "$do_reboot" -eq 1 ]; then
        wait_bcb_cleared
        log "rebooting device..."
        adb_cmd reboot
    else
        log "ROM + boot flash complete. Run 'adb reboot' when ready."
    fi
}

# Parse global options before subcommand
while [ $# -gt 0 ]; do
    case "$1" in
        -s|--serial)
            [ $# -ge 2 ] || die "$1 requires a device serial"
            SERIAL="$2"; shift 2 ;;
        -h|--help)
            usage; exit 0 ;;
        push|boot|rom)
            break ;;
        *)
            die "unknown option or subcommand: $1 (try --help)" ;;
    esac
done

[ $# -gt 0 ] || { usage >&2; exit 2; }
SUBCMD="$1"
shift

case "$SUBCMD" in
    push) cmd_push "$@" ;;
    boot) cmd_boot "$@" ;;
    rom)  cmd_rom "$@" ;;
    *)    die "unknown subcommand: $SUBCMD" ;;
esac
