#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Prepare a pinned distribution source for an arm64 archive build."""
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import urllib.request

ASSETS = Path(__file__).resolve().parent
PATCH_SOURCE = "https://github.com/dianqk/nixos-android-devices/commit/865fb12ddfb0aaa1496a9c479be7e017df3aac9c"
TUNING_SENSORS = {
    "gc02m1": "marble_ofilm_gc02m1_macro_i",
    "imx355": "marble_ofilm_imx355_ultra_i",
    "ov64b40": "marble_ofilm_ov64b40_wide_i",
    "s5k3p9": "marble_sunny_s5k3p9sp04_front_i",
}


def revision(version):
    if version.startswith("0.8.0-"):
        return "+marble17"
    if version.startswith("0.7."):
        return "+marble14"
    return "+marble8"


def download(url, path, digest):
    if not path.exists():
        with urllib.request.urlopen(url, timeout=60) as response:
            path.write_bytes(response.read())
    if hashlib.sha256(path.read_bytes()).hexdigest() != digest:
        raise RuntimeError(f"SHA-256 mismatch: {path}")


def verify_sensor_metadata(source, upstream):
    if upstream == "0.2.0":
        relative = "src/libcamera/camera_sensor_properties.cpp"
    else:
        relative = "src/libcamera/sensor/camera_sensor_properties.cpp"
    properties = (source / relative).read_text()
    expected_modes = {
        "gc02m1": [],
        "ov64b40": [("Off", 0), ("ColorBars", 1), ("ColorBarsFadeToGray", 2)],
        "s5k3p9": [("Off", 0), ("ColorBars", 1), ("SolidColor", 2),
                    ("ColorBarsFadeToGray", 3), ("Pn9", 4)],
    }
    blocks = {}
    for sensor in (*expected_modes, "imx355"):
        marker = f'{{ "{sensor}", {{'
        start = properties.find(marker)
        if start < 0:
            raise RuntimeError(f"Marble sensor properties are missing for {sensor}")
        following = properties.find('\n\t\t{ "', start + len(marker))
        if following < 0:
            following = properties.find("\n\t};", start)
        blocks[sensor] = properties[start:following]

    for sensor, expected in expected_modes.items():
        marker = ".testPatternModes = {"
        mode_start = blocks[sensor].find(marker)
        if mode_start < 0:
            raise RuntimeError(f"Test-pattern metadata is missing for {sensor}")
        mode_body = blocks[sensor][mode_start + len(marker):]
        if mode_body.lstrip().startswith("}"):
            actual = []
        else:
            mode_end = mode_body.find("\n\t\t\t},")
            if mode_end < 0:
                raise RuntimeError(f"Unterminated test-pattern metadata for {sensor}")
            actual = []
            for line in mode_body[:mode_end].splitlines():
                if "TestPatternMode" not in line:
                    continue
                name, index = line.split("TestPatternMode", 1)[1].split(",", 1)
                actual.append((name.strip(), int(index.strip().rstrip(" } ,"))))
        if actual != expected:
            raise RuntimeError(f"Unexpected test-pattern metadata for {sensor}: {actual}")

    if upstream != "0.2.0":
        for sensor, block in blocks.items():
            marker = ".sensorDelays = {"
            delay_start = block.find(marker)
            if delay_start < 0:
                raise RuntimeError(f"Static control delays are missing for {sensor}")
            delay_end = block.find("\n\t\t\t},", delay_start)
            if delay_end < 0:
                raise RuntimeError(f"Unterminated static control delays for {sensor}")
            delay_block = block[delay_start:delay_end]
            for field in ("exposureDelay", "gainDelay", "vblankDelay", "hblankDelay"):
                values = [line.split("=", 1)[1].strip().rstrip(",")
                          for line in delay_block.splitlines() if f".{field} =" in line]
                if values != ["2"]:
                    raise RuntimeError(f"{sensor} {field} must be two frames")


def estimate_cct(rgb):
    red, green, blue = rgb
    x = -0.14282 * red + 1.54924 * green - 0.95641 * blue
    y = -0.32466 * red + 1.57837 * green - 0.73191 * blue
    z = -0.68202 * red + 0.77073 * green + 0.56332 * blue
    total = x + y + z
    x /= total
    y /= total
    n = (x - 0.3320) / (0.1858 - y)
    return int(449 * n * n * n + 3525 * n * n + 6823.3 * n + 5520.33)


def map_colour_temperature(temperature, anchors):
    for (low, mapped_low), (high, mapped_high) in zip(anchors, anchors[1:]):
        if low <= temperature <= high:
            weight = (temperature - low) / (high - low)
            return int(mapped_low + weight * (mapped_high - mapped_low))
    raise RuntimeError(f"CCM boundary {temperature} K is outside the measured AWB references")


def generate_sensor_tuning(source, upstream):
    if upstream == "0.4.0":
        tuning_dir = source / "src/ipa/simple/data"
        # This IPA uses Lut, predating Adjust and CCM. Preserve its algorithm
        # list while moving the existing IMX355 black level into libcamera.
        tuning = (tuning_dir / "uncalibrated.yaml").read_text()
        marker = "  - BlackLevel:\n"
        if tuning.count(marker) != 1:
            raise RuntimeError("Unexpected simple IPA black-level configuration")
        (tuning_dir / "imx355.yaml").write_text(
            tuning.replace(marker, marker + "      blackLevel: 4096\n", 1))
        return {}

    if upstream.startswith("0.7."):
        tuning_dir = source / "src/ipa/simple/data"
    elif upstream == "0.8.0":
        tuning_dir = source / "src/ipa/softisp/data"
    else:
        return {}

    tuning_data = json.loads((ASSETS / "data/decoded-matrices.json").read_text())
    if set(tuning_data) != set(TUNING_SENSORS):
        raise RuntimeError("The stock CCM source must contain all four Marble sensors")

    source_hashes = {}
    for sensor, module in TUNING_SENSORS.items():
        entry = tuning_data[sensor]
        if entry.get("module") != module:
            raise RuntimeError(f"Unexpected stock module for {sensor}: {entry.get('module')}")
        refs = entry.get("refs", [])
        matrices = entry.get("matrices", [])
        ranges = entry.get("ranges", [])
        if (len(refs) != 5 or len(matrices) != 5 or len(ranges) != 5
                or any(len(matrix) != 9 for matrix in matrices)):
            raise RuntimeError(f"Incomplete stock CCM data for {sensor}")

        # Raw R/G and B/G references are D75, D65, D50, A and Horizon.
        # Match libipa/colours.cpp and the inverse gains in simple/softisp AWB.
        temperatures = [estimate_cct((red, 1.0, blue)) for red, blue in refs]
        if not all(left > right for left, right in zip(temperatures, temperatures[1:])):
            raise RuntimeError(f"Converted AWB references are not monotonic for {sensor}: {temperatures}")
        anchors = sorted(zip((7500, 6500, 5000, 2850, 2300), temperatures))

        # Chromatix blends between current.end and next.start, with constant
        # matrices inside each range. Keep those plateaus in the IPA CT domain.
        # See CamX IQSettingUtils::GetIndexPtTrigger().
        points = []
        for index in range(len(matrices) - 1):
            low, high = ranges[index][1], ranges[index + 1][0]
            if low >= high:
                raise RuntimeError(f"Overlapping CCM trigger ranges for {sensor}")
            points += [
                (map_colour_temperature(low, anchors), matrices[index]),
                (map_colour_temperature(high, anchors), matrices[index + 1]),
            ]
        if not all(left[0] < right[0] for left, right in zip(points, points[1:])):
            raise RuntimeError(f"Converted CCM boundaries are not monotonic for {sensor}")

        lines = [
            "# SPDX-License-Identifier: CC0-1.0",
            "# Selected vendor profile: cc13_ipe_v2, lux index 250, HDR off, DRC 1x.",
            f"# Module: {module}",
            f"# Vendor file SHA-256: {entry['sha']}",
            "# Indoor profile only. CT uses the software ISP grey-world AWB domain.",
            "%YAML 1.1",
            "---",
            "version: 1",
            "algorithms:",
            "  - BlackLevel:",
            "      blackLevel: 4096",
            "  - Awb:",
            "  - Ccm:",
            "      ccms:",
        ]
        for temperature, matrix in points:
            coefficients = ", ".join(format(value, ".8g") for value in matrix)
            lines += [f"        - ct: {temperature}", f"          ccm: [ {coefficients} ]"]
        lines += ["  - Adjust:", "  - Agc:"]
        if sensor == "ov64b40":
            # Ofilm GT9764. The tested module's EEPROM gave 428 at infinity
            # and 726 at macro. Keep far-side travel for gravity and variation.
            lines += ["  - Af:", "      minimum: 360", "      maximum: 720", "      initial: 420"]
        lines += ["...", ""]
        (tuning_dir / f"{sensor}.yaml").write_text("\n".join(lines))
        source_hashes[sensor] = entry["sha"]

    return source_hashes


def prepare(abi, work):
    sources = json.loads((ASSETS / "sources.json").read_text())
    if abi not in sources:
        sys.exit(f"Unknown libcamera ABI {abi!r}; choose one of: {', '.join(sources)}")
    entry = sources[abi]
    if not entry["version"].startswith(abi + "."):
        sys.exit(f"Source version {entry['version']} does not match libcamera ABI {abi}")
    work.mkdir(parents=True, exist_ok=True)
    dsc = work / entry["url"].rsplit("/", 1)[1]
    download(entry["url"], dsc, entry["sha256"])
    checksums = re.search(r"^Checksums-Sha256:\n((?: .+\n)+)", dsc.read_text(), re.M)
    if not checksums:
        raise RuntimeError("Source descriptor has no SHA-256 checksums")
    for line in checksums[1].splitlines():
        digest, _, name = line.split()
        if Path(name).name != name:
            raise RuntimeError(f"Invalid source filename: {name}")
        download(entry["url"].rsplit("/", 1)[0] + "/" + name, work / name, digest)
    source = work / "source"
    subprocess.run(["dpkg-source", "--no-check", "-x", str(dsc), str(source)], check=True)
    upstream = entry["version"].split("-")[0]
    patch_list = ASSETS / "patches" / (upstream + ".series")
    patch_names = ["preserve-distro-controls.patch", *patch_list.read_text().splitlines()]
    patch_names = [name for name in patch_names if name and not name.startswith("#")]
    patch_sources = {}
    for name in patch_names:
        patch = (ASSETS / "patches" / name).read_text()
        header = patch.partition("\n--- ")[0]
        origins = re.findall(r"^Origin: (.+)$", header, re.M)
        authors = re.findall(r"^Author: (.+)$", header, re.M)
        if origins or authors:
            patch_sources[name] = {"authors": authors, "origins": origins}
        subprocess.run(["patch", "--batch", "--forward", "--no-backup-if-mismatch", "--fuzz=0", "-p1"],
                       cwd=source, input=patch, text=True, check=True)
    if upstream.startswith(("0.7.", "0.8.")):
        # libcamera 0.8 renamed the software IPA and replaced YamlObject.
        af = (ASSETS / "af.cpp").read_text()
        ipa = "softisp"
        if upstream.startswith("0.7."):
            ipa = "simple"
            af = af.replace("ipa::softisp", "ipa::soft").replace("ValueNode", "YamlObject")
        (source / "src/ipa" / ipa / "algorithms/af.cpp").write_text(af)
        patch_sources["af.cpp"] = {"sha256": hashlib.sha256(af.encode()).hexdigest()}
    tuning_hashes = generate_sensor_tuning(source, upstream)
    verify_sensor_metadata(source, upstream)

    # Keep the C/C++ runtime and development headers used by the PipeWire plugin.
    control = source / "debian/control"
    paragraphs = control.read_text().split("\n\n")
    paragraphs = [p for p in paragraphs if not re.search(
        r"^Package: (python3-libcamera|libcamera-qcam|libcamera-doc)$", p, re.M)]
    header = re.sub(r"^Build-Depends-Indep:.*(?:\n .*)*", "", paragraphs[0], flags=re.M)
    deps = re.search(r"^Build-Depends: (.*(?:\n .*)*)", header, re.M)
    keep = [dep.strip() for dep in deps[1].split(",") if dep.strip() and not re.search(
        r"<!nodoc>|<!pkg\.libcamera\.|^(dh-sequence-python3|libpisp-dev|libtensorflow-lite-dev|liblttng-ust-dev)\b",
        dep.strip())]
    if upstream.startswith(("0.4.", "0.7.")):
        # Only the virtual pipeline needs the newer Ubuntu libyuv. Keep the
        # vimc pipeline and tests, and keep all public control definitions.
        meson = source / "meson.build"
        text = meson.read_text()
        condition = "if 'test' in archs and pipeline not in pipelines"
        if text.count(condition) != 1:
            raise RuntimeError("Unexpected test pipeline selection")
        meson.write_text(text.replace(condition, condition + " and pipeline != 'virtual'"))
        keep = [dep for dep in keep if not dep.startswith("libyuv-dev")]
    keep.extend(["libegl-dev", "libgles-dev", "libssl-dev"])
    paragraphs[0] = (header[:deps.start(1)] + ",\n               ".join(keep)
                     + header[deps.end(1):].replace("\n\n", "\n")).rstrip()
    if (source / "src/ipa/simple/data/imx355.yaml").is_file():
        # Older device-support packages owned the black-level-only IMX355 file.
        for index, paragraph in enumerate(paragraphs):
            if not paragraph.startswith("Package: libcamera-ipa\n"):
                continue
            relation = "marble-device-support (<< 1.0.0-42)"
            if re.search(r"^Replaces:", paragraph, re.M):
                paragraph = re.sub(r"^Replaces: (.*)$",
                                   r"Replaces: \1, " + relation, paragraph, flags=re.M)
            else:
                paragraph = paragraph.replace("Description:", "Replaces: " + relation + "\nDescription:", 1)
            paragraphs[index] = paragraph
    control.write_text(re.sub(r"^Architecture: (?:linux-)?any$", "Architecture: arm64",
                              "\n\n".join(paragraphs).rstrip() + "\n", flags=re.M))

    options = (source / "meson_options.txt").read_text()
    flags = ["--libexecdir=libexec/aarch64-linux-gnu", "-Dpipelines=simple,uvcvideo,vimc",
             "-Dgstreamer=enabled", "-Dcam=enabled", "-Dpycamera=disabled",
             "-Dqcam=disabled", "-Ddocumentation=disabled", "-Dtest=true",
             "-Dv4l2=true", "-Dtracing=disabled", "-Dandroid=disabled"]
    for feature in ("libunwind", "libdw", "cam-output-kms", "cam-output-sdl2", "cam-jpeg", "apps-output-dng"):
        if "option('" + feature + "'" in options:
            flags.append("-D" + feature + "=disabled")
    if upstream == "0.2.0":
        flags.append("-Dipas=vimc")
    elif upstream == "0.8.0":
        flags += ["-Dipas=softisp,vimc", "-Dsoftisp-gpu=enabled"]
    else:
        flags.append("-Dipas=simple,vimc")

    rules = source / "debian/rules"
    text = rules.read_text()
    start = text.index("override_dh_auto_configure:")
    end = text.index("# Only make the tests fail", start)
    configure = "override_dh_auto_configure:\n\tdh_auto_configure -- " + " ".join(flags) + "\n\n"
    text = text[:start] + configure + text[end:]
    text = re.sub(r"^ifeq .*nodoc.*\n\tmv .*libcamera-doc\nendif\n", "", text, flags=re.M)
    rules.write_text(text)
    for name in ("libcamera-ipa.install", "libcamera-v4l2.install"):
        install = source / "debian" / name
        install.write_text(install.read_text().replace("usr/lib/*/libcamera/*_ipa_proxy",
                                                    "usr/libexec/*/libcamera/*_ipa_proxy")
                           .replace("usr/lib/*/libcamera/v4l2-compat.so",
                                    "usr/libexec/*/libcamera/v4l2-compat.so"))
    not_installed = source / "debian/not-installed"
    with not_installed.open("a") as stream:
        stream.write("\nusr/share/doc/libcamera-*\nusr/share/man/man1/qcam.1\n")
    version = entry["version"] + revision(entry["version"])
    changelog = source / "debian/changelog"
    tuning_change = ("  * Install static CCMs derived from the stock vendor sensor profiles.\n"
                     if tuning_hashes else "")
    if upstream == "0.4.0":
        tuning_change = "  * Move IMX355 black-level tuning into libcamera-ipa.\n"
    isp_changes = ("  * Release EGL resources and DMA buffers when the camera stops.\n"
                   "  * Fix coarse analogue gain steps and unity gain in the software ISP.\n"
                   if upstream.startswith("0.7.") else "")
    date = ("Mon, 28 Dec 2026 00:00:00 +0800" if upstream == "0.8.0" else
            "Tue, 29 Dec 2026 00:00:00 +0800")
    if upstream == "0.4.0":
        isp_changes += "  * Fix a race applying CPU affinity during thread startup.\n"
        isp_changes += "  * Keep single CAMSS RAW streams in the capture format.\n"
        isp_changes += ("  * Advance coarse analogue gain steps in the software ISP.\n"
                        "  * Drain the software ISP before cancelling pending requests.\n")
    if upstream.startswith(("0.7.", "0.8.")):
        isp_changes += ("  * Cover near subjects with the OV64B40 focus scan, verify the best\n"
                        "    position and suppress lens motion in dark frames.\n"
                        "  * Centre EGL statistics on the sensor for scaled previews.\n"
                        "  * Sample up to 64 Bayer row pairs across the EGL metering window\n"
                        "    to reduce stalls during high-resolution preview.\n"
                        "  * Stop accepting frames before shutting down the isolated IPA.\n")
    if upstream == "0.2.0":
        isp_changes += ("  * Apply fixed frame durations at CAMSS sensor startup and restore\n"
                        "    the default on stop.\n")
    else:
        isp_changes += ("  * Apply fixed frame durations at sensor startup for RAW capture and\n"
                        "    software ISP streams. Restore the sensor default on stop.\n"
                        "  * Refresh auto-exposure limits when selecting a frame interval.\n")
    isp_changes += "  * Preserve active CAMSS links and sensor modes during enumeration.\n"
    if upstream.startswith(("0.7.", "0.8.")):
        isp_changes += "  * Reuse RAW buffer mappings for EGL statistics until stream stop.\n"
        isp_changes += "  * Request the software ISP stride for internal multi-planar capture.\n"
    changelog.write_text(
        f"libcamera ({version}) unstable; urgency=medium\n\n"
        + isp_changes +
        "  * Set measured GC02M1 black level and correct S5K3P9 test patterns.\n"
        + tuning_change + "\n" +
        f" -- Marble Linux contributors <noreply@marble.local>  {date}\n\n"
        + changelog.read_text())
    provenance = source / "debian/marble-source.json"
    provenance.write_text(json.dumps({
        "abi": abi,
        **entry,
        "revision": revision(entry["version"]),
        "patch_source": PATCH_SOURCE,
        "patches": patch_names,
        "patch_sources": patch_sources,
        **({
            "tuning_source": "cc13_ipe_v2, lux index 250, HDR disabled, DRC 1x",
            "tuning_source_sha256": tuning_hashes,
            "tuning_ct_mapping": ("Chromatix trigger boundaries mapped using five stock "
                                  "AWB references and libipa estimateCCT"),
        } if tuning_hashes else {}),
    }, indent=2) + "\n")
    with (source / "debian/libcamera-ipa.install").open("a") as stream:
        stream.write("\ndebian/marble-source.json usr/share/doc/libcamera-ipa/\n")
    # Record the applied patches and generated tuning in the distro's quilt
    # series so a fresh dpkg-source extraction reproduces the same source.
    subprocess.run(["dpkg-source", "--commit", ".", "marble-camera.patch"], cwd=source,
                   env={**os.environ, "VISUAL": "true", "EDITOR": "true"}, check=True)
    patch_file = source / "debian/patches/marble-camera.patch"
    patch = patch_file.read_text()
    start = patch.index(f"--- libcamera-{upstream}.orig/")
    patch_file.write_text(
        "Description: Adapt CAMSS capture and sensor tuning for Xiaomi Marble\n"
        " See debian/marble-source.json for the component patches and sources.\n"
        "Origin: vendor, https://github.com/GhfunNiHe/marble-deb-packages/tree/main/libcamera\n"
        "Forwarded: not-needed\n\n" + patch[start:])
    print(f"Prepared libcamera ABI {abi}: {version} (upstream {upstream})")


if __name__ == "__main__":
    if len(sys.argv) != 3:
        sys.exit(f"Usage: {sys.argv[0]} ABI WORK")
    prepare(sys.argv[1], Path(sys.argv[2]).resolve())
