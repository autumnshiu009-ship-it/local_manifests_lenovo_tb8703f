#!/usr/bin/env bash
# Apply the 18 LineageOS 22.2 upstream repo patches (13 repos) required for Lenovo P8 (TB-8703F / TB-8703N).
# Usage: ./apply-patches.sh [/path/to/lineage-22.2-src] [--check]
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SRC_DIR="${1:-$PWD}"
CHECK_ONLY=0
if [ "${2:-}" = "--check" ] || [ "${1:-}" = "--check" ]; then
  CHECK_ONLY=1
  [ "${1:-}" = "--check" ] && SRC_DIR="$PWD"
fi

declare -a MAP=(
  "build_blueprint:build/blueprint"
  "build_soong:build/soong"
  "device_qcom_sepolicy-legacy-um:device/qcom/sepolicy-legacy-um"
  "frameworks_av:frameworks/av"
  "frameworks_base:frameworks/base"
  "frameworks_native:frameworks/native"
  "hardware_interfaces:hardware/interfaces"
  "hardware_qcom-caf_msm8953_audio:hardware/qcom-caf/msm8953/audio"
  "hardware_qcom-caf_thermal-legacy-um:hardware/qcom-caf/thermal-legacy-um"
  "hardware_qcom_wlan:hardware/qcom/wlan"
  "packages_apps_Settings:packages/apps/Settings"
  "system_libhidl:system/libhidl"
  "vendor_lineage:vendor/lineage"
)

for entry in "${MAP[@]}"; do
  slug="${entry%%:*}"
  rel="${entry##*:}"
  target="$SRC_DIR/$rel"
  [ -d "$target/.git" ] || { echo "ERROR: missing git repo $target" >&2; exit 1; }
  for p in "$SCRIPT_DIR/patches/$slug"/*.patch; do
    [ -f "$p" ] || continue
    echo "==> [$rel] $(basename "$p")"
    if [ "$CHECK_ONLY" -eq 1 ]; then
      git -C "$target" apply --check "$p"
    else
      subj="$(git mailinfo /dev/null /dev/null < "$p" | sed -n 's/^Subject: //p' | head -n 1)"
      if { [ -n "$subj" ] && git -C "$target" log -n 20 --format=%s | grep -Fx -- "$subj" >/dev/null; } || \
         git -C "$target" apply --reverse --check "$p" >/dev/null 2>&1; then
        echo "    already applied, skipping"
      else
        git -C "$target" am --3way "$p"
      fi
    fi
  done
done
echo "All 13 upstream repos (18 patches) processed cleanly."
