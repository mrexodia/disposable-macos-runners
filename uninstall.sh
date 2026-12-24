#!/bin/bash
# Stop the runners and remove their services. Images, logs and the account are kept.
set -euo pipefail
[ "$(id -u)" = 0 ] || { echo "error: run with sudo" >&2; exit 1; }
CI_USER=${1:-ci}

for n in 1 2; do
  label=local.studio-ci.slot$n
  if launchctl print "system/$label" >/dev/null 2>&1; then
    launchctl bootout "system/$label" 2>/dev/null || true
    while launchctl print "system/$label" >/dev/null 2>&1; do sleep 1; done
  fi
  rm -f "/Library/LaunchDaemons/$label.plist"
done

cat <<EOF
The runners are stopped and their registrations removed. Still on this Mac:
  - the account and its images:  sudo sysadminctl -deleteUser $CI_USER
  - Tart:                        brew uninstall tart softnet
  - power settings:              sudo pmset -a sleep 1
Revoke the GitHub token as well.
EOF
