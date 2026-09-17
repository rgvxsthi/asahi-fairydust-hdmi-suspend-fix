#!/usr/bin/env bash
# Behavioural test for the kernel-install hook that write_pin_hook() emits.
#
# The hook is extracted from the build script's heredoc, every /boot,
# /usr/lib/modules and /etc/kernel path is redirected into a per-scenario temp
# root, and it runs
# with a sealed PATH: stubbed grubby / rpm / update-m1n1 plus symlinks to only
# the coreutils it needs. Nothing on the host can be reached, and a real
# grubby or update-m1n1 on the host can never be picked up by accident.
#
# Usage: test-pin-hook.sh [path/to/asahi-fairydust-build.sh]
# Exit status is non-zero if any check fails, or if the hook cannot be extracted.
set -uo pipefail

BUILD="${1:-$(cd "$(dirname "$0")/.." && pwd)/asahi-fairydust-build.sh}"
[[ -r "$BUILD" ]] || { echo "cannot read $BUILD" >&2; exit 2; }

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
pass=0; fail=0

# ---- extraction ----------------------------------------------------------
RAW="$WORK/hook.raw"
sed -n "/^    cat > \"\$tmp\" <<'HOOK'\$/,/^HOOK\$/p" "$BUILD" > "$RAW"
[[ "$(head -1 "$RAW")" == "    cat > \"\$tmp\" <<'HOOK'" && "$(tail -1 "$RAW")" == HOOK ]] \
    || { echo "hook heredoc not found or unterminated in $BUILD" >&2; exit 2; }
sed -i '1d;$d' "$RAW"
[[ "$(head -1 "$RAW")" == "#!/usr/bin/bash" ]] || { echo "hook has no shebang" >&2; exit 2; }
[[ "$(grep -c '@@SUFFIXES@@' "$RAW")" == 1 ]] || { echo "@@SUFFIXES@@ placeholder missing" >&2; exit 2; }
bash -n "$RAW" || { echo "hook does not parse" >&2; exit 2; }

# Tools the hook and stubs may use. Everything else is absent from PATH.
SYS="$WORK/sys"; mkdir -p "$SYS"
for t in bash sed grep sort paste timeout head readlink ln cat; do
    ln -s "$(command -v "$t")" "$SYS/$t" || { echo "missing host tool $t" >&2; exit 2; }
done

STOCK=7.1.13-402.fc44
OURS=7.1.13-hdmifix+

# ---- scenario plumbing -----------------------------------------------------
# new_scenario NAME [SUFFIXES]
new_scenario() {
    echo "== $1"
    S="$(mktemp -d "$WORK/s.XXXXXX")"; R="$S/root"; BIN="$S/bin"; ST="$S/state"
    mkdir -p "$R/boot/dtbs" "$R/usr/lib/modules" "$R/etc/kernel" "$BIN" "$ST"
    : > "$ST/owned"; : > "$ST/calls"
    local suffixes="${2:--hdmifix -fairydust -rgvx}"
    H="$S/hook"
    sed "s|@@SUFFIXES@@|$suffixes|" "$RAW" \
      | sed -E "s#(^|[^A-Za-z0-9_.])/(boot|usr/lib/modules|etc/kernel)#\\1$R/\\2#g" > "$H"
    # Every non-comment path must now be inside the temp root.
    if grep -v '^[[:space:]]*#' "$H" | grep -qE '(^|[^A-Za-z0-9_.])/(boot|usr/lib/modules|etc/kernel)([^A-Za-z0-9_-]|$)'; then
        echo "path rewrite left a real /boot, /usr/lib/modules or /etc/kernel reference" >&2; exit 2
    fi
    cat > "$BIN/grubby" <<EOF
#!$BASH
echo "grubby \$*" >> "$ST/calls"
case "\$1" in
  --default-kernel) cat "$ST/default" ;;
  --set-default=*) [[ -e "$ST/grubby_fail" ]] && exit 1; echo "\${1#--set-default=}" > "$ST/default" ;;
  *) exit 99 ;;
esac
EOF
    cat > "$BIN/rpm" <<EOF
#!$BASH
[[ "\$1" == -qf ]] || exit 99
[[ -e "$ST/rpm_hang" ]] && exit 124
grep -qxF -- "\$2" "$ST/owned"
EOF
    cat > "$BIN/update-m1n1" <<EOF
#!$BASH
echo "update-m1n1 dtb=\$(readlink "$R/boot/dtb")" >> "$ST/calls"
[[ -e "$ST/m1n1_fail" ]] && exit 1
exit 0
EOF
    chmod +x "$BIN"/*
}

# kernel NAME owned|unowned [noinitrd] [nomods] [nodtbs] [dtbs=none|t6|t81]
kernel() {
    local k="$1" own="$2"; shift 2
    local opts=" $* "
    : > "$R/boot/vmlinuz-$k"
    [[ "$opts" == *" noinitrd "* ]] || : > "$R/boot/initramfs-$k.img"
    [[ "$opts" == *" nomods "* ]]   || mkdir -p "$R/usr/lib/modules/$k"
    if [[ "$own" == owned ]]; then
        printf '%s\n' "$R/boot/vmlinuz-$k" "$R/usr/lib/modules/$k" >> "$ST/owned"
        mkdir -p "$R/boot/dtb-$k/apple"; : > "$R/boot/dtb-$k/apple/t6000-j314s.dtb"
    elif [[ "$opts" != *" nodtbs "* ]]; then
        # update-m1n1 needs both families, so a complete tree has both.
        local which=both o
        for o in "$@"; do [[ "$o" == dtbs=* ]] && which="${o#dtbs=}"; done
        mkdir -p "$R/boot/dtbs/$k/apple"
        [[ "$which" == both || "$which" == t6 ]]  && : > "$R/boot/dtbs/$k/apple/t6000-j314s.dtb"
        [[ "$which" == both || "$which" == t81 ]] && : > "$R/boot/dtbs/$k/apple/t8112-j413.dtb"
    fi
}
default() { echo "$R/boot/vmlinuz-$1" > "$ST/default"; }
link_dtb() { ln -s "$1" "$R/boot/dtb"; }
pin() { printf '%s\n' "$1" > "$R/etc/kernel/fairydust-pinned-kernel"; }

# Standard machine: stock (owned) + ours (unowned), the build script having
# recorded ours as the kernel to keep.
standard() { kernel "$STOCK" owned; kernel "$OURS" unowned; default "$1"; link_dtb "dtb-$STOCK"; pin "$OURS"; }

snapshot() { (cd "$R" && find . -printf '%p|%y|%l\n' | sort; cat "$ST/default" 2>/dev/null); }

# run CMD KVER [nogrubby] [nom1n1]
run() {
    local p="$SYS"
    local b; for b in grubby rpm update-m1n1; do
        [[ " ${*:3} " == *" no${b//-/} "* ]] && continue
        mkdir -p "$S/path"; ln -sf "$BIN/$b" "$S/path/$b"
    done
    [[ -d "$S/path" ]] && p="$S/path:$SYS"
    # shellcheck disable=SC2034  # read by the noop checks through eval
    BEFORE="$(snapshot)"
    OUT="$(env -i PATH="$p" HOME="$S" "$SYS/bash" "$H" "$1" "$2" 2>&1)"; RC=$?
    # shellcheck disable=SC2034
    AFTER="$(snapshot)"
}

check() {
    if eval "$2"; then pass=$((pass+1)); echo "  ok   $1"
    else fail=$((fail+1)); echo "  FAIL $1"
         echo "       rc=$RC out=$(printf %q "$OUT")"
         sed 's/^/       call: /' "$ST/calls"
    fi
}
dtb()        { readlink "$R/boot/dtb"; }
dflt()       { cat "$ST/default"; }
m1n1_calls() { grep -c '^update-m1n1' "$ST/calls"; }
sets()       { grep -c -- '--set-default' "$ST/calls"; }
noop() {
    check "exit 0" '[[ $RC == 0 ]]'
    check "filesystem and default unchanged" '[[ "$BEFORE" == "$AFTER" ]]'
    check "no set-default, no update-m1n1" '[[ $(sets) == 0 && $(m1n1_calls) == 0 ]]'
}

# ---- scenarios -------------------------------------------------------------
new_scenario "dnf adds stock kernel and takes default; dtb on stock"
standard "$STOCK"; run add "$STOCK"
check "exit 0" '[[ $RC == 0 ]]'
check "default pinned to ours" '[[ $(dflt) == "$R/boot/vmlinuz-$OURS" ]]'
check "dtb -> dtbs/ours, relative" '[[ $(dtb) == "dtbs/$OURS" ]]'
check "update-m1n1 ran once, after the link moved" '[[ $(m1n1_calls) == 1 ]] && grep -qxF "update-m1n1 dtb=dtbs/$OURS" "$ST/calls"'

new_scenario "stock kernel removed; default already ours; dtb relinked to stock"
standard "$OURS"; run remove 7.1.13-401.fc44
check "exit 0" '[[ $RC == 0 ]]'
check "no set-default on remove" '[[ $(sets) == 0 && $(dflt) == "$R/boot/vmlinuz-$OURS" ]]'
check "dtb -> ours, update-m1n1 once" '[[ $(dtb) == "dtbs/$OURS" && $(m1n1_calls) == 1 ]]'

new_scenario "stock add while default already ours: no redundant set-default"
standard "$OURS"; run add "$STOCK"
check "no set-default" '[[ $(sets) == 0 ]]'
check "dtb -> ours" '[[ $(dtb) == "dtbs/$OURS" ]]'

new_scenario "dtb already ours by absolute link: nothing to do"
standard "$OURS"; rm "$R/boot/dtb"; link_dtb "$R/boot/dtbs/$OURS"; run add "$STOCK"; noop

new_scenario "dtb already ours by relative link: nothing to do"
standard "$OURS"; rm "$R/boot/dtb"; link_dtb "dtbs/$OURS"; run add "$STOCK"; noop

new_scenario "hook run twice: second run is a no-op"
standard "$STOCK"; run add "$STOCK"; : > "$ST/calls"; run add "$STOCK"; noop

new_scenario "a second custom kernel is being installed: hook stays out of it"
standard "$STOCK"; kernel 7.1.14-hdmifix+ unowned; run add 7.1.14-hdmifix+; noop

new_scenario "our kernel removed: hook does nothing"
standard "$STOCK"; kernel 7.1.12-hdmifix+ unowned; run remove "$OURS"; noop

new_scenario "stock removed while stock is the chosen default: nothing"
standard "$STOCK"; run remove 7.1.13-401.fc44; noop

new_scenario "unrelated commands ignored"
standard "$STOCK"; run inspect "$STOCK"; noop

new_scenario "two custom kernels: the recorded one is pinned, not the newer build"
standard "$STOCK"; kernel 7.1.14-hdmifix+ unowned; pin "$OURS"; run add "$STOCK"
check "pinned recorded ($OURS)" '[[ $(dflt) == "$R/boot/vmlinuz-$OURS" && $(dtb) == "dtbs/$OURS" ]]'

new_scenario "two custom kernels, older one is default, stock removed: its dtb follows"
kernel "$STOCK" owned; kernel "$OURS" unowned; kernel 7.1.14-hdmifix+ unowned
default "$OURS"; link_dtb "dtb-$STOCK"; pin "$OURS"; run remove 7.1.13-401.fc44
check "dtb -> older default" '[[ $(dtb) == "dtbs/$OURS" && $(m1n1_calls) == 1 && $(sets) == 0 ]]'

new_scenario "no pin record: nothing pinned"
standard "$STOCK"; rm "$R/etc/kernel/fairydust-pinned-kernel"; run add "$STOCK"; noop

new_scenario "pin record names a kernel that is gone: nothing"
standard "$STOCK"; pin 7.1.10-hdmifix+; run add "$STOCK"; noop

new_scenario "pin record names a stock kernel: nothing"
standard "$STOCK"; pin "$STOCK"; run add 7.1.13-403.fc44; noop

new_scenario "custom kernel without initramfs is never pinned"
kernel "$STOCK" owned; kernel "$OURS" unowned noinitrd; default "$STOCK"; link_dtb "dtb-$STOCK"; pin "$OURS"
run add "$STOCK"; noop

new_scenario "custom kernel without modules is never pinned"
kernel "$STOCK" owned; kernel "$OURS" unowned nomods; default "$STOCK"; link_dtb "dtb-$STOCK"; pin "$OURS"
run add "$STOCK"; noop

new_scenario "rpm query times out: kernel treated as owned, nothing pinned"
standard "$STOCK"; : > "$ST/rpm_hang"; run add "$STOCK"; noop

new_scenario "suffix -fc44 (matches stock) with a stock kernel recorded" "-fc44"
kernel "$STOCK" owned; kernel 7.1.12-401.fc44 owned; default "$STOCK"; link_dtb "dtb-$STOCK"; pin 7.1.12-401.fc44
run add "$STOCK"; noop

new_scenario "regex-hostile suffix '-.*' is sanitised to nothing" "-.*"
standard "$STOCK"; run add "$STOCK"; noop

new_scenario "grubby cannot pin: dtb stays stock, exit 0"
standard "$STOCK"; : > "$ST/grubby_fail"; run add "$STOCK"
check "exit 0" '[[ $RC == 0 ]]'
check "dtb untouched, no update-m1n1" '[[ $(dtb) == "dtb-$STOCK" && $(m1n1_calls) == 0 ]]'
check "warns on stderr" '[[ "$OUT" == *"could not pin"* ]]'

new_scenario "no grubby on PATH: nothing"
standard "$STOCK"; run add "$STOCK" nogrubby; noop

new_scenario "update-m1n1 fails: exact original link restored, exit 0"
standard "$OURS"; : > "$ST/m1n1_fail"; run add "$STOCK"
check "exit 0" '[[ $RC == 0 ]]'
check "link restored byte-for-byte" '[[ $(dtb) == "dtb-$STOCK" ]]'
check "update-m1n1 was attempted on ours" '[[ $(m1n1_calls) == 1 ]] && grep -qxF "update-m1n1 dtb=dtbs/$OURS" "$ST/calls"'
check "tells the owner how to rerun" '[[ "$OUT" == *"update-m1n1 failed"* ]]'

new_scenario "no update-m1n1 on PATH: link left alone"
standard "$OURS"; run add "$STOCK" noupdatem1n1; noop

new_scenario "FirmwareDT (no /boot/dtb): nothing created"
standard "$OURS"; rm "$R/boot/dtb"; run add "$STOCK"; noop

new_scenario "/boot/dtb is a real directory: untouched"
standard "$OURS"; rm "$R/boot/dtb"; mkdir "$R/boot/dtb"; run add "$STOCK"; noop

for which in none t6 t81; do
    new_scenario "our dtbs tree has dtbs=$which, not both families: stock link kept"
    kernel "$STOCK" owned; kernel "$OURS" unowned "dtbs=$which"; default "$OURS"; link_dtb "dtb-$STOCK"; pin "$OURS"
    run add "$STOCK"; noop
done

echo "== $pass passed, $fail failed"
(( fail == 0 ))
