#!/usr/bin/env bash
# Data disks may be unmounted. Boot, BOSS, and the SATADOM may not.
set -euo pipefail
cd "$(dirname "$0")/.."

export DRIVE_PROCESS_SOURCE_ONLY=1
# shellcheck disable=SC1091
source "./Process mix of 512 to 512 and 520 to 520 byte drives.sh"

[[ "$(parent_disk_of /dev/sdab2)" == "sdab" ]]
[[ "$(parent_disk_of /dev/sdab)" == "sdab" ]]

if unmount_data_disk sdab; then
  printf 'the boot disk was accepted for unmount\n' >&2
  exit 1
fi
if unmount_data_disk sdaa; then
  printf 'the SATADOM was accepted for unmount\n' >&2
  exit 1
fi
findmnt -n /boot/efi >/dev/null
findmnt -n / >/dev/null

data=""
for path in /sys/block/sd*; do
  name=$(basename "$path")
  if [[ -z "$(skip_reason "$name")" ]]; then
    data=$name
    break
  fi
done
[[ -n "$data" ]]
unmount_data_disk "$data"
findmnt -n / >/dev/null

printf 'ok\n'
