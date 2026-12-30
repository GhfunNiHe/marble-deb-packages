#!/bin/sh
# SPDX-License-Identifier: MIT
# Run in the target distribution after all desktop packages are installed.
set -eu
expected=${1:?Usage: verify.sh EXPECTED_VERSION WORK_DIRECTORY}
work=${2:?Missing work directory}
mkdir -p "$work"
registry=$(mktemp -d "$work/registry.XXXXXXXX")
trap 'rm -rf "$registry"' EXIT HUP INT TERM
for package in libcamera-ipa libcamera-tools libcamera-v4l2 gstreamer1.0-libcamera; do
    actual=$(dpkg-query -W -f='${Version}' "$package")
    [ "$actual" = "$expected" ] || {
        echo "ERROR: $package was replaced: expected $expected, found $actual" >&2
        exit 1
    }
    [ "$(dpkg-query -W -f='${db:Status-Abbrev}' "$package")" = 'ii ' ]
done
library=$(dpkg-query -W -f='${Package} ${Version}\n' 'libcamera0.*' | awk -v version="$expected" '$2 == version {print $1}')
[ -n "$library" ] || { echo 'ERROR: matching libcamera runtime is missing' >&2; exit 1; }
export GST_REGISTRY_1_0="$registry/registry.bin"
gst-inspect-1.0 libcamerasrc
cam --list
# Verify every installed IPA with the public key from this exact build.
modules=$(dpkg-query -L libcamera-ipa | sed -n '/\/ipa_[^/]*\.so$/p')
[ -n "$modules" ] || { echo 'ERROR: no installed IPA modules found' >&2; exit 1; }
printf '%s\n' "$modules" | while IFS= read -r file; do
    ipa_verify "$file"
done
case "$expected" in
    0.2.*) module=ipa_vimc.so ;;
    0.8.*)
        module=ipa_softisp.so
        tuning_dir=/usr/share/libcamera/ipa/softisp ;;
    0.4.*|0.7.*)
        module=ipa_soft_simple.so
        tuning_dir=/usr/share/libcamera/ipa/simple ;;
    *) module=ipa_soft_simple.so ;;
esac
case "$expected" in
    0.4.*)
        tuning="$tuning_dir/imx355.yaml"
        test -s "$tuning"
        dpkg-query -L libcamera-ipa | grep -Fxq "$tuning"
        grep -q '^      blackLevel: 4096$' "$tuning"
        grep -q '^  - Lut:$' "$tuning" ;;
    0.7.*|0.8.*)
        files=$(dpkg-query -L libcamera-ipa)
        for sensor in gc02m1 imx355 ov64b40 s5k3p9; do
            tuning="$tuning_dir/$sensor.yaml"
            test -s "$tuning"
            printf '%s\n' "$files" | grep -Fxq "$tuning"
            grep -q '^  - Ccm:$' "$tuning"
            grep -q '^      ccms:$' "$tuning"
            case "$expected:$sensor" in
                0.8.*:ov64b40|0.7.*:ov64b40) grep -q '^  - Af:$' "$tuning" ;;
                0.8.*|0.7.*) if grep -q '^  - Af:$' "$tuning"; then
                    echo "ERROR: autofocus enabled for fixed-focus $sensor" >&2
                    exit 1
                fi ;;
            esac
        done ;;
esac
if ! printf '%s\n' "$modules" | awk -F/ -v module="$module" '$NF == module {found=1} END {exit !found}'; then
    echo "ERROR: required IPA module $module is missing" >&2
    exit 1
fi
case "$expected" in
    0.8.*)
        package=libspa-0.2-libcamera
        [ "$(dpkg-query -W -f='${db:Status-Abbrev}' "$package")" = 'ii ' ] || {
            echo "ERROR: $package is not installed correctly" >&2
            exit 1
        }
        plugin=$(dpkg-query -L "$package" | sed -n '/\/spa-0\.2\/libcamera\/libspa-libcamera\.so$/p')
        [ -f "$plugin" ] || { echo "ERROR: $package is missing libspa-libcamera.so" >&2; exit 1; }
        # Resolve all symbols and enumerate a factory without a PipeWire daemon.
        python3 - "$plugin" <<'PY'
import ctypes
import os
from pathlib import Path
import sys

plugin = Path(sys.argv[1])
spa = ctypes.CDLL(str(plugin), mode=os.RTLD_NOW)
enum = spa.spa_handle_factory_enum
enum.argtypes = (ctypes.POINTER(ctypes.c_void_p), ctypes.POINTER(ctypes.c_uint32))
enum.restype = ctypes.c_int
factory = ctypes.c_void_p()
index = ctypes.c_uint32()
if enum(ctypes.byref(factory), ctypes.byref(index)) != 1 or not factory:
    sys.exit(f"ERROR: {plugin} did not return a SPA factory")

# The loader maps the real files behind the SONAME symlinks.
with open("/proc/self/maps") as maps:
    loaded = {line.split()[-1] for line in maps}
for soname in ("libcamera.so.0.8", "libcamera-base.so.0.8"):
    library = plugin.parents[2] / soname
    if str(library.resolve(strict=True)) not in loaded:
        sys.exit(f"ERROR: {plugin} did not load {library}")
print(f"Verified {plugin} with libcamera 0.8")
PY
        ;;
esac
apt-get check
audit=$(dpkg --audit)
[ -z "$audit" ] || { printf '%s\n' "$audit" >&2; exit 1; }
# shellcheck source=/dev/null
. /etc/os-release
echo "Verified libcamera $expected on $PRETTY_NAME"
