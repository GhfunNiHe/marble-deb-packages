#!/usr/bin/env bash
# Install the official OBS client for the next Actions step.
set -euo pipefail
sudo apt-get update
sudo apt-get install -y --no-install-recommends openssh-client xmlstarlet \
  python3-venv python3-rpm python3-cryptography python3-ruamel.yaml python3-urllib3
/usr/bin/python3 -m venv --system-site-packages "$RUNNER_TEMP/osc"
"$RUNNER_TEMP/osc/bin/pip" install --no-deps osc==1.28.0
echo "$RUNNER_TEMP/osc/bin" >> "$GITHUB_PATH"
