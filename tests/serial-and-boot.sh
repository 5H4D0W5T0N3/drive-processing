#!/usr/bin/env bash
# A drive with no VPD serial still has the lsblk serial, and a bay drive with
# an unmounted EFI partition is not the boot disk.
set -euo pipefail
cd "$(dirname "$0")/.."

export DRIVE_PROCESS_SOURCE_ONLY=1
# shellcheck disable=SC1091
source "./Process mix of 512 to 512 and 520 to 520 byte drives.sh"

if [[ -b /dev/sdq ]]; then
  serial=$(read_serial sdq)
  lsblk_serial=$(lsblk -dn -o SERIAL /dev/sdq | awk 'NF {print $1; exit}')
  if [[ -n "$lsblk_serial" ]]; then
    [[ -n "$serial" ]]
    [[ "$lsblk_serial" == "$serial" ]]
  fi
fi

collect_boot_disks
[[ -n "${ROOT_DISKS[sdab]:-}" ]]
if [[ -b /dev/sdc && -z "$(findmnt -n -S /dev/sdc2 || true)" ]]; then
  if [[ -n "${ROOT_DISKS[sdc]:-}" ]]; then
    printf 'a bay drive with an unmounted EFI partition was treated as the boot disk\n' >&2
    exit 1
  fi
fi

printf 'ok\n'
