#!/usr/bin/env bash
# Shared by source selection and the osc uploader. Run from the checkout root.
set -euo pipefail

repositories() {
    jq -r '.targets[] | [.repository, .project,
        (if .project | startswith("Ubuntu:") then "update universe-update standard universe"
         elif .project == "Debian:13" then "security update standard"
         else "standard" end)] | join(" ")' .obs/targets.json
}

sources() {
    printf '%s\n' callaudiod firmware-xiaomi-marble hexagonrpc iio-sensor-proxy-ssc \
        libfprint libmbim libqmi libssc libva-v4l2-iris linux-xiaomi-marble \
        marble-device-support marble-fpc-sensor modemmanager pipewire-plugin-libcamera \
        swclock-offset wireplumber
    jq -r 'keys[] | "libcamera-" + .' libcamera/sources.json
}

package_repositories() {
    local binary=
    case $1 in
        libcamera-*) binary=libcamera${1#libcamera-} ;;
        libmbim) binary=libmbim-glib4 ;;
        wireplumber) binary=wireplumber ;;
        pipewire-plugin-libcamera) binary=libspa-0.2-libcamera ;;
    esac
    jq -er --arg binary "$binary" '.targets[] |
        select($binary == "" or (.packages | index($binary))) | .repository' .obs/targets.json
}

select_sources() {
    local name path
    if [[ -n ${SOURCES:-} ]]; then
        local -a requested
        read -ra requested <<< "${SOURCES//,/ }"
        if (( ${#requested[@]} == 0 )); then
            echo 'Specify at least one source name or leave the field empty for all packages.' >&2
            return 1
        fi
        for name in "${requested[@]}"; do
            if [[ $name == libcamera ]]; then
                sources | grep '^libcamera-'
            elif sources | grep -Fx -- "$name"; then
                continue
            else
                echo "Unknown OBS source: $name. Run 'bash .obs/plan.sh' for the list." >&2
                return 1
            fi
        done
    elif [[ -z ${BEFORE:-} || $BEFORE =~ ^0+$ ]]; then
        sources
    elif ! git cat-file -e "$BEFORE^{commit}" 2>/dev/null; then
        # The displaced tip of a force push may not exist in a fresh checkout.
        echo 'Previous commit unavailable; checking all OBS sources.' >&2
        sources
    else
        git diff --no-renames --name-only "$BEFORE" HEAD | while read -r path; do
            case $path in
                *.md) ;;
                .obs/targets.json|.obs/prepare.sh) sources ;;
                .obs/*|.github/workflows/build-obs.yml) ;;
                .github/scripts/prepare-source.sh) sources | grep -vx linux-xiaomi-marble ;;
                libcamera/*) sources | grep '^libcamera-' ;;
                */*) sources | grep -Fx -- "${path%%/*}" || : ;;
            esac
        done
    fi
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    jq -e '.packages as $common | .targets | to_entries[] |
        ($common + .value.packages) as $pkgs |
        ($pkgs | map(select(startswith("libcamera0.")))) as $abi |
        if ($abi | length) != 1 then error("\(.key): select exactly one libcamera ABI")
        elif (($pkgs | index("libspa-0.2-libcamera")) != null) != ($abi == ["libcamera0.8"])
        then error("\(.key): the custom PipeWire plugin requires libcamera 0.8")
        else true end' .obs/targets.json >/dev/null
    select_sources | sort -u | jq -Rsc 'split("\n") | map(select(length > 0))'
fi
