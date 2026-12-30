#!/usr/bin/python3
# SPDX-License-Identifier: BSD-3-Clause
"""Prepare a complete firmware tree before switching the device to it."""

import hashlib
import os
from pathlib import Path
import shutil
import subprocess
import sys
from tempfile import TemporaryDirectory


TOOLS = Path(__file__).resolve().parent
STATE = Path('/var/lib/firmware-xiaomi-marble-installer')
CACHE = Path('/var/cache/firmware-xiaomi-marble-installer')
FW = Path('/usr/lib/firmware/updates')
REGISTRY = Path('/usr/share/qcom/hexagonfs')


def archive(work):
    commit = (TOOLS / 'COMMIT').read_text().strip()
    expected, filename = (TOOLS / 'SHA256SUMS').read_text().split()
    if filename != commit + '.tar.gz':
        sys.exit('Firmware commit and checksum file disagree')
    source = CACHE / filename
    if not source.exists():
        source = work / filename
        url = 'https://codeload.github.com/GhfunNiHe/firmware-xiaomi-marble/tar.gz/' + commit
        print(f'Downloading firmware from {url}', flush=True)
        subprocess.run(['curl', '-q', '-fLsS', '--proto', '=https', '--connect-timeout', '20',
                        '--max-time', '300', '--retry', '2', '-o', source, url], check=True)
    with source.open('rb') as stream:
        if hashlib.file_digest(stream, 'sha256').hexdigest() != expected:
            sys.exit(f'Incorrect SHA256. Put a verified {filename} in {CACHE} and run dpkg --configure -a.')
    return source


def links(tree):
    # The kernel checks updates/ first. Leave linux-firmware and wlan_mac.bin alone.
    current = STATE / 'current'
    result = {REGISTRY: current / 'usr/share/qcom/hexagonfs'}
    root = tree / 'usr/lib/firmware'
    for item in root.rglob('*'):
        if item.is_file() or item.is_symlink():
            result[FW / item.relative_to(root)] = current / item.relative_to(tree)
    return result


def unlink_owned(items):
    for link, target in items.items():
        if link.is_symlink() and link.readlink() == target:
            link.unlink()


def activate(work, current):
    source = archive(work)
    subprocess.run(['tar', '-xf', source, '--strip-components=1', '--no-same-owner'],
                   cwd=work, check=True)
    (work / 'debian').mkdir()
    tree = work / 'payload'
    subprocess.run(['make', '-s', '-j1', '-f', TOOLS / 'firmware.mk', f'TOOLS={TOOLS}',
                    f'DEST={tree}', 'topology', 'check-topology', 'stage'], cwd=work, check=True)

    new = links(tree)
    created = {}
    destination = STATE / ('firmware-' + work.name)
    try:
        for link, target in new.items():
            if link.is_symlink() and link.readlink() == target:
                continue
            link.parent.mkdir(parents=True, exist_ok=True)
            link.symlink_to(target)
            created[link] = target
        switch = work / 'current'
        switch.symlink_to(destination)
        tree.rename(destination)
        switch.replace(current)
    except OSError:
        unlink_owned(created)
        raise
    return new


def update(action):
    current = STATE / 'current'
    previous = {}
    old = None
    if current.is_symlink():
        old = current.readlink()
        if old.parent != STATE or not old.name.startswith('firmware-'):
            sys.exit(f'Unexpected firmware directory: {old}')
        previous = links(old)

    elif current.exists():
        sys.exit(f'Refusing to replace {current}')

    if action == 'configure':
        STATE.mkdir(parents=True, exist_ok=True)
        with TemporaryDirectory(dir=STATE) as tmp:
            new = activate(Path(tmp), current)
        unlink_owned({path: previous[path] for path in previous.keys() - new.keys()})
    elif action == 'remove':
        unlink_owned(previous)
        current.unlink(missing_ok=True)
    else:
        sys.exit('Expected configure or remove')
    if old and old.is_dir():
        shutil.rmtree(old)


if __name__ == '__main__':
    os.umask(0o022)
    try:
        update(sys.argv[1])
    except (OSError, subprocess.CalledProcessError) as error:
        sys.exit(f'Firmware installation failed: {error}. Check {CACHE} and retry dpkg --configure -a.')
