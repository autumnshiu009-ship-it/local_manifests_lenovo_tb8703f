#!/usr/bin/env bash
# 编译 LineageOS 22.2 (Android 15) for TB-8703F
# 用法：
#   SRC=/path/to/lineage-22.2 bash scripts/build.sh [jobs]
#   BUILD_TARGET=bootimage P8_BUILD=93 bash scripts/build.sh 4
#   BUILD_VARIANT=user P8_BUILD=93 bash scripts/build.sh 4
#   默认 -j4、BUILD_TARGET=bacon、BUILD_VARIANT=userdebug；若未指定 SRC，
#   优先使用当前目录（含 build/envsetup.sh 时），否则回退到 <repo>/src。
# 注意：不要启用 -u。AOSP 的 build/envsetup.sh 在 set -u 下会因
# 访问未定义的 ZSH_VERSION 等变量而中止（bash 5.3+）。
set -eo pipefail

PROJ="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
if [ -z "${SRC:-}" ]; then
    if [ -f "$PWD/build/envsetup.sh" ]; then
        SRC="$PWD"
    else
        SRC="$PROJ/src"
    fi
fi
JOBS="${1:-4}"
BUILD_TARGET="${BUILD_TARGET:-bacon}"
BUILD_VARIANT="${BUILD_VARIANT:-userdebug}"

if [ ! -d "$SRC/build" ]; then
    echo "错误：$SRC 不是 Android 源码树（请设置 SRC=/path/to/lineage-22.2 或在源码根目录运行）" >&2
    exit 1
fi

# Android 15 要求 JDK 21；优先使用显式 JAVA_HOME，其次探测 $HOME/tools/jdk21 与系统标准路径
if [ -z "${JAVA_HOME:-}" ]; then
    for cand in "$HOME/tools/jdk21" /usr/lib/jvm/java-21-openjdk-amd64 /usr/lib/jvm/temurin-21-jdk-amd64; do
        if [ -x "$cand/bin/java" ]; then
            JAVA_HOME="$cand"
            break
        fi
    done
fi
export JAVA_HOME="${JAVA_HOME:-$HOME/tools/jdk21}"
if [ ! -x "$JAVA_HOME/bin/java" ]; then
    echo "错误：找不到 $JAVA_HOME/bin/java（请设置 JAVA_HOME 指向 JDK 21）" >&2
    exit 1
fi

# 如有自定义工具目录（如 python wrapper），前置到 PATH
export PATH="$JAVA_HOME/bin:$HOME/.local/bin:$PATH"
if [ -d "$PROJ/bin" ]; then
    export PATH="$PROJ/bin:$PATH"
fi
if [ -d "$SRC/prebuilts/build-tools/linux-x86/bin" ]; then
    export PATH="$SRC/prebuilts/build-tools/linux-x86/bin:$PATH"
fi

# Soong/make 只有在 CCACHE_EXEC 非空时才真正启用 ccache。
CCACHE_EXEC="$(command -v ccache || true)"
if [ -n "$CCACHE_EXEC" ]; then
    export USE_CCACHE=1
    export CCACHE_EXEC
    export CCACHE_DIR="${CCACHE_DIR:-$HOME/.ccache}"
else
    export USE_CCACHE=0
    unset CCACHE_EXEC
fi

# 低内存主机（<= 16 GiB RAM）默认限制 Go 工具（soong_build）堆上限以防 OOM；
# 大内存主机保持默认，均可通过 GOMEMLIMIT / GOGC 显式覆盖。
MEM_TOTAL_KB="$(awk '/^MemTotal:/ {print $2}' /proc/meminfo 2>/dev/null || echo 0)"
if [ "${MEM_TOTAL_KB:-0}" -gt 0 ] && [ "$MEM_TOTAL_KB" -le 16777216 ]; then
    export GOMEMLIMIT="${GOMEMLIMIT:-7GiB}"
    export GOGC="${GOGC:-50}"
else
    [ -n "${GOMEMLIMIT:-}" ] && export GOMEMLIMIT
    [ -n "${GOGC:-}" ] && export GOGC
fi

cd "$SRC"

# Ubuntu 26.04 没有 ncurses5：旧 prebuilt clang / host libLLVM 依赖
# libncurses.so.5 / libtinfo.so.5。22.2 已移除 RenderScript，但 host 预编译
# 工具仍可能依赖，保留兼容链接（out 被清理后也能自动恢复）。
HOST_LIB64="$SRC/out/host/linux-x86/lib64"
mkdir -p "$HOST_LIB64"
if [ -e /usr/lib/x86_64-linux-gnu/libncurses.so.6 ]; then
    ln -sfn /usr/lib/x86_64-linux-gnu/libncurses.so.6 "$HOST_LIB64/libncurses.so.5"
fi
if [ -e /usr/lib/x86_64-linux-gnu/libtinfo.so.6 ]; then
    ln -sfn /usr/lib/x86_64-linux-gnu/libtinfo.so.6 "$HOST_LIB64/libtinfo.so.5"
fi

echo "==> JAVA_HOME=$JAVA_HOME"
java -version 2>&1 | sed -n '1p'

echo "==> source build/envsetup.sh"
# shellcheck disable=SC1091
source build/envsetup.sh

echo "==> breakfast TB8703F $BUILD_VARIANT"
# LineageOS 的 breakfast 会自动补 lineage_ 前缀，传设备名和编译变体（userdebug/user/eng）。
breakfast TB8703F "$BUILD_VARIANT"

echo "==> mka $BUILD_TARGET -j$JOBS"
mka "$BUILD_TARGET" -j"$JOBS"

P8_BUILD="${P8_BUILD:-$(date +%Y%m%d)}"

if [ "$BUILD_TARGET" = "bacon" ]; then
    # The build system can leave the previous date's zip hardlinked to the new one
    # with an identical mtime; sort by version (date) and take the newest name.
    shopt -s nullglob
    zips=(out/target/product/TB8703F/P8-8703-*.zip)
    if [ ${#zips[@]} -eq 0 ]; then
        zips=(out/target/product/TB8703F/P8-8703f-*.zip)
    fi
    if [ ${#zips[@]} -eq 0 ]; then
        zips=(out/target/product/TB8703F/lineage-22.2-*.zip)
    fi
    shopt -u nullglob

    ZIP=""
    if [ ${#zips[@]} -gt 0 ]; then
        ZIP="$(printf '%s\n' "${zips[@]}" | sort -V | tail -n 1)"
    fi

    if [ -n "$ZIP" ] && [ -f "$ZIP" ]; then
        mkdir -p "$PROJ/out"
        cp -f "$ZIP" "$PROJ/out/"
        OUT_ZIP="$PROJ/out/$(basename "$ZIP")"
        echo
        echo "产物：$OUT_ZIP"
        sha256sum "$OUT_ZIP"
    else
        echo "未找到产物 zip，检查上面的编译输出" >&2
        exit 1
    fi

    # build65: boot-artifact post-processing, on by default, NO ROOT. The OTA stays
    # canonical; this writes out/boot-signed-<build>.img (no-root, the default
    # flash image) and the manifest. Magisk was removed from the image (boot-level
    # root enters 900e on this locked bootloader), so boot-magisk-<build>.img /
    # boot-signed-magisk-<build>.img are NOT produced by default; P8_ROOT_PATCH=1
    # re-enables them only for historical records/comparison via the project
    # docs/boot-patch.env (PREINITDEVICE must not be guessed).
    # <build> defaults to the build date; set P8_BUILD=<label> to name it, or
    # P8_BOOT_ARTIFACTS=0 to skip:
    #   P8_BUILD=65 bash scripts/build.sh 4
    if [ "${P8_BOOT_ARTIFACTS:-1}" = "1" ]; then
        echo "==> p8-boot-artifacts $P8_BUILD (root patch: ${P8_ROOT_PATCH:-0})"
        bash "$PROJ/scripts/p8-boot-artifacts.sh" "$P8_BUILD" "$OUT_ZIP"
    fi
elif [ "$BUILD_TARGET" = "bootimage" ]; then
    BOOT_IMG="$SRC/out/target/product/TB8703F/boot.img"
    if [ ! -f "$BOOT_IMG" ]; then
        echo "未找到产物 $BOOT_IMG，检查上面的编译输出" >&2
        exit 1
    fi
    echo
    echo "产物：$BOOT_IMG"
    sha256sum "$BOOT_IMG"
    if [ "${P8_BOOT_ARTIFACTS:-1}" = "1" ]; then
        echo "==> p8-boot-artifacts $P8_BUILD (bootimage, root patch: ${P8_ROOT_PATCH:-0})"
        bash "$PROJ/scripts/p8-boot-artifacts.sh" "$P8_BUILD" "$BOOT_IMG"
    fi
else
    echo "==> 构建目标 $BUILD_TARGET 完成（非 bacon/bootimage，跳过 OTA 归档与 boot 签名）"
fi
