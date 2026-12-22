#!/bin/bash
# Checks that files go between FileKey's apps and filekey.app (see exchange.py), with every one of them that runs on this system. The Mac
# app's needs Xcode's tools, and filekey.app's needs bun.
#   tests/exchange.sh lock FOLDER   encrypts files with each, into a folder of its own in FOLDER
#   tests/exchange.sh open FOLDER   opens everything in FOLDER with each
set -euo pipefail
what="$1" folder="$2" python=python3 failed=0
here="$(cd "$(dirname "$0")" && pwd)"
desktop="$(dirname "$here")"
exchange() { # NAME TOOL...
    local name="$1" made
    shift
    if [ "$what" = lock ]; then
        "$python" "$here/exchange.py" lock "$folder/$name" "$@"
        return
    fi
    for made in "$folder"/*/; do
        echo "== $(basename "$made"), opened by $name"
        "$python" "$here/exchange.py" open "$made" "$@" || failed=1
    done
}
case "$(uname -s)" in
Darwin)
    mac="$desktop/../mac/Sources"
    mkdir -p "$desktop/target"
    swiftc -O -swift-version 5 -sdk "$(xcrun --sdk macosx --show-sdk-path)" -module-name fkcli \
        "$mac"/Core/*.swift "$mac"/SecurityKey/*.swift "$mac/CLI/main.swift" -o "$desktop/target/fkcli"
    exchange mac "$desktop/target/fkcli"
    ;;
Linux)
    (cd "$desktop" && cargo build --locked -p filekey-core --example fk)
    exchange linux "$desktop/target/debug/examples/fk"
    (cd "$desktop/../reference" && bun install --frozen-lockfile)
    exchange web bun "$here/web-fk.ts"
    ;;
*)
    python=python
    (cd "$desktop" && cargo build --locked -p filekey-core --example fk)
    exchange windows "$desktop/target/debug/examples/fk.exe"
    ;;
esac
exit $failed
