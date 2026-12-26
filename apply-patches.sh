#!/usr/bin/env bash
# Apply the LineageOS 22.2 upstream repo patches (16 repos) required for Lenovo P8 (TB-8703F / TB-8703N).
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
  "hardware_lineage_interfaces:hardware/lineage/interfaces"
  "hardware_qcom-caf_msm8953_audio:hardware/qcom-caf/msm8953/audio"
  "hardware_qcom-caf_thermal-legacy-um:hardware/qcom-caf/thermal-legacy-um"
  "hardware_qcom_wlan:hardware/qcom/wlan"
  "packages_apps_Settings:packages/apps/Settings"
  "packages_apps_ThemePicker:packages/apps/ThemePicker"
  "packages_modules_Permission:packages/modules/Permission"
  "system_libhidl:system/libhidl"
  "vendor_lineage:vendor/lineage"
)

TMP_INDEX=""
cleanup() {
  if [ -n "$TMP_INDEX" ]; then
    rm -f "$TMP_INDEX"
  fi
}
trap cleanup EXIT

is_patch_applied() {
  local target="$1" patch="$2" subj
  subj="$(git mailinfo /dev/null /dev/null < "$patch" | sed -n 's/^Subject: //p' | head -n 1)"
  if [ -n "$subj" ] && git -C "$target" log -n 100 --format=%s | grep -Fx -- "$subj" >/dev/null; then
    return 0
  fi
  if git -C "$target" apply --reverse --check "$patch" >/dev/null 2>&1; then
    return 0
  fi
  return 1
}

TOTAL_PATCHES=0
APPLIED_PATCHES=0
SKIPPED_PATCHES=0

for entry in "${MAP[@]}"; do
  slug="${entry%%:*}"
  rel="${entry##*:}"
  target="$SRC_DIR/$rel"
  [ -e "$target/.git" ] || { echo "ERROR: missing git repo $target" >&2; exit 1; }
  rebase_apply="$(git -C "$target" rev-parse --path-format=absolute --git-path rebase-apply)"
  if [ -d "$rebase_apply" ]; then
    echo "ERROR: $target has an unfinished git am session ($rebase_apply); run 'git -C "$target" am --abort' first" >&2
    exit 1
  fi

  if [ "$CHECK_ONLY" -eq 1 ]; then
    git_index="$(git -C "$target" rev-parse --path-format=absolute --git-path index)"
    TMP_INDEX="$(mktemp)"
    cp "$git_index" "$TMP_INDEX"
  fi

  for p in "$SCRIPT_DIR/patches/$slug"/*.patch; do
    [ -f "$p" ] || continue
    TOTAL_PATCHES=$((TOTAL_PATCHES + 1))
    echo "==> [$rel] $(basename "$p")"
    if is_patch_applied "$target" "$p"; then
      echo "    already applied, skipping"
      SKIPPED_PATCHES=$((SKIPPED_PATCHES + 1))
      continue
    fi
    if [ "$CHECK_ONLY" -eq 1 ]; then
      GIT_INDEX_FILE="$TMP_INDEX" git -C "$target" apply --cached "$p"
    else
      git -C "$target" am --3way "$p"
    fi
    APPLIED_PATCHES=$((APPLIED_PATCHES + 1))
  done

  if [ "$CHECK_ONLY" -eq 1 ]; then
    rm -f "$TMP_INDEX"
    TMP_INDEX=""
  fi
done
if [ "$CHECK_ONLY" -eq 1 ]; then
  echo "All ${#MAP[@]} upstream repos ($TOTAL_PATCHES patches: $APPLIED_PATCHES applicable, $SKIPPED_PATCHES already present) checked cleanly."
else
  echo "All ${#MAP[@]} upstream repos ($TOTAL_PATCHES patches: $APPLIED_PATCHES applied, $SKIPPED_PATCHES already present) processed cleanly."
fi
