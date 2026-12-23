#!/bin/sh
# Builds, then draws scenes side by side: shots.sh DIR scene... (add :dark for dark mode)
export PATH="$HOME/.blood/bin:$PATH"
out=$1; shift; mkdir -p "$out" build
blood build potion.main -o build/potion 2>&1 | grep -v "^ *|" | head -60
for x in "$@"; do
  case $x in *:dark) ./build/potion --snap "${x%:dark}" "$out/${x%:dark}-dark.png" dark & ;; *) ./build/potion --snap "$x" "$out/$x.png" & ;; esac
done
wait
