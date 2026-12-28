#!/usr/bin/env bash
# Compile the code the synced patches touch, for arm64, from a tree they have
# already been applied to. Not a full kernel, and says nothing about booting.
#
# Usage: compile-check.sh <kernel-dir>
set -euo pipefail
cd "$1"
mk() { make -s -j"$(nproc)" ARCH=arm64 "$@"; }

mk defconfig
scripts/config --module TYPEC --module TYPEC_TPS6598X --module TYPEC_DP_ALTMODE
mk olddefconfig
grep -q '^CONFIG_TYPEC_TPS6598X=' .config || { echo "::error::tipd is not enabled"; exit 1; }
mk prepare

echo "USB-C: tipd driver and Apple devicetrees"
mk drivers/usb/typec/tipd/
dtbs=(); for d in arch/arm64/boot/dts/apple/*.dts; do dtbs+=("apple/$(basename "$d" .dts).dtb"); done
mk "${dtbs[@]}"

if grep -q '^config SCHED_BORE$' init/Kconfig; then
    for state in enable disable; do
        echo "BORE: ${state}d"
        scripts/config --"$state" SCHED_BORE
        mk olddefconfig
        if [[ "$state" == enable ]]; then
            grep -q '^CONFIG_SCHED_BORE=y' .config || { echo "::error::SCHED_BORE did not stick"; exit 1; }
        fi
        mk kernel/sched/ kernel/futex/ kernel/fork.o kernel/exit.o
    done
fi
echo "::notice::compiles for arm64"
