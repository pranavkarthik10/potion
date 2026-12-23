#!/bin/sh
# Check, then run the tests, printing only what matters.
export PATH="$HOME/.blood/bin:$PATH"
tmp=$(mktemp) || exit 1
trap 'rm -f "$tmp"' EXIT
blood check >"$tmp" 2>&1
rc=$?
grep -v "^ *|\|^$" "$tmp" | head -n "${LINES_MAX:-60}"
[ "$rc" -ne 0 ] && exit "$rc"
[ "$1" = check ] && exit 0
blood test "$@" >"$tmp" 2>&1
rc=$?
grep -v "^refused\|-->\|^ *|\|local\|arg1\|hint:\|borrow" "$tmp" | tail -n 30
exit "$rc"
