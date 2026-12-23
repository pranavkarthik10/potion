#!/bin/sh
# Check, then run the tests, printing only what matters.
export PATH="$HOME/.blood/bin:$PATH"
blood check 2>&1 | grep -v "^ *|\|^$" | head -${LINES_MAX:-60}
[ "$1" = check ] && exit
blood test "$@" 2>&1 | grep -v "^refused\|-->\|^ *|\|local\|arg1\|hint:\|borrow" | tail -30
