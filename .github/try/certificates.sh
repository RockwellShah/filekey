#!/bin/bash
# A certificate for filekey.app that only the trial's machine trusts, for two days.   certificates.sh FOLDER
set -euo pipefail
mkdir -p "$1"
cd "$1"
openssl req -x509 -newkey rsa:2048 -nodes -keyout root.key -out root.crt -days 2 -subj "/CN=FileKey trial" \
  -addext "basicConstraints=critical,CA:TRUE" -addext "keyUsage=critical,keyCertSign,cRLSign" 2> /dev/null
openssl req -newkey rsa:2048 -nodes -keyout site.key -out site.csr -subj "/CN=filekey.app" 2> /dev/null
printf '%s\n' "basicConstraints=critical,CA:FALSE" "keyUsage=critical,digitalSignature,keyEncipherment" "extendedKeyUsage=serverAuth" "subjectAltName=DNS:filekey.app" > site.ext
openssl x509 -req -in site.csr -CA root.crt -CAkey root.key -CAcreateserial -days 2 -extfile site.ext -out site.crt 2> /dev/null
rm root.key
openssl verify -CAfile root.crt site.crt
