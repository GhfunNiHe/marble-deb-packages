#!/usr/bin/env bash
# Export a single .dsc with exactly the files its checksums cover. No binary build.
set -euo pipefail
name=$1
out=$(realpath -m "$2/$name")
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
case $name in
    libcamera-*) python3 libcamera/prepare.py "${name#libcamera-}" "$work" ;;
    *) .github/scripts/prepare-source.sh "$name" "$work/source" ;;
esac
cd "$work/source"
source_name=$(dpkg-parsechangelog -SSource)
version=$(dpkg-parsechangelog -SVersion)
dsc="${source_name}_${version#*:}.dsc"
dpkg-source -b .
cd ..
mkdir -p "$out"
cp "$dsc" "$out/"
awk '/^Checksums-Sha256:/ { read_files=1; next } /^[^ ]/ { read_files=0 } read_files {print $3}' "$dsc" |
    while read -r file; do
        [[ $file != */* && $file == *.tar.* ]]
        cp -- "$file" "$out/"
    done
# Verify that a fresh builder can unpack this archive and apply every patch.
dpkg-source -x "$out/$dsc" verify
