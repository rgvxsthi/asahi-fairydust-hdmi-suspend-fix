#!/usr/bin/env bash
# Bring patches/0002 (BORE) and patches/0003 (USB-C DisplayPort) up to date
# with upstream. Only edits files in patches/; testing and committing are the
# workflow's job.
#
# 0001, the HDMI fix, is deliberately not handled. If it stops applying, either
# the bug was fixed upstream or the driver changed, and a person has to look.
#
# Usage: sync-patches.sh <kernel-dir> <message-file>
#   <kernel-dir> has branches fairydust (with some history), asahi, asahi-wip.
#   <message-file> receives the commit message. Left empty if nothing changed.
#   FORCE_USBC=1 regenerates 0003 even if the shipped one still fits.
set -euo pipefail

patches="$(cd "$(dirname "$0")/../../patches" && pwd)"
kernel="$(cd "$1" && pwd)"
: > "$2"; msg="$(cd "$(dirname "$2")" && pwd)/$(basename "$2")"
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
cd "$kernel"

die() { echo "::error::$1"; exit 1; }
use() { git checkout -qf --detach "$1"; git clean -qfd; }
fits() { use "$1"; git apply --check "$2" 2>/dev/null; }
present() { use "$1"; git apply --reverse --check "$2" 2>/dev/null; }
newest() { sort -V | tail -1; }
paths() { git apply --numstat "$1" | cut -f3 | sort; }

# ---- 0002: BORE, from its author's repository -------------------------------
bore="$patches/0002-sched-add-BORE-Burst-Oriented-Response-Enhancer.patch"
repo=firelzrd/bore-scheduler
bore_version() { sed -n 's/^+#define SCHED_BORE_VERSION *"\([0-9.]*\)".*/\1/p' "$1"; }

use fairydust
kver="$(make -s kernelversion)"
series="$(cut -d. -f1,2 <<<"$kver")"
have="$(bore_version "$bore")"
sha="$(gh api "repos/$repo/commits?path=patches/stable&per_page=1" --jq '.[0].sha')"
[[ "$sha" =~ ^[0-9a-f]{40}$ ]] || die "could not read the latest BORE commit"

# 0001-linux7.3.10-bore-7.0.6.patch -> "7.0.6 7.3.10 <file>", highest last.
pick="$(gh api "repos/$repo/contents/patches/stable?ref=$sha" --jq '.[].name' \
    | sed -nE "s/^(0001-linux(${series//./\\.}(\.[0-9]+|-rc[0-9]+)?)-bore-([0-9]+(\.[0-9]+)+)\.patch)\$/\4 \2 \1/p" \
    | newest)"
read -r new cut_for file <<<"$pick" || true
echo "BORE: have $have, upstream offers ${new:-nothing} for Linux $series (fairydust is $kver)"

if [[ -n "${new:-}" && "$(printf '%s\n' "$have" "$new" | newest)" == "$new" ]] \
    && { [[ "$new" != "$have" ]] || ! fits fairydust "$bore"; }; then
    gh api -H 'Accept: application/vnd.github.raw' \
        "repos/$repo/contents/patches/stable/$file?ref=$sha" > "$tmp/bore"
    [[ "$(bore_version "$tmp/bore")" == "$new" ]] || die "$file does not contain BORE $new"

    # This is committed without anyone reading it, so it may only touch the
    # files BORE already touches, and may not create links or executables.
    extra="$(comm -13 <(paths "$bore") <(paths "$tmp/bore"))"
    [[ -z "$extra" ]] || die "BORE $new touches files it did not before: ${extra//$'\n'/ }"
    ! grep -vqE '^ create mode 100644 |^$' <<<"$(git apply --summary "$tmp/bore")" \
        || die "BORE $new does more than edit and create plain files"

    if fits fairydust "$tmp/bore"; then
        min="${cut_for%-rc*}"
        [[ "$min" == *.*.* ]] || min="$min.0"
        {
            cat <<EOF
From: Masahito S <firelzrd@gmail.com>
Subject: [PATCH] sched: add BORE (Burst-Oriented Response Enhancer)
X-Summary: BORE scheduler - keeps the desktop responsive under heavy load
X-Who-Needs-It: Optional and opinionated. Needs a $min or newer $series kernel and CONFIG_SCHED_BORE. Runtime-tunable via /proc/sys/kernel/sched_bore.
X-Min-Kernel: $min

BORE $new by Masahito Suzuki, unmodified:
https://github.com/$repo/blob/$sha/patches/stable/$file

BORE extends the fair scheduler with per-task burst tracking, favouring
tasks with short burst times so interactive work stays responsive when
background load is heavy. It applies on top of the existing fair
scheduler rather than replacing it, and CONFIG_SCHED_BORE defaults to y.

The behaviour is runtime tunable through /proc/sys/kernel/sched_bore,
so it can be disabled without rebuilding the kernel if it causes
regressions.

Added by .github/workflows/sync-patches.yml after it applied to fairydust
$kver and the files it touches compiled for arm64. Not booted.
---
EOF
            sed -n '/^diff --git /,$p' "$tmp/bore"
        } > "$bore"
        echo "- BORE $have -> $new (cut for Linux $cut_for)" >> "$msg"
    elif fits fairydust "$bore"; then
        echo "::warning::BORE $new does not apply to fairydust $kver yet, keeping $have"
    fi
fi
# Not left to check-patches.sh, which accepts "this branch is too old": on
# fairydust itself the patch has to go in.
fits fairydust "$bore" || die "no BORE patch fits fairydust $kver; the build script will skip it"

# ---- 0003: USB-C DisplayPort, from the top of fairydust ---------------------
usbc="$patches/0003-fairydust-usb-c-displayport-alt-mode.patch"
usbc_ok() {
    local b
    present fairydust "$1" || return 1
    for b in asahi asahi-wip; do fits "$b" "$1" || present "$b" "$1" || return 1; done
}

if [[ "${FORCE_USBC:-0}" == 1 ]] || ! usbc_ok "$usbc"; then
    echo "USB-C: regenerating from the top of fairydust"
    # fairydust is the asahi tree with the USB-C commits on top, so walk down
    # from the tip for as long as commits stay inside these paths. Not a range
    # from a release tag: the newest tag can be a thousand commits behind.
    # Going one commit too far is caught below, because the result then holds
    # something asahi already has and no longer applies there.
    base=fairydust; n=0
    while :; do
        git rev-parse -q --verify "$base^2" >/dev/null && break
        git rev-parse -q --verify "$base^1" >/dev/null || die "ran out of fairydust history after $n commits"
        grep -qvE '^(arch/arm64/boot/dts/apple/|drivers/usb/typec/tipd/|arch/arm64/configs/asahi\.config$)' \
            <<<"$(git diff --name-only "$base^" "$base")" && break
        base="$base^"; n=$((n + 1))
    done
    ((n > 0)) || die "the top of fairydust is no longer USB-C work; 0003 needs a person"

    pathspec=(arch/arm64/boot/dts/apple drivers/usb/typec/tipd)
    {
        sed -n '/^From: /,/^$/p' "$usbc" \
            | sed -E "s/\([0-9]+ commits\)/($(git rev-list --count "$base..fairydust" -- "${pathspec[@]}") commits)/"
        cat <<EOF
Squashed from the commits on top of the fairydust branch in
AsahiLinux/linux, limited to the Apple devicetrees and the tipd driver:

$(git log --reverse --format='  %h %s' "$base..fairydust" -- "${pathspec[@]}")

This exists so distributions that build the release branch, such as Asahi
ALARM's linux-asahi, can get USB-C DisplayPort output without switching
their kernel source to a different branch.

Upstream marks several of these commits HACK, and the fairydust branch is
explicitly experimental. In particular the ps_atc1_common power domain is
forced always-on, which has battery implications on a laptop. Only one
USB-C port drives a display.

Not authored here. Generated by .github/workflows/sync-patches.yml from
https://github.com/AsahiLinux/linux/compare/$(git rev-parse "$base")...$(git rev-parse fairydust)
---
EOF
        git diff --stat=78 "$base" fairydust -- "${pathspec[@]}"
        echo
        git diff --abbrev=10 "$base" fairydust -- "${pathspec[@]}"
    } > "$tmp/usbc"
    usbc_ok "$tmp/usbc" || die "the regenerated USB-C patch does not fit every branch; 0003 needs a person"
    if ! cmp -s <(sed -n '/^diff --git /,$p' "$usbc" | grep -v '^index ') \
                <(sed -n '/^diff --git /,$p' "$tmp/usbc" | grep -v '^index '); then
        cat "$tmp/usbc" > "$usbc"
        echo "- USB-C DisplayPort regenerated from fairydust $(git rev-parse --short fairydust)" >> "$msg"
    fi
fi

if [[ -s "$msg" ]]; then
    { echo "Sync patches with upstream"; echo; cat "$msg"; } > "$tmp/msg"
    cat "$tmp/msg" > "$msg"
    cat "$msg"
else
    echo "Everything is up to date"
fi
