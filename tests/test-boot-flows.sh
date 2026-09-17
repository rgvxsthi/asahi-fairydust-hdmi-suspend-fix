#!/usr/bin/env bash
# Behavioural test for the boot-default and devicetree code outside the hook:
# the build script's sync_devicetree_to_default, its exit trap, offer_pin_hook
# and record_pin, and the uninstaller's partial-removal block.
#
# Those read and write /boot and /etc/kernel by their real names, so each
# scenario runs inside a private mount namespace with a fresh tmpfs over both,
# and over /usr/lib/modules. Nothing reaches the host's copies of any of them. grubby, rpm, update-m1n1 and
# kernel-install are stubs placed first on PATH, and sudo is a function that
# just runs its arguments.
#
# Usage: test-boot-flows.sh [repo-dir]
#   As a normal user it enters an unprivileged user+mount namespace.
#   As root (CI: sudo bash tests/test-boot-flows.sh) it enters a mount
#   namespace only.
# Exit status is non-zero if any check fails or the code cannot be extracted.
set -uo pipefail

REPO="$(cd "${1:-$(dirname "$0")/..}" && pwd)"
BUILD="$REPO/asahi-fairydust-build.sh"
UNINST="$REPO/asahi-fairydust-uninstall.sh"

if [[ -z "${BOOT_FLOWS_IN_NS:-}" ]]; then
    export BOOT_FLOWS_IN_NS=1
    if [[ $EUID -eq 0 ]]; then
        exec unshare -m --propagation private bash "$0" "$REPO"
    else
        exec unshare -rm --propagation private bash "$0" "$REPO"
    fi
fi

WORK="$(mktemp -d)"
cleanup() { umount /boot /etc/kernel /usr/lib/modules 2>/dev/null; rm -rf "$WORK"; }
trap cleanup EXIT
pass=0; fail=0

# ---- extraction ----------------------------------------------------------
# A function runs from "name() {" to the first "}" in column 0. write_pin_hook
# holds the hook as a heredoc with column-0 braces of its own, so its end is
# searched for only after the heredoc terminator.
extract_fn() {
    awk -v name="$1" '
        $0 == name "() {" { on = 1 }
        on { print }
        on && name == "write_pin_hook" && $0 == "HOOK" { past = 1 }
        on && $0 == "}" && (name != "write_pin_hook" || past) { exit }
    ' "$BUILD"
}
FUNCS="$WORK/build-funcs.sh"
{
    grep -E '^(PIN_HOOK_PATH|PIN_STATE_PATH|DTB_SYNC_PENDING)=' "$BUILD"
    for f in dtb_tree_ok point_dtb_at record_pin dtb_sync_on_exit \
             write_pin_hook sync_devicetree_to_default offer_pin_hook; do
        body="$(extract_fn "$f")"
        [[ -n "$body" && "$(tail -n1 <<<"$body")" == "}" ]] \
            || { echo "cannot extract $f from $BUILD" >&2; exit 2; }
        printf '%s\n' "$body"
    done
} > "$FUNCS"
bash -n "$FUNCS" || { echo "extracted build functions do not parse" >&2; exit 2; }

PARTIAL="$WORK/uninstall-partial.sh"
awk '
    $0 == "elif [[ ${#SELECTED_KVERS[@]} -gt 0 ]]; then" { on = 1; next }
    on && $0 == "fi" { exit }
    on { print }
' "$UNINST" > "$PARTIAL"
grep -q 'update-m1n1' "$PARTIAL" || { echo "cannot extract the partial-removal block" >&2; exit 2; }
bash -n "$PARTIAL" || { echo "partial-removal block does not parse" >&2; exit 2; }

# ---- stubs -----------------------------------------------------------------
BIN="$WORK/bin"; mkdir -p "$BIN"
cat > "$BIN/grubby" <<'EOF'
#!/bin/bash
case "$1" in
  --default-kernel) cat /boot/.default ;;
  --set-default=*) echo "${1#--set-default=}" > /boot/.default ;;
esac
EOF
cat > "$BIN/update-m1n1" <<'EOF'
#!/bin/bash
echo "dtb=$(readlink /boot/dtb)" >> /boot/.m1n1
[[ -e /boot/.m1n1fail ]] && exit 1
exit 0
EOF
cat > "$BIN/rpm" <<'EOF'
#!/bin/bash
[[ "$1" == -qf ]] || exit 99
[[ "$2" == *fc44* ]]
EOF
printf '#!/bin/bash\nexit 0\n' > "$BIN/kernel-install"
chmod +x "$BIN"/*
export PATH="$BIN:$PATH"

STOCK=7.1.13-402.fc44
OURS=7.1.13-hdmifix+
NEW=7.1.14-hdmifix+
HOOK=/etc/kernel/install.d/96-fairydust-pin-default.install
RECORD=/etc/kernel/fairydust-pinned-kernel

# ---- per-scenario machine --------------------------------------------------
fresh() {
    echo "== $1"
    umount /boot /etc/kernel /usr/lib/modules 2>/dev/null
    mkdir -p /boot /etc/kernel /usr/lib/modules 2>/dev/null
    mount -t tmpfs none /boot && mount -t tmpfs none /etc/kernel \
        && mount -t tmpfs none /usr/lib/modules \
        || { echo "cannot mount tmpfs; not in a mount namespace?" >&2; exit 2; }
    mkdir -p /etc/kernel/install.d
    : > /boot/.m1n1
}
mk()      { : > "/boot/vmlinuz-$1"; : > "/boot/initramfs-$1.img"; mkdir -p "/usr/lib/modules/$1"; }
tree()    { mkdir -p "/boot/dtbs/$1/apple"; : > "/boot/dtbs/$1/apple/t6000-j314s.dtb"; : > "/boot/dtbs/$1/apple/t8112-j413.dtb"; }
stock()   { mk "$1"; mkdir -p "/boot/dtb-$1/apple"; : > "/boot/dtb-$1/apple/t6000-j314s.dtb"; }
default() { echo "/boot/vmlinuz-$1" > /boot/.default; }
record()  { printf '%s\n' "$1" > "$RECORD"; }
old_hook() { printf '#!/usr/bin/bash\nKERNEL_SUFFIXES="%s"\n# OLD COPY\nexit 0\n' "$1" > "$HOOK"; chmod +x "$HOOK"; }

dtb()   { readlink /boot/dtb; }
m1n1()  { grep -c . /boot/.m1n1; }
rec()   { cat "$RECORD" 2>/dev/null || echo NONE; }

# run_build CMD... : a subshell with the build script's helpers and functions.
run_build() {
    OUT="$(
        sudo()    { "$@"; }
        info()    { echo "INFO $*"; }
        warn()    { echo "WARN $*"; }
        ok()      { echo "OK $*"; }
        error()   { echo "ERROR $*"; exit 1; }
        confirm() { echo "ASKED $*"; [[ "${ANSWER:-n}" == y ]]; }
        # shellcheck disable=SC2034  # read by the sourced build functions
        LOG_FILE=/dev/null
        LOCALVERSION="${LOCALVERSION:--hdmifix}"
        # shellcheck source=/dev/null
        source "$FUNCS"
        eval "$*"
    )" 2>&1
}

# run_partial 'STATE': the uninstaller's partial-removal block, after eval'ing
# STATE. Arrays cannot be passed as a command prefix: bash would store the
# literal string "(x)".
run_partial() {
    OUT="$(
        sudo()    { "$@"; }
        info()    { echo "INFO $*"; }
        warn()    { echo "WARN $*"; }
        ok()      { echo "OK $*"; }
        eval "$1"
        set -e
        # shellcheck source=/dev/null
        source "$PARTIAL"
    )" 2>&1
}

check() {
    if eval "$2"; then pass=$((pass+1)); echo "  ok   $1"
    else fail=$((fail+1)); echo "  FAIL $1"
         echo "       dtb=$(dtb) default=$(cat /boot/.default 2>/dev/null) record=$(rec) m1n1=$(m1n1)"
         printf '%s\n' "$OUT" | sed 's/^/       | /'
    fi
}

# ---- build: devicetree follows the answer to the boot-default question -----
fresh "build declined; an older custom kernel stays default"
stock "$STOCK"; mk "$OURS"; tree "$OURS"; mk "$NEW"; tree "$NEW"; default "$OURS"; ln -s "dtbs/$NEW" /boot/dtb
run_build sync_devicetree_to_default
check "dtb back on the default's tree" '[[ $(dtb) == "dtbs/$OURS" && $(m1n1) == 1 ]]'

fresh "build declined; stock stays default"
stock "$STOCK"; mk "$NEW"; tree "$NEW"; default "$STOCK"; ln -s "dtbs/$NEW" /boot/dtb
run_build sync_devicetree_to_default
check "dtb on stock dtb-<version>" '[[ $(dtb) == "dtb-$STOCK" && $(m1n1) == 1 ]]'

fresh "build accepted"
stock "$STOCK"; mk "$NEW"; tree "$NEW"; default "$NEW"; ln -s "dtbs/$NEW" /boot/dtb
run_build sync_devicetree_to_default
check "no m1n1 rewrite" '[[ $(dtb) == "dtbs/$NEW" && $(m1n1) == 0 ]]'

fresh "build stopped before the question (exit trap)"
stock "$STOCK"; mk "$NEW"; tree "$NEW"; default "$STOCK"; ln -s "dtbs/$NEW" /boot/dtb
run_build 'DTB_SYNC_PENDING=1; dtb_sync_on_exit'
check "dtb put back on the default" '[[ $(dtb) == "dtb-$STOCK" && $(m1n1) == 1 ]]'
check "says why" '[[ "$OUT" == *"Stopped before the boot default was settled"* ]]'

fresh "exit trap after a finished sync does nothing"
stock "$STOCK"; mk "$NEW"; tree "$NEW"; default "$STOCK"; ln -s "dtbs/$NEW" /boot/dtb
run_build 'DTB_SYNC_PENDING=0; dtb_sync_on_exit'
check "untouched" '[[ $(dtb) == "dtbs/$NEW" && $(m1n1) == 0 ]]'

# ---- build: installing and refreshing the hook -----------------------------
fresh "fresh install, owner says yes"
mk "$OURS"; default "$OURS"
ANSWER=y run_build offer_pin_hook
check "hook executable" '[[ -x $HOOK ]]'
check "record names the default" '[[ $(rec) == "$OURS" ]]'
check "installed hook parses" 'bash -n $HOOK'

fresh "fresh install, ASSUME_YES answers no"
mk "$OURS"; default "$OURS"
ASSUME_YES=1 run_build offer_pin_hook
check "no hook, no record" '[[ ! -e $HOOK && $(rec) == NONE ]]'

fresh "PIN_HOOK=1 with a stock default"
stock "$STOCK"; default "$STOCK"
PIN_HOOK=1 run_build offer_pin_hook
check "no hook, and says why" '[[ ! -e $HOOK && "$OUT" == *"PIN_HOOK=1, but GRUB boots"* ]]'

fresh "refresh carries over old suffixes"
mk "$OURS"; default "$OURS"; old_hook "-fairydust -hdmifix -mybuild -rgvx"
run_build offer_pin_hook
check "old copy replaced" '! grep -q "OLD COPY" $HOOK && bash -n $HOOK'
check "-mybuild kept" 'grep -qx "KERNEL_SUFFIXES=\"-fairydust -hdmifix -mybuild -rgvx\"" $HOOK'
check "record names the default" '[[ $(rec) == "$OURS" ]]'

fresh "refresh with PIN_HOOK=0 after a newly accepted default"
mk "$OURS"; mk "$NEW"; default "$NEW"; record "$OURS"; old_hook "-hdmifix"
PIN_HOOK=0 run_build offer_pin_hook
check "hook file untouched" 'grep -q "OLD COPY" $HOOK'
check "record follows the new default" '[[ $(rec) == "$NEW" ]]'

fresh "refresh with a stock default"
stock "$STOCK"; default "$STOCK"; record "$OURS"; old_hook "-hdmifix"
run_build offer_pin_hook
check "record removed" '[[ $(rec) == NONE ]]'

fresh "record cannot be written: warns, does not fail"
# A directory where the record should be: tee and rm -f both fail on it, even
# as root, which a read-only remount would not manage in a user namespace.
mk "$OURS"; default "$OURS"; old_hook "-hdmifix"; mkdir "$RECORD"
run_build 'offer_pin_hook; echo "RC=$?"' 
check "returns 0 and warns" '[[ "$OUT" == *"RC=0"* && "$OUT" == *"Could not update $RECORD"* ]]'

# ---- build then dnf: the installed hook end to end --------------------------
fresh "refreshed hook, then dnf installs a stock kernel"
stock "$STOCK"; mk "$OURS"; tree "$OURS"; default "$OURS"; old_hook "-hdmifix"
run_build offer_pin_hook
stock 7.1.13-403.fc44; default 7.1.13-403.fc44; rm -f /boot/dtb; ln -s dtb-7.1.13-403.fc44 /boot/dtb
OUT="$(env PATH="$PATH" bash "$HOOK" add 7.1.13-403.fc44 2>&1)"
check "default and devicetree back on ours" '[[ $(cat /boot/.default) == "/boot/vmlinuz-$OURS" && $(dtb) == "dtbs/$OURS" && $(m1n1) == 1 ]]'

fresh "hook reports an unusable record"
stock "$STOCK"; mk "$OURS"; tree "$OURS"; default "$OURS"; old_hook "-hdmifix"
run_build offer_pin_hook
printf '\n' > "$RECORD"; default "$STOCK"
OUT="$(env PATH="$PATH" bash "$HOOK" add "$STOCK" 2>&1)"
check "says so, changes nothing" '[[ "$OUT" == *"does not name a bootable kernel"* && $(cat /boot/.default) == "/boot/vmlinuz-$STOCK" ]]'

fresh "hook tolerates a CRLF record"
stock "$STOCK"; mk "$OURS"; tree "$OURS"; default "$OURS"; old_hook "-hdmifix"
run_build offer_pin_hook
printf '%s\r\n' "$OURS" > "$RECORD"; default "$STOCK"; ln -s "dtb-$STOCK" /boot/dtb
OUT="$(env PATH="$PATH" bash "$HOOK" add "$STOCK" 2>&1)"
check "pinned anyway" '[[ $(cat /boot/.default) == "/boot/vmlinuz-$OURS" && $(dtb) == "dtbs/$OURS" ]]'

# ---- uninstaller: partial removal ------------------------------------------
fresh "newest custom kernel removed; it was pinned and on /boot/dtb"
stock "$STOCK"; mk "$OURS"; tree "$OURS"; default "$OURS"; record "$NEW"; ln -s "dtbs/$NEW" /boot/dtb
run_partial 'SELECTED_KVERS=("$NEW"); KEPT_CUSTOM=("$OURS"); RESTORE_KVER=$STOCK'
check "dtb on kept default" '[[ $(dtb) == "dtbs/$OURS" && $(m1n1) == 1 ]]'
check "record forgotten" '[[ $(rec) == NONE ]]'

fresh "a stock kernel was removed too; dnf left /boot/dtb on stock"
stock "$STOCK"; mk "$OURS"; tree "$OURS"; default "$OURS"; record "$OURS"; ln -s "dtb-$STOCK" /boot/dtb
run_partial 'SELECTED_KVERS=("$NEW"); KEPT_CUSTOM=("$OURS"); RESTORE_KVER=$STOCK'
check "dtb on kept default" '[[ $(dtb) == "dtbs/$OURS" && $(m1n1) == 1 ]]'
check "record kept" '[[ $(rec) == "$OURS" ]]'

fresh "unrelated kernel removed; everything already right"
stock "$STOCK"; mk "$OURS"; tree "$OURS"; default "$OURS"; ln -s "dtbs/$OURS" /boot/dtb
run_partial 'SELECTED_KVERS=(7.1.12-hdmifix+); KEPT_CUSTOM=("$OURS"); RESTORE_KVER=$STOCK'
check "no m1n1 rewrite" '[[ $(dtb) == "dtbs/$OURS" && $(m1n1) == 0 && "$OUT" == *"m1n1 left as it is"* ]]'

fresh "/boot/dtb dangling at dtb-<removed custom>; stock default"
stock "$STOCK"; mk "$OURS"; tree "$OURS"; default "$STOCK"; ln -s "dtb-$NEW" /boot/dtb
run_partial 'SELECTED_KVERS=("$NEW"); KEPT_CUSTOM=("$OURS"); RESTORE_KVER=$STOCK'
check "dtb on stock default" '[[ $(dtb) == "dtb-$STOCK" && $(m1n1) == 1 ]]'

fresh "kept custom default has an incomplete tree"
stock "$STOCK"; mk "$OURS"; mkdir -p "/boot/dtbs/$OURS/apple"; : > "/boot/dtbs/$OURS/apple/t6000-j314s.dtb"
default "$OURS"; ln -s "dtbs/$NEW" /boot/dtb
run_partial 'SELECTED_KVERS=("$NEW"); KEPT_CUSTOM=("$OURS"); RESTORE_KVER=$STOCK'
check "falls back to stock and warns" '[[ $(dtb) == "dtb-$STOCK" && "$OUT" == *"lacks the"* ]]'

fresh "update-m1n1 fails during partial removal"
stock "$STOCK"; mk "$OURS"; tree "$OURS"; default "$OURS"; ln -s "dtbs/$NEW" /boot/dtb; : > /boot/.m1n1fail
run_partial 'SELECTED_KVERS=("$NEW"); KEPT_CUSTOM=("$OURS"); RESTORE_KVER=$STOCK'
check "says m1n1 is not updated yet" '[[ $(dtb) == "dtbs/$OURS" && "$OUT" == *"update-m1n1 failed"* ]]'

echo "== $pass passed, $fail failed"
(( fail == 0 ))
