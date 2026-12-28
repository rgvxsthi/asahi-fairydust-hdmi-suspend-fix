#!/usr/bin/env bash
# Test-apply every patch in patches/ to a kernel checkout, leaving the ones
# that fit applied. Exits non-zero if one that should fit does not.
#
# Usage: check-patches.sh <kernel-dir> <branch-name>
set -euo pipefail

patches="$(cd "$(dirname "$0")/../../patches" && pwd)"
branch="$2"
cd "$1"
kver="$(make -s kernelversion)"
failed=0

# True when $1 is an older version than $2.
older() { [[ "$1" != "$2" && "$(printf '%s\n' "$1" "$2" | sort -V | head -1)" == "$1" ]]; }
series() { cut -d. -f1,2 <<<"$1"; }

echo "$branch is Linux $kver at $(git log --oneline -1)"
for p in "$patches"/*.patch; do
    name="$(basename "$p")"
    min="$(sed -n 's/^X-Min-Kernel: //p' "$p" | head -1)"
    if git apply --check "$p" 2>/dev/null; then
        git apply --whitespace=nowarn "$p"
        echo "::notice::applies cleanly to $branch: $name"
    elif git apply --reverse --check "$p" 2>/dev/null; then
        # Expected for 0003 on fairydust, since that patch *is* the fairydust
        # delta. Elsewhere it means the change has landed upstream and the
        # file can be dropped.
        echo "::notice::already present on $branch: $name"
    elif [[ -n "$min" ]] && older "$kver" "$min"; then
        # The branches move at different times. A patch cut for a newer release
        # is not stale on a branch that has not got there yet, and the build
        # script skips it there too.
        echo "::notice::skipped, needs $min or newer and $branch is $kver: $name"
    elif [[ -n "$min" && "$branch" != fairydust ]] && older "$(series "$min")" "$(series "$kver")"; then
        # Same thing the other way round: this branch is a whole series ahead
        # of fairydust, which is the branch the patches follow.
        echo "::warning::skipped, cut for $(series "$min") and $branch is already $kver: $name"
    else
        echo "::error::no longer applies to $branch ($kver): $name"
        git apply --check "$p" || true
        failed=1
    fi
done
exit "$failed"
