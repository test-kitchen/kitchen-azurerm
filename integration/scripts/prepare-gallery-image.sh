#!/usr/bin/env bash
set -euo pipefail

# This account and its home belong to the disposable integration build.
userdel --remove "${KITCHEN_EXPORT_BUILD_USER:?}"
waagent -deprovision -force
cloud-init clean --logs --machine-id --seed
rm -f /etc/ssh/ssh_host_*
