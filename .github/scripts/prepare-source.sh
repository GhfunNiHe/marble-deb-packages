#!/usr/bin/env bash
# Prepare a clean Debian source tree and leave the original tarball beside it.
set -euo pipefail

package=${1:?Usage: prepare-source.sh PACKAGE DESTINATION}
dest=$(realpath -m "${2:?Missing source destination}")
root=$(cd "$(dirname "$0")/../.." && pwd)
overlay=$root/$package
mkdir -p "$(dirname "$dest")"
cd "$(dirname "$dest")"

fetch() {
    echo "Downloading $1"
    curl -fLsS --retry 3 --connect-timeout 30 --max-time 300 -o "$2" "$1"
}

snapshot() {
    local repo=$1 ref=$2 archive=$3
    case "$repo" in
        *gitlab*)
            fetch "$repo/-/archive/$ref/${repo##*/}-$ref.tar.gz" "$archive"
            # GitLab can return bzip2 for a .tar.gz URL. dpkg-source relies on the suffix.
            if [[ $(head -c 3 "$archive") == BZh ]]; then
                bzip2 -dc "$archive" | gzip -n > "$archive.tmp"
                mv "$archive.tmp" "$archive"
            fi
            ;;
        *) fetch "$repo/archive/$ref.tar.gz" "$archive" ;;
    esac
    mkdir "$dest"
    tar -xf "$archive" -C "$dest" --strip-components=1
}

case "$package" in
    firmware-xiaomi-marble|linux-xiaomi-marble|pipewire-plugin-libcamera)
        exec "$overlay/prepare-source" "$dest"
        ;;
    libmbim|libfprint|callaudiod|wireplumber)
        while read -r _ archive; do
            case "$package:$archive" in
                libfprint:*.orig.tar.*) pool=https://ports.ubuntu.com/ubuntu-ports/pool/main/libf/libfprint ;;
                libfprint:*) pool=https://deb.debian.org/debian/pool/main/libf/libfprint ;;
                libmbim:*) pool=https://deb.debian.org/debian/pool/main/libm/libmbim ;;
                callaudiod:*) pool=https://deb.debian.org/debian/pool/main/c/callaudiod ;;
                wireplumber:*) pool=https://deb.debian.org/debian/pool/main/w/wireplumber ;;
            esac
            fetch "$pool/$archive" "$archive"
        done < "$overlay/SHA256SUMS"
        sha256sum -c "$overlay/SHA256SUMS"
        mkdir "$dest"
        tar -xf "${package}_"*.orig.tar.* -C "$dest" --strip-components=1
        tar -xf "${package}_"*.debian.tar.* -C "$dest"
        ;;
    marble-device-support)
        snapshot "${SRC_DEVSUPPORT_REPO:-https://github.com/GhfunNiHe/marble-device-support}" \
            "${SRC_DEVSUPPORT_REF:-$(cat "$overlay/COMMIT")}" "$package.tar.gz"
        # The pinned source uses quilt. Release builds select their own upstream ref.
        if [[ -z ${SRC_DEVSUPPORT_REF:-} ]]; then
            version=$(dpkg-parsechangelog -l "$dest/debian/changelog" -SVersion)
            mv "$package.tar.gz" "${package}_${version%-*}.orig.tar.gz"
        fi
        ;;
    libva-v4l2-iris)
        snapshot "${SRC_LIBVA_REPO:-https://github.com/FFT-infra/qualcomm-iris-vaapi}" \
            "${SRC_LIBVA_REF:-$(cat "$overlay/COMMIT")}" "$package.tar.gz"
        ;;
    libqmi|modemmanager|swclock-offset|hexagonrpc|libssc|iio-sensor-proxy-ssc|marble-fpc-sensor)
        version=$(dpkg-parsechangelog -l "$overlay/debian/changelog" -SVersion)
        upstream=${version#*:}
        upstream=${upstream%-*}
        orig=${package}_$upstream.orig.tar.gz
        case "$package" in
            libqmi)
                snapshot "${SRC_LIBQMI_REPO:-https://gitlab.freedesktop.org/mobile-broadband/libqmi}" \
                    "${SRC_LIBQMI_REF:-$(cat "$overlay/COMMIT")}" "$orig"
                ;;
            modemmanager)
                snapshot "${SRC_MODEMMANAGER_REPO:-https://gitlab.freedesktop.org/mobile-broadband/ModemManager}" \
                    "${SRC_MODEMMANAGER_REF:-$(cat "$overlay/COMMIT")}" "$orig"
                ;;
            swclock-offset)
                snapshot "$(cat "$overlay/URL")" "$(cat "$overlay/COMMIT")" "$orig"
                ;;
            hexagonrpc)
                snapshot "${SRC_HEXAGONRPC_REPO:-https://github.com/linux-msm/hexagonrpc}" \
                    "${SRC_HEXAGONRPC_REF:-v$upstream}" "$orig"
                ;;
            libssc)
                snapshot "${SRC_LIBSSC_REPO:-https://codeberg.org/DylanVanAssche/libssc}" \
                    "${SRC_LIBSSC_REF:-v$upstream}" "$orig"
                ;;
            iio-sensor-proxy-ssc)
                snapshot "${SRC_IIO_REPO:-https://gitlab.freedesktop.org/hadess/iio-sensor-proxy}" \
                    "${SRC_IIO_REF:-$upstream}" "$orig"
                ;;
            marble-fpc-sensor)
                SRC_DEVSUPPORT_REF=$(cat "$overlay/COMMIT") \
                    "$root/.github/scripts/prepare-source.sh" marble-device-support "$PWD/support"
                "$overlay/prepare-source" "$PWD/support" "$dest"
                # Include all three pinned QTEE dependencies for the offline builder.
                tar --sort=name --mtime=@0 --owner=0 --group=0 --numeric-owner \
                    --transform="s,^\.,$package-$upstream," --exclude=./debian \
                    -C "$dest" -cf - . | gzip -n > "$orig"
                exit 0
                ;;
        esac
        ;;
    *) echo "Unsupported source package: $package" >&2; exit 1 ;;
esac

if [[ -d $overlay/debian ]]; then
    mkdir -p "$dest/debian"
    cp -a "$overlay/debian/." "$dest/debian/"
fi
