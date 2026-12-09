#!/usr/bin/env bash
set -euo pipefail

sudo install -d /usr/local/bin
sudo tee /usr/local/bin/kitchen-gallery-fixture >/dev/null <<'FIXTURE'
#!/bin/sh
printf '%s\n' kitchen-gallery-provisioned
FIXTURE
sudo chmod 755 /usr/local/bin/kitchen-gallery-fixture
