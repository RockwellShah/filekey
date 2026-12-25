#!/bin/bash
# How fast the core is here, and what memory it takes: core.sh FK
set -e
fk="$(realpath "$1")" prf="$(printf '11%.0s' $(seq 32))" at="$(mktemp -d)"
echo "RESULT $(uname -m), $(lscpu | sed -n 's/^Model name: *//p' | head -1), $(nproc) threads"
cd "$at"
head -c 1073741824 /dev/urandom >one.bin
run() { /usr/bin/time -f "RESULT $1 %e s, busy for %U + %S s, at most %M KB" "$fk" "$2" "$prf" "$3" >/dev/null; }
for _ in 1 2; do
    run "encrypt 1 GB" lock one.bin
    mkdir out && mv one.bin.filekey out/
    (cd out && run "decrypt 1 GB" unlock one.bin.filekey)
    rm -r out
done
