#!/bin/bash
# The disks' tests with the fix, only the two that failed, several times.
set -euo pipefail
git apply .github/try/fix.patch
s=desktop/tests/disks.sh
sed -i -e 's/^  try "\$name"$/  for _ in 1 2 3 4 5 6; do try "$name" a_first_name_that; done/' \
  -e 's/^    try "\$name once.*$/    for _ in 1 2 3 4 5 6; do try "$name once more" a_leftover_goes_once_its_disk_is_connected_again -- --ignored; done/' $s
git diff $s
./$s
