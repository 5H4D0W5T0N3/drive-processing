#!/usr/bin/env bash
# The format script must see disks behind a MegaRAID, skip the motherboard
# SATADOM, and leave OneDrive's running monitor alone.
set -euo pipefail
cd "$(dirname "$0")/.."

root=$(mktemp -d)
trap 'rm -rf "$root"' EXIT

mkdir -p \
  "$root/devices/pci/host0/target/disk" \
  "$root/devices/pci/host13/target/disk" \
  "$root/devices/pci/host13/target/removable" \
  "$root/class/scsi_host/host0" \
  "$root/class/scsi_host/host13" \
  "$root/block/sda" \
  "$root/block/sdd" \
  "$root/block/sde"
printf 'ahci\n' > "$root/class/scsi_host/host0/proc_name"
printf 'megaraid_sas\n' > "$root/class/scsi_host/host13/proc_name"
: > "$root/class/scsi_host/host0/scan"
: > "$root/class/scsi_host/host13/scan"
ln -s "$root/devices/pci/host0/target/disk" "$root/block/sda/device"
ln -s "$root/devices/pci/host13/target/disk" "$root/block/sdd/device"
ln -s "$root/devices/pci/host13/target/removable" "$root/block/sde/device"
printf '0\n' > "$root/block/sda/removable"
printf '0\n' > "$root/block/sdd/removable"
printf '1\n' > "$root/block/sde/removable"

export SYS_ROOT=$root
export DRIVE_PROCESS_SOURCE_ONLY=1
# shellcheck disable=SC1091
source "./Process mix of 512 to 512 and 520 to 520 byte drives.sh"

[[ "$(disk_host_proc sda)" == "ahci" ]]
[[ "$(disk_host_proc sdd)" == "megaraid_sas" ]]
if disk_counts_as_data sda; then
  printf 'SATADOM on ahci was counted as a data drive\n' >&2
  exit 1
fi
if ! disk_counts_as_data sdd; then
  printf 'MegaRAID disk with no SAS transport was not counted\n' >&2
  exit 1
fi
if disk_counts_as_data sde; then
  printf 'removable disk was counted as a data drive\n' >&2
  exit 1
fi
[[ "$(count_visible_data_drives)" == "1" ]]
[[ "$(list_data_hba_hosts)" == "host13" ]]

rescan_data_hosts
[[ ! -s "$root/class/scsi_host/host0/scan" ]]
[[ "$(tr -d '[:space:]' < "$root/class/scsi_host/host13/scan")" == "---" ]]

events=$(cat <<'EOF'
megaraid_sas: phy bad for slot 0
megaraid_sas: phy bad for slot 0
megaraid_sas: phy bad for slot 1
megaraid_sas: phy bad for slot 4
megaraid_sas: Unable to access device PD 02(e0x20/s2)
megaraid_sas: Unable to access device PD 03(e0x20/s3)
EOF
)
warn=$(print_controller_warning 1 "$events")
[[ "$warn" == *"bad link on 3 backplane slots"* ]]
[[ "$warn" == *"cannot open 2 drives"* ]]
quiet=$(print_controller_warning 3 "$events")
[[ -z "$quiet" ]]

FAKE_ONEDRIVE_MONITOR=running
if ! onedrive_monitor_running lynxtek; then
  printf 'fake running monitor was not detected\n' >&2
  exit 1
fi
note=$(sync_reports)
[[ "$note" == *"already running"* ]]
FAKE_ONEDRIVE_MONITOR=absent
if onedrive_monitor_running lynxtek; then
  printf 'fake absent monitor was treated as running\n' >&2
  exit 1
fi

printf '\xd7\x00\x10\x08\x74\x70\x6d\xb0\x00\x00\x02\x00' > "$root/sdb.bin"
read -r blocks length < <(parse_mode_sense6 "$root/sdb.bin")
[[ "$blocks" == "1953525168" && "$length" == "512" ]]
[[ "$(label_binary_bytes $((blocks * length)))" == "931.5G" ]]
printf '\xcf\x00\x10\x08\x8b\xba\x0c\xb0\x00\x00\x02\x00' > "$root/sdd.bin"
read -r blocks length < <(parse_mode_sense6 "$root/sdd.bin")
[[ "$blocks" == "2344225968" && "$length" == "512" ]]
[[ "$(label_binary_bytes $((blocks * length)))" == "1.1T" ]]
printf '\xd7\x00\x10\x08\x74\x70\x6d\xb0\x00\x00\x02\x08' > "$root/s520.bin"
read -r blocks length < <(parse_mode_sense6 "$root/s520.bin")
[[ "$blocks" == "1953525168" && "$length" == "520" ]]
[[ "$(label_binary_bytes $((blocks * length)))" == "946.1G" ]]
printf '\xd7\x00\x10\x00\x74\x70\x6d\xb0\x00\x00\x02\x00' > "$root/empty.bin"
if parse_mode_sense6 "$root/empty.bin" >/dev/null 2>&1; then
  printf 'empty block descriptor was accepted\n' >&2
  exit 1
fi
printf '\xd7\x00\x10\x08\x00\x00\x00\x64\x00\x00\x02\x00' > "$root/tiny.bin"
if parse_mode_sense6 "$root/tiny.bin" >/dev/null 2>&1; then
  printf 'tiny geometry was accepted\n' >&2
  exit 1
fi

printf 'ok\n'
