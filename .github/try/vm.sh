#!/usr/bin/env bash
# Could this Linux machine run Windows 11 in a virtual machine that has a TPM? What it has, and what Microsoft offers for trials.
ls -l /dev/kvm; nproc; free -g; df -h / /mnt; lscpu | grep -i 'model name\|virtual\|hyperv'
sudo apt-get update -qq; apt-cache policy qemu-system-x86 ovmf swtpm swtpm-tools genisoimage wimtools | grep -A2 '^[a-z]' | grep -v Installed
page=$(mktemp)
curl -sL -A 'Mozilla/5.0 (Windows NT 10.0; Win64; x64)' https://www.microsoft.com/en-us/evalcenter/download-windows-11-enterprise -o "$page"
wc -c "$page"; grep -o '<title>[^<]*' "$page"
grep -oE 'https://go\.microsoft\.com/fwlink/[^"]*' "$page" | sed 's/&amp;/\&/g' | sort -u | while read -r link; do
    echo "$link -> $(curl -sIL -o /dev/null -w '%{http_code} %{url_effective} %header{content-length}' "$link")"
done
grep -oiE '(aria-label|data-bi-[a-z]*)="[^"]*(iso|64-bit)[^"]*"' "$page" | sort -u | head -40
exit 0
