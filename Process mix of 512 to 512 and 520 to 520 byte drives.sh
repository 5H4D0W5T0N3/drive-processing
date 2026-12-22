#!/usr/bin/env bash
# Save a Hard Disk Sentinel report for each data drive, one at a time, then
# format those drives in parallel.
#   default: 512-byte drives stay 512, 520-byte drives stay 520
#   --to-520: every data drive is formatted to 520. A 512 becomes 520. A 520 is formatted again at 520.
#   --to-512: every data drive is formatted to 512. A 520 becomes 512. A 512 is formatted again at 512.
# The BOSS card (PCI 1b4b:9230), the disk Linux booted from, and every disk in
# that operating-system RAID are never opened. Other disks on the same
# controller are data drives and are still processed.
# A double-click from the file manager is not root and may have no terminal.
# The status table is about 200 columns and, with a line between drives, about
# 58 rows for 26 drives. Pick the largest DejaVu Sans Mono size that fits both
# on this screen, then open the window maximized.
terminal_font() {
  python3 - <<'PY'
import re, subprocess
text = subprocess.check_output(["xrandr"], text=True, errors="replace")
match = re.search(r"current\s+(\d+)\s+x\s+(\d+)", text)
width, height = (int(match.group(1)), int(match.group(2))) if match else (1280, 1024)
# Measured xfce4-terminal cells for DejaVu Sans Mono, including its padding.
cells = {
    6: (5.18, 13.38),
    7: (6.18, 15.38),
    8: (6.18, 16.38),
    9: (7.18, 17.70),
    10: (8.18, 19.70),
    11: (9.18, 21.70),
    12: (10.18, 23.70),
    14: (12.18, 27.70),
    16: (14.18, 31.70),
}
usable_w = width - 16
usable_h = height - 40
need_cols = 200
need_rows = 58
chosen = 6
for pt in sorted(cells):
    cell_w, cell_h = cells[pt]
    if cell_w * need_cols <= usable_w and cell_h * need_rows <= usable_h:
        chosen = pt
print(f"DejaVu Sans Mono {chosen}")
PY
}

launch_terminal() {
  local font cmd arg
  font=$(terminal_font)
  cmd=$(printf 'sudo -- %q' "$0")
  for arg in "$@"; do
    cmd+=$(printf ' %q' "$arg")
  done
  # Keep the window open after the script ends so the table can be scrolled.
  cmd="$cmd; printf '\\n'; exec bash -l"
  if command -v xfce4-terminal >/dev/null 2>&1; then
    exec xfce4-terminal --maximize --hide-menubar \
      --font="$font" --title="Drive processing" -e "bash -lc $(printf '%q' "$cmd")"
  fi
  exec x-terminal-emulator -e "bash -lc $(printf '%q' "$cmd")"
}

if [[ "${DRIVE_PROCESS_SOURCE_ONLY:-}" != 1 && "${EUID}" -ne 0 ]]; then
  if [[ -t 1 ]]; then
    exec sudo -- "$0" "$@"
  else
    launch_terminal "$@"
  fi
fi
if [[ "${DRIVE_PROCESS_SOURCE_ONLY:-}" != 1 ]]; then
  set -euo pipefail
  export LC_ALL=C
  cd /
fi
: "${SYS_ROOT:=/sys}"

HDS_BIN="/home/lynxtek/Desktop/drive-processing/HDSentinel"
REP_DIR="/home/lynxtek/Desktop/drive-reports"
LOG_DIR="/home/lynxtek/Desktop/drive-processing/logs"
BOSS_ID="1b4b:9230"
ESP_GUID="c12a7328-f81f-11d2-ba4b-00a0c93ec93b"
BIOS_BOOT_GUID="21686148-6449-6e6f-744e-656564454649"
LOCK_FILE="/run/lock/process-drives.lock"

DRY_RUN=0
MODE="keep"
META=""
RUN_LOG=""
STATUS_LINES=0
TABLE_ON=0
declare -a SELECTED=()
declare -a WORKER_PIDS=()
declare -a EXCLUDED_DEVS=()
declare -A ROOT_DISKS=()
declare -A SEEN_OS=()
NODEVS=""

usage() {
  printf 'Usage: sudo %s [--to-520 | --to-512] [--dry-run]\n' "$0" >&2
  printf '  default    report, then format 512-byte drives at 512 and 520-byte drives at 520\n' >&2
  printf '  --to-520   report, then reformat every 512-byte data drive to 520-byte sectors\n' >&2
  printf '  --to-512   report, then reformat every 520-byte data drive to 512-byte sectors\n' >&2
  printf '  --dry-run  write the reports, then dry-run sanitize if supported and sg_format --dry-run --format\n' >&2
}

require_root() {
  if [[ "${EUID}" -ne 0 ]]; then
    printf 'This script must run as root so Hard Disk Sentinel and sg_format can see the disks.\n' >&2
    printf 'Run: sudo %s%s\n' "$0" "$([[ "$DRY_RUN" -eq 1 ]] && printf ' --dry-run' || true)" >&2
    exit 1
  fi
}

say() {
  if [[ -n "${RUN_LOG:-}" ]]; then
    printf '%s\n' "$*" >> "$RUN_LOG"
  fi
  if [[ "${TABLE_ON:-0}" -eq 1 ]]; then
    return 0
  fi
  printf '%s\n' "$*"
  STATUS_LINES=0
}

announce() {
  if [[ -n "${RUN_LOG:-}" ]]; then
    printf '%s\n' "$*" >> "$RUN_LOG"
  fi
  printf '%s\n' "$*"
}

gap() {
  printf '\n\n\n'
  if [[ -n "${RUN_LOG:-}" ]]; then
    printf '\n\n\n' >> "$RUN_LOG"
  fi
}

hold_window() {
  if [[ -t 0 && -t 1 ]]; then
    printf '\nPress Enter to return to the command line.\n'
    read -r _
  fi
}

desktop_user() {
  local name=""
  if [[ -n "${SUDO_USER:-}" && "${SUDO_USER}" != "root" ]]; then
    name=$SUDO_USER
  elif [[ -n "${PKEXEC_UID:-}" ]]; then
    name=$(id -nu "${PKEXEC_UID}" 2>/dev/null || true)
  fi
  printf '%s' "$name"
}

publish() {
  local p owner
  owner=$(desktop_user)
  for p in "$@"; do
    [[ -e "$p" ]] || continue
    chmod a+rX "$p" || true
    if [[ -n "$owner" && "$owner" != "root" ]]; then
      chown "${owner}:" "$p" || true
    fi
  done
}

field() {
  local key=$1 line=$2
  if [[ "$line" =~ (^|[[:space:]])${key}=\"([^\"]*)\" ]]; then
    printf '%s' "${BASH_REMATCH[2]}"
  fi
}

read_serial() {
  local name=$1
  local f="/sys/block/${name}/device/vpd_pg80"
  local len="" ser=""
  if [[ -r "$f" ]]; then
    len=$(od -An -tu1 -N4 "$f" | awk '{print $4}')
    if [[ "$len" =~ ^[0-9]+$ && "$len" -gt 0 && "$len" -le 64 ]]; then
      ser=$(dd if="$f" bs=1 skip=4 count="$len" 2>/dev/null | tr -cd 'A-Za-z0-9._-' || true)
    else
      ser=$(tr -cd 'A-Za-z0-9._-' < "$f" || true)
    fi
  fi
  # Some drives have no VPD page 80. lsblk still has the serial Linux read.
  if [[ -z "$ser" ]]; then
    ser=$(lsblk -dn -o SERIAL "/dev/${name}" 2>/dev/null | awk 'NF {print $1; exit}')
    ser=$(printf '%s' "$ser" | tr -cd 'A-Za-z0-9._-')
  fi
  printf '%s' "$ser"
}

read_text_attr() {
  local f=$1
  [[ -r "$f" ]] || return 0
  tr -s '[:space:]' ' ' < "$f" | sed 's/^ //;s/ $//'
}

display_model() {
  local name=$1 vendor model
  vendor=$(read_text_attr "/sys/block/${name}/device/vendor")
  model=$(read_text_attr "/sys/block/${name}/device/model")
  if [[ -n "$vendor" && "$vendor" != "ATA" && "$model" != "$vendor"* ]]; then
    printf '%s %s' "$vendor" "$model"
  else
    printf '%s' "$model"
  fi
}

read_controller() {
  local name=$1
  local p cls vendor device bdf
  p=$(readlink -f "/sys/block/${name}/device") || return 1
  while [[ "$p" != "/" ]]; do
    if [[ -f "$p/vendor" && -f "$p/device" && -f "$p/class" ]]; then
      cls=$(tr -d '[:space:]' < "$p/class")
      if [[ "$cls" != 0x0604* ]]; then
        vendor=$(tr -d '[:space:]' < "$p/vendor")
        device=$(tr -d '[:space:]' < "$p/device")
        vendor=${vendor#0x}
        device=${device#0x}
        bdf=$(basename "$p")
        printf '%s:%s %s\n' "$vendor" "$device" "$bdf"
        return 0
      fi
    fi
    p=$(dirname "$p")
  done
  return 1
}

# Follow a mounted device down to the physical disk. A partition, LVM volume,
# or RAID device contributes its member disks. An empty slaves directory means
# the device itself is the disk.
add_os_device() {
  local dev="$1" base slave slave_name pk found
  [[ -n "$dev" ]] || return 0
  dev=${dev#/dev/}
  if [[ "$dev" == */* ]]; then
    base=$(basename "$(readlink -f "/dev/${dev}" 2>/dev/null || printf '/dev/%s' "$dev")")
  else
    base=$dev
  fi
  [[ -n "$base" ]] || return 0
  [[ -n "${SEEN_OS[$base]:-}" ]] && return 0
  SEEN_OS["$base"]=1

  if [[ -d "/sys/block/${base}/slaves" ]]; then
    found=0
    for slave in "/sys/block/${base}/slaves"/*; do
      slave_name=$(basename "$slave")
      [[ "$slave_name" == "*" ]] && break
      [[ -e "$slave" ]] || continue
      found=1
      add_os_device "$slave_name"
    done
    if [[ "$found" -eq 1 ]]; then
      return 0
    fi
  fi

  if [[ -d "/sys/block/${base}" ]]; then
    case "$base" in
      sd*|nvme*|vd*|hd*|mmcblk*) ROOT_DISKS["$base"]=1 ;;
    esac
    return 0
  fi

  if [[ -e "/sys/class/block/${base}" ]]; then
    pk=$(lsblk -no PKNAME "/dev/${base}" 2>/dev/null | awk 'NF {print; exit}' || true)
    if [[ -n "$pk" && "$pk" != "$base" ]]; then
      add_os_device "$pk"
    fi
  fi
}

collect_boot_disks() {
  local line name pk type mnt ptype pflags system target src seen
  for seen in "${!SEEN_OS[@]}"; do
    unset "SEEN_OS[$seen]"
  done
  while IFS= read -r line; do
    name=$(field NAME "$line")
    pk=$(field PKNAME "$line")
    type=$(field TYPE "$line")
    mnt=$(field MOUNTPOINT "$line")
    ptype=${line:+$(field PARTTYPE "$line")}
    pflags=$(field PARTFLAGS "$line")
    ptype=${ptype,,}
    pflags=${pflags,,}
    system=0
    case "$mnt" in
      /|/boot|/boot/*|/usr|/usr/*|/var|/var/*|'[SWAP]') system=1 ;;
    esac
    # An unmounted EFI partition on a bay drive is leftover data, not the
    # operating system. The system disk is the one mounted at /, /boot, or swap.
    if [[ "$system" -eq 1 ]]; then
      case "$type" in
        disk|raid|lvm|crypt|mpath) add_os_device "$name" ;;
        *)
          if [[ -n "$pk" ]]; then
            add_os_device "$pk"
          else
            add_os_device "$name"
          fi
          ;;
      esac
    fi
  done < <(lsblk -P -o NAME,PKNAME,TYPE,MOUNTPOINT,PARTTYPE,PARTFLAGS)

  for target in / /boot /boot/efi; do
    src=$(findmnt -no SOURCE "$target" 2>/dev/null || true)
    [[ -z "$src" || "$src" != /dev/* ]] && continue
    add_os_device "$src"
  done

  while IFS= read -r src; do
    [[ -z "$src" || "$src" != /dev/* ]] && continue
    add_os_device "$src"
  done < <(findmnt -nro SOURCE -t swap 2>/dev/null || true)
}

# The whole disk that owns a partition, LVM volume, or RAID member.
parent_disk_of() {
  local dev=$1 pk
  dev=${dev#/dev/}
  [[ -n "$dev" ]] || return 1
  dev=$(basename "$(readlink -f "/dev/${dev}" 2>/dev/null || printf '/dev/%s' "$dev")")
  while true; do
    pk=$(lsblk -ndo PKNAME "/dev/${dev}" 2>/dev/null | awk 'NF {print; exit}')
    [[ -n "$pk" && "$pk" != "$dev" ]] || break
    dev=$pk
  done
  printf '%s' "$dev"
}

# Unmount filesystems and swap that sit on one data disk. Boot, OS, and the
# RAID that holds the system are refused. A software RAID or LVM holder is
# left alone, and the caller stops before formatting that disk.
unmount_data_disk() {
  local name=$1 target src disk holder
  if [[ -n "$(skip_reason "$name")" || -n "${ROOT_DISKS[$name]:-}" ]]; then
    printf 'refusing to unmount /dev/%s\n' "$name" >&2
    return 1
  fi
  while IFS= read -r src; do
    [[ "$src" == /dev/* ]] || continue
    disk=$(parent_disk_of "$src" || true)
    [[ "$disk" == "$name" ]] || continue
    swapoff "$src" || return 1
  done < <(awk 'NR > 1 {print $1}' /proc/swaps)
  while IFS=$'\t' read -r target src; do
    [[ "$src" == /dev/* && -n "$target" ]] || continue
    disk=$(parent_disk_of "$src" || true)
    [[ "$disk" == "$name" ]] || continue
    umount "$target" || return 1
  done < <(python3 -c '
import json, subprocess
raw = subprocess.check_output(["findmnt", "-J", "-o", "TARGET,SOURCE"], text=True)
def walk(nodes):
    for node in nodes:
        yield node.get("target", ""), node.get("source", "")
        yield from walk(node.get("children") or [])
for target, source in walk(json.loads(raw).get("filesystems") or []):
    print(f"{target}\t{source}")
')
  shopt -s nullglob
  for holder in /sys/block/"$name"/holders/* /sys/block/"$name"/"$name"*/holders/*; do
    if [[ -e "$holder" ]]; then
      shopt -u nullglob
      printf '/dev/%s is still held by %s\n' "$name" "$(basename "$holder")" >&2
      return 1
    fi
  done
  shopt -u nullglob
  return 0
}

unmount_selected_disks() {
  local name
  for name in "$@"; do
    if ! unmount_data_disk "$name"; then
      say "SKIP /dev/${name}: could not unmount. Other drives continue."
    fi
  done
  return 0
}

# Motherboard SATADOM and USB sticks use AHCI or USB. Backplane drives on a
# MegaRAID do not show up as TRAN=sas, so the host driver is what counts.
disk_host_proc() {
  local name=$1 devpath host
  devpath=$(readlink -f "${SYS_ROOT}/block/${name}/device" 2>/dev/null || true)
  [[ -n "$devpath" ]] || return 0
  if [[ "$devpath" =~ /host([0-9]+)/ ]]; then
    host=${BASH_REMATCH[1]}
    if [[ -r "${SYS_ROOT}/class/scsi_host/host${host}/proc_name" ]]; then
      tr -d '[:space:]' < "${SYS_ROOT}/class/scsi_host/host${host}/proc_name"
    fi
  fi
}

onboard_or_usb_proc() {
  case "$1" in
    ahci|ata_piix|sata_sil|sata_nv|sata_via|usb-storage|uas|ums*|umass) return 0 ;;
    *) return 1 ;;
  esac
}

is_data_hba_proc() {
  case "$1" in
    megaraid_sas|mpt3sas|mpt2sas|mptsas|mpi3mr|smartpqi|hpsa|aacraid|pm80xx|isci) return 0 ;;
    *) return 1 ;;
  esac
}

list_data_hba_hosts() {
  local path proc
  shopt -s nullglob
  for path in "${SYS_ROOT}"/class/scsi_host/host*; do
    [[ -r "$path/proc_name" ]] || continue
    proc=$(tr -d '[:space:]' < "$path/proc_name")
    if is_data_hba_proc "$proc"; then
      basename "$path"
    fi
  done
  shopt -u nullglob
}

rescan_data_hosts() {
  local host scan
  while IFS= read -r host; do
    [[ -n "$host" ]] || continue
    scan="${SYS_ROOT}/class/scsi_host/${host}/scan"
    if [[ -w "$scan" ]]; then
      echo "- - -" > "$scan" || true
    fi
  done < <(list_data_hba_hosts)
}

disk_counts_as_data() {
  local name=$1 rem proc
  rem=$(tr -d '[:space:]' < "${SYS_ROOT}/block/${name}/removable" 2>/dev/null || printf '1')
  [[ "$rem" == "1" ]] && return 1
  proc=$(disk_host_proc "$name")
  [[ -n "$proc" ]] || return 1
  onboard_or_usb_proc "$proc" && return 1
  return 0
}

# Front bays are 0-23. Rear flex bays are 24 and 25. A bay with no disk is
# named so a drive Linux never attached is not silently left off the table.
print_missing_bays() {
  local path name bay
  local -A seen=()
  shopt -s nullglob
  for path in /sys/block/sd*; do
    name=$(basename "$path")
    disk_counts_as_data "$name" || continue
    bay=$(drive_bay "$name")
    [[ "$bay" =~ ^[0-9]+$ ]] && seen[$bay]=1
  done
  shopt -u nullglob
  local missing="" bay_n
  for bay_n in $(seq 0 25); do
    [[ -n "${seen[$bay_n]:-}" ]] || missing+="${bay_n} "
  done
  [[ -n "$missing" ]] || return 0
  say "No disk is visible in bay ${missing% }."
}

count_visible_data_drives() {
  local path name n=0
  shopt -s nullglob
  for path in "${SYS_ROOT}"/block/sd*; do
    name=$(basename "$path")
    if disk_counts_as_data "$name"; then
      n=$((n + 1))
    fi
  done
  shopt -u nullglob
  printf '%s' "$n"
}

# Slots the RAID firmware already called a bad link are not disks Linux can
# format. Stay quiet when every reported slot is already visible.
print_controller_warning() {
  local visible=$1 text=$2 slots access msg=""
  slots=$(printf '%s\n' "$text" | awk '
    /phy bad for slot [0-9]+/ {
      line = $0
      sub(/.*slot /, "", line)
      sub(/[^0-9].*/, "", line)
      if (line ~ /^[0-9]+$/) slots[line] = 1
    }
    END {
      n = 0
      for (s in slots) n++
      print n
    }
  ')
  access=$(printf '%s\n' "$text" | grep -c 'Unable to access device PD' || true)
  slots=${slots:-0}
  access=${access:-0}
  if [[ "$slots" -gt "$visible" ]]; then
    msg="The RAID controller reports a bad link on ${slots} backplane slots."
  fi
  if [[ "$access" -gt "$visible" ]]; then
    if [[ -n "$msg" ]]; then
      msg="${msg} It cannot open ${access} drives."
    else
      msg="The RAID controller cannot open ${access} drives."
    fi
  fi
  [[ -n "$msg" ]] || return 0
  say "$msg"
  if [[ "$visible" == "1" ]]; then
    say "Linux can format only the 1 data drive it can see. The others are not available yet."
  else
    say "Linux can format only the ${visible} data drives it can see. The others are not available yet."
  fi
  say "The PERC keeps a drive hidden when it marks the drive unsupported or foreign. HBA mode does not hand those drives to Linux."
}

# syncStatus Y in the OneDrive client database means that file reached the server.
# The monitor keeps the database locked, so read a copy.
refresh_uploaded_cache() {
  local owner home db copy
  owner=$(desktop_user)
  [[ -n "$owner" ]] || owner="lynxtek"
  home=$(getent passwd "$owner" | cut -d: -f6)
  db="${home}/.config/onedrive/items.sqlite3"
  [[ -r "$db" && -n "${META:-}" ]] || return 1
  copy=$(mktemp "${META}/od.XXXXXX")
  cp -a "$db" "$copy" || { rm -f "$copy"; return 1; }
  [[ -r "${db}-wal" ]] && cp -a "${db}-wal" "${copy}-wal" || true
  python3 -c '
import sqlite3, sys
con = sqlite3.connect(sys.argv[1])
for (name,) in con.execute("SELECT name FROM item WHERE syncStatus=? AND name LIKE ?", ("Y", "%.txt")):
    if name.endswith(".txt"):
        print(name[:-4])
' "$copy" > "${META}/uploaded-cache" || true
  rm -f "$copy" "${copy}-wal"
}

report_uploaded() {
  local serial=$1 now stamp=0
  if [[ -n "${FAKE_UPLOADED+x}" ]]; then
    [[ ",${FAKE_UPLOADED}," == *",${serial},"* ]]
    return
  fi
  [[ -n "${META:-}" ]] || return 1
  now=$(date +%s)
  [[ -f "${META}/uploaded-stamp" ]] && stamp=$(<"${META}/uploaded-stamp")
  if [[ ! -s "${META}/uploaded-cache" || $((now - stamp)) -ge 5 ]]; then
    refresh_uploaded_cache || true
    printf '%s\n' "$now" > "${META}/uploaded-stamp"
  fi
  [[ -f "${META}/uploaded-cache" ]] && grep -qx "$serial" "${META}/uploaded-cache"
}

onedrive_monitor_running() {
  local owner=$1
  if [[ -n "${FAKE_ONEDRIVE_MONITOR:-}" ]]; then
    [[ "${FAKE_ONEDRIVE_MONITOR}" == "running" ]]
    return
  fi
  pgrep -x -u "$owner" onedrive >/dev/null 2>&1
}

skip_reason() {
  local name=$1
  local ctrl id lbs rem joined="" reason proc=""
  local -a reasons=()
  if ! ctrl=$(read_controller "$name"); then
    printf 'no-storage-controller'
    return 0
  fi
  id=${ctrl%% *}
  if [[ "$id" == "$BOSS_ID" ]]; then
    reasons+=("boss-controller ${BOSS_ID}")
  else
    proc=$(disk_host_proc "$name")
    if onboard_or_usb_proc "$proc"; then
      reasons+=("onboard-sata")
    fi
  fi
  if [[ -n "${ROOT_DISKS[$name]:-}" ]]; then
    reasons+=("boot-disk")
  fi
  rem=$(tr -d '[:space:]' < "/sys/block/${name}/removable")
  if [[ "$rem" == "1" ]]; then
    reasons+=("removable")
  fi
  if [[ ${#reasons[@]} -gt 0 ]]; then
    for reason in "${reasons[@]}"; do
      if [[ -n "$joined" ]]; then
        joined+="; "
      fi
      joined+="$reason"
    done
    printf '%s' "$joined"
    return 0
  fi
  lbs=$(tr -d '[:space:]' < "/sys/block/${name}/queue/logical_block_size")
  if ! size_allowed "$lbs"; then
    printf 'logical-block-size %s' "$lbs"
    return 0
  fi
  printf ''
}

size_allowed() {
  local lbs=$1
  [[ "$lbs" == "512" || "$lbs" == "520" ]]
}

format_size_for() {
  local lbs=$1
  case "$MODE" in
    to520) printf '520' ;;
    to512) printf '512' ;;
    *) printf '%s' "$lbs" ;;
  esac
}

# Backplane slot, starting at 0. The third field of HCTL is the SCSI target
# id from the SAS driver, not the slot. That id keeps climbing across hot-swap
# cycles until the machine reboots, and the host number moves too.
drive_bay() {
  local name=$1 hctl bay_path bay="" devpath
  hctl=$(lsblk -dn -o HCTL "/dev/${name}" 2>/dev/null | awk 'NF {print; exit}')
  if [[ "$hctl" =~ ^([0-9]+):([0-9]+):([0-9]+):[0-9]+$ ]]; then
    local host=${BASH_REMATCH[1]} channel=${BASH_REMATCH[2]} target=${BASH_REMATCH[3]}
    bay_path="/sys/class/sas_device/end_device-${host}:${channel}:${target}/bay_identifier"
    if [[ -r "$bay_path" ]]; then
      bay=$(tr -d '[:space:]' < "$bay_path")
    fi
    if [[ ! "$bay" =~ ^[0-9]+$ ]]; then
      devpath=$(readlink -f "/sys/block/${name}/device" 2>/dev/null || true)
      if [[ -n "$devpath" ]]; then
        bay_path="$(dirname "$(dirname "$devpath")")/bay_identifier"
        if [[ -r "$bay_path" ]]; then
          bay=$(tr -d '[:space:]' < "$bay_path")
        fi
      fi
    fi
    if [[ "$bay" =~ ^[0-9]+$ ]]; then
      printf '%s' "$bay"
      return 0
    fi
    printf '%s' "$target"
    return 0
  fi
  printf '%s' "${hctl:--}"
}

drive_wwn() {
  local name=$1 wwn=""
  if [[ -r "/sys/block/${name}/device/wwid" ]]; then
    wwn=$(tr -d '[:space:]' < "/sys/block/${name}/device/wwid")
  elif [[ -r "/sys/block/${name}/device/sas_address" ]]; then
    wwn=$(tr -d '[:space:]' < "/sys/block/${name}/device/sas_address")
  fi
  printf '%s' "${wwn:--}"
}

drive_transport() {
  local name=$1 tran
  tran=$(lsblk -dn -o TRAN "/dev/${name}" 2>/dev/null | awk 'NF {print; exit}')
  tran=${tran,,}
  case "$tran" in
    sas) printf 'SAS' ;;
    sata|ata) printf 'SATA' ;;
    *)
      if [[ -r "/sys/block/${name}/device/sas_address" ]]; then
        printf 'SAS'
      else
        printf '%s' "${tran:--}"
      fi
      ;;
  esac
}

drive_speed() {
  local name=$1 start text="" p c
  start=$(readlink -f "/sys/block/${name}/device")
  p=$start
  shopt -s nullglob
  while [[ "$p" != "/" ]]; do
    if [[ -r "$p/negotiated_linkrate" ]]; then
      text=$(tr -d '[:space:]' < "$p/negotiated_linkrate")
      break
    fi
    if [[ -r "$p/sata_spd" ]]; then
      text=$(tr -d '[:space:]' < "$p/sata_spd")
      break
    fi
    for c in "$p"/*/negotiated_linkrate "$p"/*/*/negotiated_linkrate "$p"/link*/ata_link/*/sata_spd "$p"/*/sata_spd; do
      if [[ -r "$c" ]]; then
        text=$(tr -d '[:space:]' < "$c")
        break 2
      fi
    done
    p=$(dirname "$p")
  done
  shopt -u nullglob
  case "$text" in
    22.5*|24*) printf '24Gbps' ;;
    12*) printf '12Gbps' ;;
    6.0*|6Gbps*) printf '6Gbps' ;;
    3.0*) printf '3Gbps' ;;
    1.5*) printf '1.5Gbps' ;;
    ""|*unknown*) printf '-' ;;
    *) printf '%s' "$text" ;;
  esac
}

drive_rpm() {
  local page="/sys/block/$1/device/vpd_pgb1"
  [[ -r "$page" ]] || { printf '-'; return 0; }
  python3 -c '
import sys
b = open(sys.argv[1], "rb").read()
if len(b) < 6:
    print("-")
    raise SystemExit
rpm = int.from_bytes(b[4:6], "big")
print("-" if rpm <= 1 else rpm)
' "$page"
}

drive_capacity() {
  local name=$1 size=""
  if [[ -r "${META:-}/mode-cap-${name}" ]]; then
    tr -d '[:space:]' < "${META}/mode-cap-${name}"
    return 0
  fi
  # lsblk right-aligns SIZE, so "0B" arrives with leading spaces. Keep the
  # token only, or a later blank check never matches.
  size=$(lsblk -dn -o SIZE "/dev/${name}" 2>/dev/null | awk 'NF {print $1; exit}')
  printf '%s' "${size:--}"
}

# Same rounding lsblk uses, so a mode-page size sits in the column next to a
# size Linux read itself.
label_binary_bytes() {
  python3 -c '
import sys
n = int(sys.argv[1])
units = "BKMGTPE"
if n < 1024:
    print(f"{n}B")
    raise SystemExit
exp = 0
frac = n
rem = 0
while frac >= 1024 and exp < 6:
    rem = frac % 1024
    frac //= 1024
    exp += 1
tenth = (rem * 10) // 1024
if (rem * 10) % 1024 >= 512:
    tenth += 1
if tenth >= 10:
    frac += 1
    tenth = 0
suf = units[exp]
print(f"{frac}.{tenth}{suf}" if tenth else f"{frac}{suf}")
' "$1"
}

# MODE SENSE(6) still returns the last formatted geometry when READ CAPACITY
# fails and Linux shows 0B. These Dell SAS drives put a 32-bit block count in
# the first four descriptor bytes and the block length in the next four.
# A healthy 1.2T drive's page matches the size Linux already printed.
parse_mode_sense6() {
  python3 -c '
import sys
b = open(sys.argv[1], "rb").read()
if len(b) < 4:
    raise SystemExit(1)
desc_len = b[3]
desc = b[4:4 + desc_len]
if desc_len >= 16 and len(desc) >= 16:
    blocks = int.from_bytes(desc[0:8], "big")
    length = int.from_bytes(desc[12:16], "big")
elif desc_len >= 8 and len(desc) >= 8:
    blocks = int.from_bytes(desc[0:4], "big")
    length = int.from_bytes(desc[4:8], "big")
else:
    raise SystemExit(1)
if blocks <= 0 or blocks >= 0xFFFFFFFF:
    raise SystemExit(1)
if length not in (512, 520, 4096, 4160):
    raise SystemExit(1)
if blocks * length < 1024 ** 3:
    raise SystemExit(1)
print(blocks, length)
' "$1"
}

# Fill the capacity column, and the real sector size, before the first table
# paint. Read Capacity is what failed. This does not format the drive.
apply_mode_capacity() {
  local name=$1 dev="/dev/${name}" size="" raw="" geom="" blocks="" length="" labeled=""
  size=$(lsblk -dn -o SIZE "$dev" 2>/dev/null | awk 'NF {print $1; exit}')
  if ! capacity_is_blank "$size"; then
    return 0
  fi
  command -v sg_raw >/dev/null 2>&1 || return 0
  raw=$(mktemp "${META}/mode.XXXXXX")
  if ! timeout 8 sg_raw -r 16 -o "$raw" "$dev" 1a 00 3f 00 10 00 >/dev/null 2>&1; then
    rm -f "$raw"
    return 0
  fi
  geom=$(parse_mode_sense6 "$raw" 2>/dev/null || true)
  rm -f "$raw"
  [[ -n "$geom" ]] || return 0
  read -r blocks length <<< "$geom"
  labeled=$(label_binary_bytes $((blocks * length)))
  [[ -n "$labeled" ]] || return 0
  printf '%s\n' "$labeled" > "${META}/mode-cap-${name}"
  if [[ "$length" == "512" || "$length" == "520" ]]; then
    printf '%s\n' "$length" > "${META}/disk-lbs-${name}"
  fi
}

capacity_is_blank() {
  case "$1" in
    ""|"-"|"0"|"0B"|"0K"|"0M"|"0G"|"0T") return 0 ;;
    *) return 1 ;;
  esac
}

# Decimal units, so the 1,200,243,695,560-byte HGST shows as 1.2T.
label_bytes() {
  python3 -c '
import sys
n = int(sys.argv[1])
if n <= 0:
    raise SystemExit
for scale, suffix in ((10**12, "T"), (10**9, "G"), (10**6, "M"), (10**3, "K")):
    if n >= scale:
        text = f"{n / scale:.1f}".rstrip("0").rstrip(".")
        print(f"{text}{suffix}")
        break
else:
    print(f"{n}B")
' "$1"
}

capacity_from_report() {
  local body=$1
  python3 -c '
import re, sys
text = open(sys.argv[1], errors="replace").read()
def num(pat):
    match = re.search(pat, text, re.I)
    if not match:
        return None
    return int(match.group(1).replace(",", ""))
unformatted = num(r"Unformatted Capacity\s.*:\s*([0-9][0-9,]*)")
if unformatted and unformatted > 0:
    print(unformatted)
    raise SystemExit
sectors = num(r"Total Sectors\s.*:\s*([0-9][0-9,]*)")
bps = num(r"Bytes Per Sector\s.*:\s*([0-9]+)")
if sectors and bps and sectors > 0 and bps in (512, 520, 4096, 4160):
    print(sectors * bps)
    raise SystemExit
mb = num(r"Total Size\s.*:\s*([0-9][0-9,]*)\s*MB")
if mb and mb > 0:
    print(mb * 1024 * 1024)
' "$body"
}

report_sector_size() {
  local body=$1
  python3 -c '
import re, sys
text = open(sys.argv[1], errors="replace").read()
match = re.search(r"Bytes Per Sector\s.*:\s*([0-9]+)", text)
if not match:
    raise SystemExit
n = int(match.group(1))
if n in (512, 520):
    print(n)
' "$body"
}

# Linux shows 0B, and logical block size 512, when READ CAPACITY failed.
# apply_mode_capacity already filled the size from the mode page when it could.
# The report is the fallback, and its Bytes Per Sector corrects a 520 the page missed.
note_reported_capacity() {
  local serial=$1 name=$2 body=$3
  local current bytes labeled="" sector
  current=$(meta_value "$serial" capacity)
  if capacity_is_blank "$current"; then
    bytes=$(capacity_from_report "$body" || true)
    if [[ -n "${bytes:-}" && "$bytes" != "0" ]]; then
      labeled=$(label_bytes "$bytes")
    fi
    if [[ -n "$labeled" ]]; then
      printf '%s\n' "$labeled" > "${META}/capacity-${serial}"
    fi
  fi
  sector=$(report_sector_size "$body" || true)
  # Linux reports 512 for a 520-byte drive when it never read the capacity.
  # The report's Bytes Per Sector is the size the column must show.
  if [[ "$sector" == "512" || "$sector" == "520" ]]; then
    printf '%s\n' "$sector" > "${META}/disk-lbs-${name}"
    printf '%s\n' "$sector" > "${META}/report-lbs-${serial}"
    printf '%s\n' "$sector" > "${META}/now-${serial}"
    printf '%s\n' "$(format_size_for "$sector")" > "${META}/to-${serial}"
  fi
}

drive_part_number() {
  local name=$1
  python3 -c '
import pathlib, re, sys
base = pathlib.Path("/sys/block") / sys.argv[1] / "device"
blob = []
if base.is_dir():
    for page in base.glob("vpd_pg*"):
        blob.append("".join(chr(x) if 32 <= x < 127 else "\n" for x in page.read_bytes()))
text = "\n".join(blob)
match = re.search(r"(?:Dell\s*)?(?:P/?N|Part\s*Number)\s*[:#]?\s*([A-Z0-9][A-Z0-9-]{3,15})", text, re.I)
print(match.group(1) if match else "-")
' "$name"
}

save_drive_facts() {
  local name=$1 serial=$2 lbs
  lbs=$(<"${META}/disk-lbs-${name}")
  printf '%s\n' "$(drive_bay "$name")" > "${META}/bay-${serial}"
  printf '%s\n' "$lbs" > "${META}/now-${serial}"
  printf '%s\n' "$(format_size_for "$lbs")" > "${META}/to-${serial}"
  printf '%s\n' "$(drive_part_number "$name")" > "${META}/pn-${serial}"
  printf '%s\n' "$(drive_wwn "$name")" > "${META}/wwn-${serial}"
  printf '%s\n' "$(drive_transport "$name")" > "${META}/bus-${serial}"
  printf '%s\n' "$(drive_speed "$name")" > "${META}/speed-${serial}"
  printf '%s\n' "$(drive_rpm "$name")" > "${META}/rpm-${serial}"
  printf '%s\n' "$(drive_capacity "$name")" > "${META}/capacity-${serial}"
  printf '%s\n' "-" > "${META}/health-${serial}"
  printf '%s\n' "-" > "${META}/tbw-${serial}"
  printf '%s\n' "-" > "${META}/pwrdays-${serial}"
}

enrich_dell_pn() {
  local serial=$1 body=$2 pn
  pn=$(awk '
    BEGIN { IGNORECASE = 1 }
    /dell part|part number|dell pn/ {
      line = $0
      sub(/^[^:]*:/, "", line)
      gsub(/^[[:space:]]+|[[:space:]]+$/, "", line)
      if (length(line) > 0) {
        print line
        exit
      }
    }
  ' "$body" || true)
  if [[ -n "$pn" && "$pn" != "-" ]]; then
    printf '%s\n' "$pn" > "${META}/pn-${serial}"
  fi
  local health
  health=$(awk '
    /^[[:space:]]*Health[[:space:].]*:/ && /\?/ && !/%/ {
      print "Unknown"
      exit
    }
    /^[[:space:]]*Health[[:space:].]*:/ && /%/ {
      line = $0
      if (match(line, /[0-9]+[[:space:]]*%/)) {
        pct = substr(line, RSTART, RLENGTH)
        gsub(/[[:space:]]/, "", pct)
        label = ""
        if (match(line, /\([^)]+\)/)) {
          label = substr(line, RSTART + 1, RLENGTH - 2)
        }
        if (length(label) > 0) {
          print pct " " label
        } else {
          print pct
        }
        exit
      }
    }
  ' "$body" || true)
  if [[ -n "$health" ]]; then
    printf '%s\n' "$health" > "${META}/health-${serial}"
  fi
  local usage
  usage=$(awk '
    function to_tb(num, unit) {
      if (unit == "TB") return num
      if (unit == "GB") return num / 1000
      if (unit == "MB") return num / 1000000
      return num
    }
    BEGIN { tbw = ""; pwr = "" }
    /^[[:space:]]*Lifetime Writes/ && tbw == "" {
      if (match($0, /[0-9]+(\.[0-9]+)?[[:space:]]*(TB|GB|MB)/)) {
        spec = substr($0, RSTART, RLENGTH)
        split(spec, parts, /[[:space:]]+/)
        tbw = sprintf("%.2f", to_tb(parts[1] + 0, parts[2]))
      }
    }
    /^[[:space:]]*Power On Time/ && pwr == "" && /days/ {
      if (match($0, /[0-9]+[[:space:]]+days/)) pwr = substr($0, RSTART) + 0
    }
    END {
      if (tbw == "") tbw = "-"
      if (pwr == "") pwr = "-"
      print tbw
      print pwr
    }
  ' "$body" || true)
  if [[ -n "$usage" ]]; then
    printf '%s\n' "$(printf '%s\n' "$usage" | sed -n '1p')" > "${META}/tbw-${serial}"
    printf '%s\n' "$(printf '%s\n' "$usage" | sed -n '2p')" > "${META}/pwrdays-${serial}"
  fi
}

sync_reports() {
  local client="/usr/bin/onedrive"
  local owner home
  [[ -x "$client" ]] || return 0
  owner=$(desktop_user)
  if [[ -z "$owner" ]]; then
    owner="lynxtek"
  fi
  home=$(getent passwd "$owner" | cut -d: -f6)
  [[ -n "$home" && -f "${home}/.config/onedrive/config" ]] || return 0
  if onedrive_monitor_running "$owner"; then
    say "OneDrive monitor is already running. It uploads the report folder."
    return 0
  fi
  mkdir -p "$LOG_DIR"
  (
    flock -n 8 || exit 0
    if [[ "$(id -u)" -eq 0 ]]; then
      runuser -u "$owner" -- "$client" --sync --upload-only --no-remote-delete
    else
      "$client" --sync --upload-only --no-remote-delete
    fi
  ) 8>> "${LOG_DIR}/onedrive.lock" >> "${LOG_DIR}/onedrive.log" 2>&1 || true
}

normalize_alnum() {
  tr -cd 'A-Za-z0-9' | tr '[:lower:]' '[:upper:]'
}

# The file name is the serial Linux reads from the disk. HDSentinel may print
# only the first part of that serial. A non-empty report is enough.
sanitize_report_body() {
  local src=$1 serial=$2 dest=$3
  local excluded="" dev
  for dev in "${EXCLUDED_DEVS[@]+"${EXCLUDED_DEVS[@]}"}"; do
    excluded+="${dev}"$'\n'
  done
  awk -v serial="$serial" -v excluded="$excluded" '
    function disk_matches(text, n, i, tok, parts) {
      if (index(text, serial) > 0) return 1
      n = split(text, parts, /[^A-Za-z0-9._-]+/)
      for (i = 1; i <= n; i++) {
        tok = parts[i]
        if (length(tok) >= 8 && index(serial, tok) == 1) return 1
      }
      return 0
    }
    function flush_disk() {
      if (disk != "" && disk_matches(disk)) {
        printf "%s", disk
      }
      disk = ""
      in_disk = 0
    }
    function excluded_hit(line, n, parts) {
      if (line ~ /MAC Address|IP Address|Computer Name|Host Name|Hostname/) return 1
      if (line ~ /([0-9A-Fa-f]{2}:){5}[0-9A-Fa-f]{2}/) return 1
      if (line ~ /System Serial|Baseboard Serial|Chassis Serial|Product Serial|Board Serial|Machine Serial/) return 1
      n = split(excluded, parts, "\n")
      for (i = 1; i <= n; i++) {
        if (parts[i] != "" && index(line, parts[i]) > 0) return 1
      }
      return 0
    }
    /^   Computer Information[[:space:]]*$/ { skip_host = 1; next }
    skip_host && /^   [A-Z]/ { skip_host = 0 }
    skip_host { next }
    /^  -- Partition Information --/ {
      if (in_disk) flush_disk()
      skip_part = 1
      next
    }
    skip_part && /^  -- / { skip_part = 0 }
    skip_part { next }
    /^  -- Physical Disk Information/ {
      if (in_disk) flush_disk()
      in_disk = 1
      disk = $0 ORS
      next
    }
    in_disk && /^  -- / {
      flush_disk()
    }
    in_disk {
      if (excluded_hit($0)) next
      disk = disk $0 ORS
      next
    }
    {
      if (excluded_hit($0)) next
      print
    }
    END { if (in_disk) flush_disk() }
  ' "$src" > "$dest"
}

extract_serial_from_report() {
  local file=$1
  awk '
    BEGIN { IGNORECASE = 1 }
    /serial/ {
      line = $0
      sub(/^[^:]*:/, "", line)
      gsub(/[^A-Za-z0-9._-]/, "", line)
      if (length(line) >= 4 && line !~ /^[Ss]erial/) {
        print line
        exit
      }
    }
  ' "$file"
}

format_status() {
  case "$1" in
    report:reading) printf 'reading report' ;;
    report:saved) printf 'report done' ;;
    report:failed) printf 'report failed' ;;
    format:arming|format:starting) printf 'starting' ;;
    format:complete) printf 'complete' ;;
    format:failed) printf 'failed' ;;
    format:dry-run) printf 'dry-run done' ;;
    format:aborted) printf 'aborted' ;;
    format:*) printf '%s' "${1#format:}" ;;
    *) printf '%s' "$1" ;;
  esac
}

# Ready to Remove is the only pull-out word. It needs a clean format and a
# report the OneDrive client has marked uploaded. An error keeps the drive here.
progress_text() {
  local st=$1 errors=$2 uploaded=$3 prog
  prog=$(format_status "$st")
  if [[ "$st" == "format:complete" && "$errors" == "0" && "$uploaded" == "1" ]]; then
    printf 'Ready to Remove'
    return 0
  fi
  if [[ "$errors" == "1" && ( "$prog" == "complete" || "$prog" == "dry-run done" ) ]]; then
    printf '%s, has errors' "$prog"
    return 0
  fi
  printf '%s' "$prog"
}

progress_label() {
  local st=$1 serial=$2 errors=0 uploaded=0
  if drive_has_errors "$serial"; then
    errors=1
  fi
  if report_uploaded "$serial"; then
    uploaded=1
  fi
  progress_text "$st" "$errors" "$uploaded"
}

report_written() {
  case "$1" in
    report:saved|format:*) printf 'yes' ;;
    *) printf 'no' ;;
  esac
}

meta_value() {
  local serial=$1 key=$2 value=""
  if [[ -f "${META}/${key}-${serial}" ]]; then
    value=$(tr -d '\n' < "${META}/${key}-${serial}")
  fi
  printf '%s' "${value:--}"
}

# One line per error: timestamp, code, format progress at that error, message.
# Uncorrected and unknown errors do not stop a format. A fatal sense does,
# because the drive has already aborted FORMAT UNIT.
record_error() {
  local serial=$1 ts=$2 code=$3 progress=$4 message=$5
  local file="${META}/err-${serial}"
  message=${message//$'\t'/ }
  message=${message//$'\n'/ }
  message=${message%% }
  message=${message## }
  progress=${progress:-"-"}
  [[ -n "$META" && -n "$code" && -n "$message" ]] || return 0
  if [[ -f "$file" ]] && awk -F '\t' -v c="$code" -v m="$message" '
    $2 == c && $4 == m { found = 1 }
    END { exit(found ? 0 : 1) }
  ' "$file"; then
    return 0
  fi
  printf '%s\t%s\t%s\t%s\n' "$ts" "$code" "$progress" "$message" >> "$file"
  if [[ -n "${RUN_LOG:-}" ]]; then
    printf '%s  %s  error %s  %s\n' "$ts" "$serial" "$code" "$message" >> "$RUN_LOG"
  fi
}

drive_has_errors() {
  local file="${META}/err-$1"
  [[ -s "$file" ]] || return 1
  awk -F '\t' 'NF >= 4 && $4 != "" { found = 1 } END { exit(found ? 0 : 1) }' "$file"
}

error_stops_format() {
  case "$1" in
    HARDWARE-ERROR|MEDIUM-ERROR|ABORTED-COMMAND|ILLEGAL-REQUEST|DATA-PROTECT|MISCOMPARE|FORMAT-FAILED)
      return 0
      ;;
    *)
      return 1
      ;;
  esac
}

harvest_file() {
  local serial=$1 file=$2 now=$3
  [[ -f "$file" ]] || return 0
  local ts code progress message
  while IFS=$'\t' read -r ts code progress message; do
    [[ -n "$code" && -n "$message" ]] || continue
    [[ -n "$ts" ]] || ts=$now
    record_error "$serial" "$ts" "$code" "${progress:-"-"}" "$message"
  done < <(awk -v now="$now" '
    function last_number(s,    t, i, n, parts, val) {
      t = s
      gsub(/,/, "", t)
      n = split(t, parts, /[^0-9]+/)
      val = ""
      for (i = 1; i <= n; i++) if (parts[i] ~ /^[0-9]+$/) val = parts[i]
      return val
    }
    function clean(s) {
      gsub(/^[[:space:]]+|[[:space:]]+$/, "", s)
      gsub(/[[:space:]]+/, " ", s)
      return s
    }
    function stamp() {
      if (report_ts != "") return report_ts
      return now
    }
    function emit(ts, code, progress, message) {
      if (code == "" || message == "") return
      gsub(/\t/, " ", message)
      printf "%s\t%s\t%s\t%s\n", ts, code, progress, message
    }
    function classify_problem(line,    n, asc, ascq, code, msg) {
      line = clean(line)
      if (line == "" || line ~ /following problems:/) return
      if (line ~ /[Ii]t is recommended/ || line ~ /No actions needed/) return
      if (line ~ /[Uu]ncorrected read errors/) {
        n = last_number(line)
        if (n+0 > 0) emit(stamp(), "UNCORRECTED-READ", "before format", "Total uncorrected read errors = " n)
        return
      }
      if (line ~ /[Uu]ncorrected write errors/) {
        n = last_number(line)
        if (n+0 > 0) emit(stamp(), "UNCORRECTED-WRITE", "before format", "Total uncorrected write errors = " n)
        return
      }
      if (line ~ /[Uu]ncorrected verify errors/) {
        n = last_number(line)
        if (n+0 > 0) emit(stamp(), "UNCORRECTED-VERIFY", "before format", "Total uncorrected verify errors = " n)
        return
      }
      if (match(line, /ASC:[[:space:]]*[0-9]+/)) {
        asc = substr(line, RSTART, RLENGTH)
        gsub(/[^0-9]/, "", asc)
        ascq = ""
        if (match(line, /ASCQ:[[:space:]]*[0-9]+/)) {
          ascq = substr(line, RSTART, RLENGTH)
          gsub(/[^0-9]/, "", ascq)
        }
        code = "ASC " asc
        if (ascq != "") code = code "/ASCQ " ascq
        emit(stamp(), code, "before format", line)
        return
      }
      if (line ~ /Failure expected/) {
        emit(stamp(), "FAILURE-EXPECTED", "before format", "Failure expected on this hard disk.")
        return
      }
      emit(stamp(), "UNKNOWN", "before format", line)
    }
    function flush_sense(    ts, code, msg) {
      if (!pending) return
      # A Not Ready reply to the opening mode sense is why the format was
      # retried. If that format then finished, this reply is not a drive error.
      if (sense ~ /Not Ready/ && fmt_complete) {
        pending = 0
        sense = ""
        addl = ""
        lba = ""
        fru = ""
        return
      }
      # Hitachi SSDs reject --ip-def with Illegal Request. If the retry
      # without that flag finished, this reply is not a drive error.
      if (sense ~ /Illegal Request/ && addl ~ /Invalid field in parameter list/ && fmt_complete) {
        pending = 0
        sense = ""
        addl = ""
        lba = ""
        fru = ""
        return
      }
      ts = (end_ts != "" ? end_ts : now)
      code = "UNKNOWN"
      if (sense ~ /Hardware Error/) code = "HARDWARE-ERROR"
      else if (sense ~ /Medium Error/) code = "MEDIUM-ERROR"
      else if (sense ~ /Aborted Command/) code = "ABORTED-COMMAND"
      else if (sense ~ /Illegal Request/) code = "ILLEGAL-REQUEST"
      else if (sense ~ /Data Protect/) code = "DATA-PROTECT"
      else if (sense ~ /Miscompare/) code = "MISCOMPARE"
      msg = addl
      if (msg == "") msg = sense
      if (lba != "") msg = msg "; LBA " lba
      if (fru != "") msg = msg "; FRU " fru
      emit(ts, code, (prog != "" ? prog : "starting"), msg)
      pending = 0
      sense = ""
      addl = ""
      lba = ""
      fru = ""
    }
    /REPORT START UTC:/ {
      if (match($0, /[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z/))
        report_ts = substr($0, RSTART, RLENGTH)
    }
    /SG_FORMAT START/ { in_fmt = 1; fmt_complete = 0; fmt_failed = 0 }
    in_fmt && /in progress,/ {
      if (match($0, /[0-9][0-9.]*%/)) prog = substr($0, RSTART, RLENGTH)
    }
    in_fmt && /Sense key:/ {
      flush_sense()
      sense = clean($0)
      sub(/^.*Sense key:[[:space:]]*/, "", sense)
      pending = 1
    }
    in_fmt && /Additional sense:/ {
      addl = clean($0)
      sub(/^.*Additional sense:[[:space:]]*/, "", addl)
    }
    in_fmt && /Info fld=/ {
      if (match($0, /\[[0-9]+\]/)) {
        lba = substr($0, RSTART + 1, RLENGTH - 2)
      }
    }
    in_fmt && /Field replaceable unit code:/ {
      fru = last_number($0)
    }
    in_fmt && /FORMAT UNIT Complete/ { fmt_complete = 1 }
    in_fmt && /FORMAT UNIT failed/ { fmt_failed = 1 }
    /SG_FORMAT END/ {
      if (match($0, /[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z/))
        end_ts = substr($0, RSTART, RLENGTH)
      flush_sense()
      # A first FORMAT UNIT can fail because the SSD rejected --ip-def.
      # If the retry then finished, that failure is not a drive error.
      if (fmt_failed && !fmt_complete) {
        emit((end_ts != "" ? end_ts : now), "FORMAT-FAILED", (prog != "" ? prog : "starting"), "FORMAT UNIT failed")
      }
      in_fmt = 0
      fmt_failed = 0
    }
    /following problems:/ { in_problems = 1; next }
    in_problems && /^[[:space:]]*$/ { in_problems = 0; next }
    in_problems && /^===/ { in_problems = 0 }
    in_problems && /^   [A-Z]/ { in_problems = 0 }
    in_problems { classify_problem($0); next }
    /^[[:space:]]*Total uncorrected read errors([[:space:]]|$)/ {
      n = last_number($0)
      if (n+0 > 0) emit(stamp(), "UNCORRECTED-READ", "before format", "Total uncorrected read errors = " n)
      next
    }
    /^[[:space:]]*Total uncorrected write errors([[:space:]]|$)/ {
      n = last_number($0)
      if (n+0 > 0) emit(stamp(), "UNCORRECTED-WRITE", "before format", "Total uncorrected write errors = " n)
      next
    }
    /^[[:space:]]*Total uncorrected verify errors([[:space:]]|$)/ {
      n = last_number($0)
      if (n+0 > 0) emit(stamp(), "UNCORRECTED-VERIFY", "before format", "Total uncorrected verify errors = " n)
      next
    }
    /^[[:space:]]*Non medium errors([[:space:]]|$)/ {
      n = last_number($0)
      if (n+0 > 0) emit(stamp(), "NON-MEDIUM", "before format", "Non medium errors = " n)
    }
    END { flush_sense() }
  ' "$file")
}

note_unknown_health() {
  local serial=$1 now=$2 health
  drive_has_errors "$serial" && return 0
  health=$(meta_value "$serial" health)
  [[ -n "$health" && "$health" != "-" ]] || return 0
  [[ "$health" == *Excellent* || "$health" == 100%* ]] && return 0
  record_error "$serial" "$now" "UNKNOWN" "before format" "Health ${health}"
}

harvest_errors() {
  local serial=$1 extra=${2:-} now slice=""
  [[ -n "$META" ]] || return 0
  now=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  if [[ -n "$extra" ]]; then
    harvest_file "$serial" "$extra" "$now"
  fi
  if [[ -f "${LOG_DIR}/${serial}.log" ]]; then
    slice=$(mktemp "${META}/slice.XXXXXX")
    format_log_current "${LOG_DIR}/${serial}.log" > "$slice" || true
    harvest_file "$serial" "$slice" "$now"
    rm -f "$slice"
  fi
  note_unknown_health "$serial" "$now"
}

error_brief() {
  local serial=$1 status=""
  if [[ -f "${META}/status-${serial}" ]]; then
    status=$(<"${META}/status-${serial}")
  fi
  if drive_has_errors "$serial" || [[ "$status" == "format:failed" || "$status" == "format:aborted" || "$status" == "report:failed" ]]; then
    printf '%s' 'Error - check report'
    return 0
  fi
  printf '%s' '-'
}

first_error_progress() {
  local serial=$1
  local file="${META}/err-${serial}" progress=""
  [[ -f "$file" ]] || { printf '%s' '-'; return 0; }
  progress=$(awk -F '\t' 'NF >= 4 && $4 != "" { print $3; exit }' "$file")
  printf '%s' "${progress:--}"
}

status_row() {
  local serial=$1 st now to prog
  st=$(<"${META}/status-${serial}")
  now=$(meta_value "$serial" now)
  to=$(meta_value "$serial" to)
  prog=$(progress_label "$st" "$serial")
  printf '%s\x1f' \
    "$(meta_value "$serial" bay)" \
    "$serial" \
    "${now} --> ${to}" \
    "$(report_written "$st")" \
    "$prog" \
    "$(meta_value "$serial" health)" \
    "$(meta_value "$serial" pn)" \
    "$(meta_value "$serial" model)" \
    "$(meta_value "$serial" capacity)" \
    "$(meta_value "$serial" bus)" \
    "$(meta_value "$serial" speed)" \
    "$(meta_value "$serial" rpm)" \
    "$(meta_value "$serial" tbw)" \
    "$(meta_value "$serial" pwrdays)" \
    "$(error_brief "$serial")"
}

note_status() {
  local serial=$1 new=$2
  local cur=""
  if [[ -f "${META}/status-${serial}" ]]; then
    cur=$(<"${META}/status-${serial}")
  fi
  [[ "$cur" == "$new" ]] && return 0
  printf '%s\n' "$new" > "${META}/status-${serial}"
  if [[ -n "$RUN_LOG" ]]; then
    printf '%s  %s  %s\n' "$(date -u +%H:%M:%SZ)" "$serial" "$(format_status "$new")" >> "$RUN_LOG"
  fi
}

column_color() {
  printf '\033[37m'
}

cell_color() {
  local col=$1 text=$2
  case "$col" in
    3)
      case "$text" in
        yes) printf '\033[32m' ;;
        no) printf '\033[33m' ;;
        *) printf '\033[31m' ;;
      esac
      ;;
    4)
      case "$text" in
        *failed*|*aborted*) printf '\033[31m' ;;
        *has\ errors*|*%*|reading\ report|starting|arming|*crypto*|*block*) printf '\033[33m' ;;
        "Ready to Remove"|complete|dry-run\ done) printf '\033[32m' ;;
        *) printf '\033[37m' ;;
      esac
      ;;
    5)
      case "$text" in
        100%*) printf '\033[32m' ;;
        *Failure*|*Bad*) printf '\033[31m' ;;
        *%*) printf '\033[33m' ;;
        *) printf '\033[37m' ;;
      esac
      ;;
    8)
      case "$text" in
        0B|0|-) printf '\033[33m' ;;
        *) printf '\033[37m' ;;
      esac
      ;;
    14)
      if [[ "$text" == "-" ]]; then
        printf '\033[32m'
      else
        printf '\033[31m'
      fi
      ;;
    *)
      printf '\033[37m'
      ;;
  esac
}

draw() {
  local -a headers=(
    Bay Serial Sector Report Progress Health PN Model Capacity
    Interface Speed RPM TBW "PWR Days" Error
  )
  local serial line prev new_lines=0 i width rule cells_line
  local -a widths=()
  local -a lines=()
  local -a ordered=()
  for i in "${!headers[@]}"; do
    widths[$i]=${#headers[$i]}
  done
  local -a cells=()
  local IFS bay_key
  while IFS=$'\t' read -r bay_key serial; do
    [[ -n "$serial" ]] && ordered+=("$serial")
  done < <(
    for serial in "${SELECTED[@]}"; do
      printf '%s\t%s\n' "$(meta_value "$serial" bay)" "$serial"
    done | sort -t $'\t' -k1,1n -k2,2
  )
  for serial in "${ordered[@]}"; do
    IFS=$'\x1f'
    read -r -a cells <<< "$(status_row "$serial")"
    IFS=$' \t\n'
    if [[ ${#cells[@]} -gt 0 && -z "${cells[-1]}" ]]; then
      unset 'cells[-1]'
    fi
    for i in "${!cells[@]}"; do
      width=${#cells[$i]}
      if [[ "$width" -gt "${widths[$i]:-0}" ]]; then
        widths[$i]=$width
      fi
    done
  done
  render_fields() {
    local mode=$1
    shift
    local -a cells=("$@")
    local i out="" padded color piece
    for i in "${!cells[@]}"; do
      [[ "$i" -gt 0 ]] && out+="  "
      padded=$(printf '%-*s' "${widths[$i]}" "${cells[$i]}")
      if [[ "${USE_COLOR:-0}" -eq 1 ]]; then
        if [[ "$mode" == "header" ]]; then
          color=$(column_color "$i")
        else
          color=$(cell_color "$i" "${cells[$i]}")
        fi
        piece="${color}${padded}"$'\033[0m'
      else
        piece=$padded
      fi
      out+=$piece
    done
    printf '%s' "$out"
  }
  local rendered_header rendered_rule plain_width=0
  local USE_COLOR=0
  [[ -t 1 ]] && USE_COLOR=1
  rendered_header=$(render_fields header "${headers[@]}")
  for i in "${!headers[@]}"; do
    plain_width=$((plain_width + ${widths[$i]:-0}))
    [[ "$i" -gt 0 ]] && plain_width=$((plain_width + 2))
  done
  rendered_rule=$(printf '%*s' "$plain_width" '' | tr ' ' '-')
  if [[ "$USE_COLOR" -eq 1 ]]; then
    rendered_rule=$'\033[37m'"${rendered_rule}"$'\033[0m'
  fi
  if [[ -t 1 && "$STATUS_LINES" -gt 0 ]]; then
    printf '\033[%dA' "$STATUS_LINES"
  fi
  if [[ -t 1 ]]; then
    printf '\033[2K%s\n' "$rendered_header"
    printf '\033[2K%s\n' "$rendered_rule"
    new_lines=2
  fi
  local row_index=0 row_count=${#ordered[@]}
  for serial in "${ordered[@]}"; do
    IFS=$'\x1f'
    read -r -a cells <<< "$(status_row "$serial")"
    IFS=$' \t\n'
    if [[ ${#cells[@]} -gt 0 && -z "${cells[-1]}" ]]; then
      unset 'cells[-1]'
    fi
    cells_line=$(render_fields data "${cells[@]}")
    row_index=$((row_index + 1))
    if [[ -t 1 ]]; then
      printf '\033[2K%s\n' "$cells_line"
      new_lines=$((new_lines + 1))
      if [[ "$row_index" -lt "$row_count" ]]; then
        printf '\033[2K%s\n' "$rendered_rule"
        new_lines=$((new_lines + 1))
      fi
    else
      prev=""
      if [[ -f "${META}/shown-${serial}" ]]; then
        prev=$(<"${META}/shown-${serial}")
      fi
      if [[ "$cells_line" != "$prev" ]]; then
        printf '%s\n' "$cells_line"
        printf '%s' "$cells_line" > "${META}/shown-${serial}"
      fi
    fi
  done
  if [[ -t 1 ]]; then
    TABLE_ON=1
  fi
  STATUS_LINES=$new_lines
}

find_dev_by_serial() {
  local want=$1
  local path name ser found=""
  shopt -s nullglob
  for path in /sys/block/sd*; do
    name=$(basename "$path")
    ser=$(read_serial "$name")
    if [[ -n "$ser" && ( "$ser" == "$want" || ( ${#ser} -ge 8 && ${#want} -ge 8 && ( "$ser" == "$want"* || "$want" == "$ser"* ) ) ) ]]; then
      if [[ -n "$found" ]]; then
        printf 'duplicate serial %s on %s and %s\n' "$want" "$found" "$name" >&2
        return 2
      fi
      found=$name
    fi
  done
  shopt -u nullglob
  [[ -n "$found" ]] || return 1
  printf '%s\n' "$found"
}

serials_match() {
  local ser=$1 want=$2
  [[ -n "$ser" && -n "$want" ]] || return 1
  [[ "$ser" == "$want" ]] && return 0
  [[ ${#ser} -ge 8 && ${#want} -ge 8 && ( "$ser" == "$want"* || "$want" == "$ser"* ) ]]
}

# Linux can leave a bay drive with no serial. The report step still names it
# from Hard Disk Sentinel and remembers the device. Look that device up again
# before the format, and refuse it if the slot now holds a different drive.
resolve_selected_dev() {
  local serial=$1 name="" ser="" model="" bay=""
  if name=$(find_dev_by_serial "$serial"); then
    printf '%s\n' "$name"
    return 0
  fi
  [[ -n "${META:-}" && -f "${META}/dev-at-report-${serial}" ]] || return 1
  name=$(tr -d '[:space:]' < "${META}/dev-at-report-${serial}")
  [[ -n "$name" && -b "/dev/${name}" ]] || return 1
  [[ -z "$(skip_reason "$name")" ]] || return 1
  ser=$(read_serial "$name")
  if [[ -n "$ser" ]]; then
    serials_match "$ser" "$serial" || return 1
    printf '%s\n' "$name"
    return 0
  fi
  if [[ -f "${META}/model-${serial}" ]]; then
    model=$(tr -d '\n' < "${META}/model-${serial}")
    [[ "$(display_model "$name")" == "$model" ]] || return 1
  fi
  if [[ -f "${META}/bay-${serial}" ]]; then
    bay=$(tr -d '[:space:]' < "${META}/bay-${serial}")
    [[ "$(drive_bay "$name")" == "$bay" ]] || return 1
  fi
  printf '%s\n' "$name"
}

kill_tree() {
  local pid=$1
  local child
  while read -r child; do
    [[ -n "$child" ]] && kill_tree "$child"
  done < <(pgrep -P "$pid" || true)
  kill -TERM "$pid" 2>/dev/null || true
}

abort_run() {
  local pid serial
  trap - INT TERM HUP
  for pid in "${WORKER_PIDS[@]+"${WORKER_PIDS[@]}"}"; do
    kill_tree "$pid"
  done
  if [[ ${#WORKER_PIDS[@]} -gt 0 ]]; then
    for serial in "${SELECTED[@]}"; do
      printf '=== ABORTED UTC: %s | Serial: %s | host process stopped; a format already sent to the drive may continue ===\n' \
        "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$serial" >> "${LOG_DIR}/${serial}.log"
      note_status "$serial" "format:aborted" || true
    done
  fi
  printf '\nAborted.\n'
  exit 130
}

run_hdsentinel() {
  local dev=$1 dest=$2 serial=$3
  local log="${LOG_DIR}/${serial}.log"
  local rc=0
  local -a cmd=("$HDS_BIN" -dev "/dev/${dev}")
  if [[ -n "$NODEVS" ]]; then
    cmd+=(-nodevs "$NODEVS")
  fi
  {
    printf '=== REPORT START UTC: %s | Serial: %s | Device: /dev/%s ===\n' \
      "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$serial" "$dev"
    printf 'command:'
    printf ' %q' "${cmd[@]}"
    printf '\n'
    printf 'boot/OS devices excluded from HDSentinel: %s\n' "${NODEVS:-none}"
    set +e
    LC_ALL=C "${cmd[@]}" -r "$dest"
    rc=$?
    set -e
    printf '=== REPORT HDSentinel -r exit=%s ===\n' "$rc"
    if [[ ! -s "$dest" ]]; then
      printf '=== REPORT fallback: HDSentinel -dump (boot/OS devices still excluded) ===\n'
      set +e
      LC_ALL=C "${cmd[@]}" -dump > "$dest"
      rc=$?
      set -e
      printf '=== REPORT HDSentinel -dump exit=%s ===\n' "$rc"
    fi
  } >> "$log" 2>&1
  publish "$log"
}

write_report() {
  local serial=$1 dev=$2 model=$3 body=$4
  local report="${REP_DIR}/${serial}.txt"
  local clean
  clean=$(mktemp "${META}/clean.XXXXXX")
  sanitize_report_body "$body" "$serial" "$clean"
  {
    printf 'Processed-Timestamp-UTC: %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    printf 'Drive-Serial: %s\n' "$serial"
    printf 'Device: /dev/%s\n' "$dev"
    printf 'Model-Number: %s\n' "$(meta_value "$serial" model)"
    printf 'PN: %s\n' "$(meta_value "$serial" pn)"
    printf 'Capacity: %s\n' "$(meta_value "$serial" capacity)"
    printf 'World-Wide-Number: %s\n' "$(meta_value "$serial" wwn)"
    printf 'Interface: %s\n' "$(meta_value "$serial" bus)"
    printf 'Link-Speed: %s\n' "$(meta_value "$serial" speed)"
    printf 'RPM: %s\n' "$(meta_value "$serial" rpm)"
    printf 'TBW: %s\n' "$(meta_value "$serial" tbw)"
    printf 'PWR-Days: %s\n' "$(meta_value "$serial" pwrdays)"
    printf 'Health: %s\n' "$(meta_value "$serial" health)"
    printf 'Bay: %s\n' "$(meta_value "$serial" bay)"
    printf 'Sector: %s --> %s\n' "$(meta_value "$serial" now)" "$(meta_value "$serial" to)"
    printf '========================================\n'
    cat "$clean"
  } > "$report"
  publish "$report"
}

# The per-drive log is appended across runs. An older run can leave a NUL in
# the file, and grep then skips every line after it, so a live format stays
# at "report done". Only the text after the latest SG_FORMAT START counts.
format_log_current() {
  local log=$1
  [[ -f "$log" ]] || return 0
  # Drop NULs. An older run leaves them in this file, and grep then hides
  # every later line. Keep the text after this run's report marker so a
  # previous format's "Complete" or sense key cannot decide this run.
  tr -d '\000' < "$log" | awk '
    index($0, "=== REPORT START") {
      rep = $0 "\n"
      saw_report = 1
      next
    }
    index($0, "SG_FORMAT START") {
      if (saw_report) rep = rep $0 "\n"
      fmt = $0 "\n"
      saw_fmt = 1
      next
    }
    saw_report { rep = rep $0 "\n" }
    saw_fmt && !saw_report { fmt = fmt $0 "\n" }
    END {
      if (saw_report) printf "%s", rep
      else if (saw_fmt) printf "%s", fmt
    }
  '
}

# sg_format exits 0 and prints "FORMAT UNIT Complete" when the drive stops
# reporting progress, including after a deferred hardware error. That is not
# a finished format. A sense key from an older run in the same file is not
# this format's failure.
format_sense_failed() {
  local log=$1
  format_log_current "$log" | awk '
    /SG_FORMAT START/ { in_fmt = 1; bad = 0; ip_reject = 0; complete = 0; pending_illegal = 0 }
    in_fmt && /Sense key:/ {
      if (pending_illegal) bad = 1
      pending_illegal = 0
      if ($0 ~ /Illegal Request/) pending_illegal = 1
      else if ($0 ~ /Hardware Error|Medium Error|Aborted Command|Data Protect|Miscompare/)
        bad = 1
    }
    in_fmt && pending_illegal && /Invalid field in parameter list/ { ip_reject = 1; pending_illegal = 0 }
    in_fmt && /FORMAT UNIT Complete/ { complete = 1 }
    END {
      if (pending_illegal) bad = 1
      if (ip_reject && !complete) bad = 1
      exit(bad ? 0 : 1)
    }
  '
}

# Crypto erase is preferred when the drive lists it. Block erase is the
# fallback. A drive that lists neither is formatted without a sanitize.
sanitize_method_from_opcodes() {
  local text=$1 lower
  lower=$(printf '%s' "$text" | tr '[:upper:]' '[:lower:]')
  if [[ "$lower" == *"cryptographic erase"* || "$lower" == *"crypto erase"* ]]; then
    printf 'crypto'
    return 0
  fi
  if printf '%s\n' "$lower" | grep -Eq 'sanitize[^[:alnum:]]+.*48h[[:space:]]+0*3([^0-9]|$)|(^|[^0-9])0x48[,[:space:]]+0x0*3([^0-9]|$)'; then
    printf 'crypto'
    return 0
  fi
  if [[ "$lower" == *"block erase"* ]]; then
    printf 'block'
    return 0
  fi
  if printf '%s\n' "$lower" | grep -Eq 'sanitize[^[:alnum:]]+.*48h[[:space:]]+0*2([^0-9]|$)|(^|[^0-9])0x48[,[:space:]]+0x0*2([^0-9]|$)'; then
    printf 'block'
    return 0
  fi
  printf 'none'
}

sanitize_method_for_dev() {
  local dev=$1 opcodes=""
  opcodes=$(sg_opcodes -a "/dev/${dev}" 2>/dev/null || true)
  sanitize_method_from_opcodes "$opcodes"
}

sanitize_progress_pct() {
  local text=$1
  printf '%s\n' "$text" | sed -n 's/.*[Pp]rogress indication:[[:space:]]*\([0-9][0-9.]*\)%.*/\1/p' | tail -n 1
}

# SANITIZE runs before the sector-size format. --early returns once the drive
# has accepted the command, then REQUEST SENSE supplies the percent.
run_sanitize() {
  local serial=$1 dev=$2
  local method opcodes sense pct="" rc=0 waited=0
  method=$(sanitize_method_for_dev "$dev")
  if [[ "$method" == "none" ]]; then
    printf 'Sanitize not supported on /dev/%s\n' "$dev"
    return 0
  fi
  printf '=== SG_SANITIZE START UTC: %s | Serial: %s | Device: /dev/%s | method=%s | dry_run=%s ===\n' \
    "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$serial" "$dev" "$method" "$DRY_RUN"
  local -a cmd=(sg_sanitize "--${method}" --quick --early --verbose --timeout=21600)
  if [[ "$DRY_RUN" -eq 1 ]]; then
    cmd+=(--dry-run)
  fi
  printf 'command: stdbuf -oL -eL'
  printf ' %q' "${cmd[@]}"
  printf ' %q\n' "/dev/${dev}"
  set +e
  stdbuf -oL -eL "${cmd[@]}" "/dev/${dev}"
  rc=$?
  set -e
  if [[ "$rc" -ne 0 ]]; then
    printf 'Sanitize %s failed on /dev/%s exit=%s\n' "$method" "$dev" "$rc"
    printf '=== SG_SANITIZE END UTC: %s | Serial: %s | exit=%s ===\n' \
      "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$serial" "$rc"
    return 1
  fi
  if [[ "$DRY_RUN" -eq 1 ]]; then
    printf 'Sanitize %s dry-run done on /dev/%s\n' "$method" "$dev"
    printf '=== SG_SANITIZE END UTC: %s | Serial: %s | exit=0 ===\n' \
      "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$serial"
    return 0
  fi
  printf 'Sanitize %s in progress, 0.00%% done\n' "$method"
  while :; do
    sense=$(sg_requests --progress "/dev/${dev}" 2>&1 || true)
    pct=$(sanitize_progress_pct "$sense")
    if [[ -n "$pct" ]]; then
      printf 'Sanitize %s in progress, %s%% done\n' "$method" "$pct"
      waited=0
      sleep 1
      continue
    fi
    if printf '%s\n' "$sense" | grep -qiE 'sanitize in progress|not ready'; then
      waited=$((waited + 1))
      if [[ "$waited" -gt 21600 ]]; then
        printf 'Sanitize %s failed on /dev/%s: timed out\n' "$method" "$dev"
        printf '=== SG_SANITIZE END UTC: %s | Serial: %s | exit=1 ===\n' \
          "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$serial"
        return 1
      fi
      sleep 1
      continue
    fi
    if printf '%s\n' "$sense" | grep -qiE 'sanitize.*fail|medium error|hardware error'; then
      printf 'Sanitize %s failed on /dev/%s\n' "$method" "$dev"
      printf '%s\n' "$sense"
      printf '=== SG_SANITIZE END UTC: %s | Serial: %s | exit=1 ===\n' \
        "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$serial"
      return 1
    fi
    break
  done
  printf 'Sanitize %s complete on /dev/%s\n' "$method" "$dev"
  printf '=== SG_SANITIZE END UTC: %s | Serial: %s | exit=0 ===\n' \
    "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$serial"
  return 0
}

update_format_status() {
  local serial=$1
  local log="${LOG_DIR}/${serial}.log"
  local line="" pct="" rc="" text="" method=""
  [[ -f "$log" ]] || return 0
  harvest_errors "$serial"
  text=$(format_log_current "$log" || true)
  [[ -n "$text" ]] || return 0
  # Sanitize is the current step until FORMAT UNIT starts.
  if [[ "$text" == *"SG_SANITIZE START"* && "$text" != *"SG_FORMAT START"* ]]; then
    method=$(printf '%s\n' "$text" | sed -n 's/.*SG_SANITIZE START.*method=\([^ |]*\).*/\1/p' | tail -n 1)
    method=${method:-erase}
    if printf '%s\n' "$text" | grep -q 'SG_SANITIZE END'; then
      line=$(printf '%s\n' "$text" | grep -a 'SG_SANITIZE END' | tail -n 1)
      rc=$(sed -n 's/.*exit=\([0-9][0-9]*\).*/\1/p' <<<"$line")
      if [[ "$rc" == "0" ]]; then
        note_status "$serial" "format:starting"
      else
        note_status "$serial" "format:failed"
      fi
      return 0
    fi
    pct=$(printf '%s\n' "$text" | sed -n 's/.*Sanitize .* in progress,[[:space:]]*\([0-9][0-9.]*\)%.*/\1/p' | tail -n 1)
    if [[ -n "$pct" ]]; then
      note_status "$serial" "format:${method} ${pct}%"
    else
      note_status "$serial" "format:${method} erase"
    fi
    return 0
  fi
  line=$(printf '%s\n' "$text" | grep -a -E 'SG_FORMAT START|commence in|in progress,|FORMAT UNIT Complete|FORMAT UNIT failed|SG_FORMAT END' | tail -n 1 || true)
  # An SSD is not done when FORMAT UNIT returns. The full write is still running.
  if [[ "$text" == *"SSD full write pending"* && "$text" != *"SSD full write done"* && "$text" != *"SSD full write failed"* ]]; then
    pct=$(printf '%s\n' "$text" | sed -n 's/.*in progress,[[:space:]]*\([0-9][0-9.]*\)%.*/\1/p' | tail -n 1)
    note_status "$serial" "format:${pct:-0}%"
    return 0
  fi
  case "$line" in
    *"SG_FORMAT END"*)
      rc=$(sed -n 's/.*exit=\([0-9][0-9]*\).*/\1/p' <<<"$line")
      if [[ "$rc" == "0" ]]; then
        if format_sense_failed "$log"; then
          note_status "$serial" "format:failed"
        elif [[ "$DRY_RUN" -eq 1 ]]; then
          note_status "$serial" "format:dry-run"
        else
          note_status "$serial" "format:complete"
        fi
      else
        note_status "$serial" "format:failed"
      fi
      ;;
    *"FORMAT UNIT Complete"*)
      if format_sense_failed "$log"; then
        note_status "$serial" "format:failed"
      else
        note_status "$serial" "format:complete"
      fi
      ;;
    *"FORMAT UNIT failed"*)
      note_status "$serial" "format:failed"
      ;;
    *"in progress,"*)
      pct=$(sed -n 's/.*in progress,[[:space:]]*\([0-9][0-9.]*\)%.*/\1/p' <<<"$line")
      note_status "$serial" "format:${pct:-0}%"
      ;;
    *"commence in"*)
      note_status "$serial" "format:arming"
      ;;
    *"SG_FORMAT START"*)
      note_status "$serial" "format:starting"
      ;;
  esac
}

# sg_format reads the current format with MODE SENSE before it sends FORMAT
# UNIT. A Not Ready reply stops it there. Three --format flags skip that
# MODE SENSE and send FORMAT UNIT. That emergency format cannot change the
# sector size.
mode_sense_not_ready() {
  local text=$1
  [[ "$text" == *"MODE SENSE"* && "$text" == *"Not Ready"* ]]
}

# Linux marks a solid-state drive as non-rotating. Those drives can finish
# FORMAT UNIT in about a minute without writing the medium. A full format
# has to write every block.
disk_is_ssd() {
  local name=$1 rotational
  rotational=$(tr -d '[:space:]' < "/sys/block/${name}/queue/rotational" 2>/dev/null || printf '1')
  [[ "$rotational" == "0" ]]
}

ssd_write_capacity() {
  local serial=$1 name=$2 log=$3
  local sectors bytes written=0 pct=0 dd_pid rc=0
  printf 'Format unit in progress, 0.00%% done\n'
  printf '1\n' > "${SYS_ROOT}/block/${name}/device/rescan" || true
  sleep 1
  sectors=$(tr -d '[:space:]' < "${SYS_ROOT}/block/${name}/size")
  bytes=$((sectors * 512))
  if [[ "$bytes" -le 0 ]]; then
    printf 'SSD full write failed: /dev/%s still reports no capacity\n' "$name"
    return 1
  fi
  printf 'SSD full write: writing %s bytes on /dev/%s\n' "$bytes" "$name"
  # A 16 MiB block that runs past the last sector makes dd exit with
  # "No space left on device". Write the whole blocks, then the tail.
  local bs=$((16 * 1024 * 1024))
  local full=$((bytes / bs))
  local rem=$((bytes % bs))
  if [[ "$full" -gt 0 ]]; then
    dd if=/dev/zero of="/dev/${name}" bs="$bs" count="$full" conv=fsync status=none &
    dd_pid=$!
    while kill -0 "$dd_pid" 2>/dev/null; do
      written=$(awk '/^write_bytes:/ {print $2}' "/proc/${dd_pid}/io" 2>/dev/null || printf '0')
      if [[ "$written" =~ ^[0-9]+$ && "$bytes" -gt 0 ]]; then
        pct=$(awk -v w="$written" -v b="$bytes" 'BEGIN { p = (w * 100) / b; if (p > 99.99) p = 99.99; printf "%.2f", p }')
        printf 'Format unit in progress, %s%% done\n' "$pct"
      fi
      sleep 5
    done
    set +e
    wait "$dd_pid"
    rc=$?
    set -e
    if [[ "$rc" -ne 0 ]]; then
      printf 'SSD full write failed on /dev/%s exit=%s\n' "$name" "$rc"
      return 1
    fi
  fi
  if [[ "$rem" -gt 0 ]]; then
    set +e
    dd if=/dev/zero of="/dev/${name}" bs=512 seek=$((full * bs / 512)) count=$((rem / 512)) conv=fsync status=none
    rc=$?
    set -e
    if [[ "$rc" -ne 0 ]]; then
      printf 'SSD full write failed on /dev/%s exit=%s\n' "$name" "$rc"
      return 1
    fi
  fi
  printf 'SSD full write done: %s bytes on /dev/%s\n' "$bytes" "$name"
  return 0
}

run_format() {
  local serial=$1 dev=$2 target=$3
  local log="${LOG_DIR}/${serial}.log"
  local -a cmd=(sg_format --format --size="$target" --verbose --timeout=21600)
  local -a unit_cmd=(sg_format --format --format --format --verbose --timeout=21600)
  if disk_is_ssd "$dev"; then
    cmd+=(--ip-def)
    unit_cmd+=(--ip-def)
  fi
  if [[ "$DRY_RUN" -eq 1 ]]; then
    cmd+=(--dry-run)
  fi
  {
    if ! run_sanitize "$serial" "$dev"; then
      printf '=== SG_FORMAT END UTC: %s | Serial: %s | exit=1 ===\n' \
        "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$serial"
      return 1
    fi
    printf '=== SG_FORMAT START UTC: %s | Serial: %s | Device: /dev/%s | dry_run=%s ===\n' \
      "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$serial" "$dev" "$DRY_RUN"
    if disk_is_ssd "$dev" && [[ "$DRY_RUN" -ne 1 ]]; then
      printf 'SSD full write pending\n'
    fi
    printf 'logical_block_size=%s\n' "$(tr -d '[:space:]' < "/sys/block/${dev}/queue/logical_block_size")"
    printf 'command: stdbuf -oL -eL'
    printf ' %q' "${cmd[@]}"
    printf ' %q\n' "/dev/${dev}"
    set +e
    stdbuf -oL -eL "${cmd[@]}" "/dev/${dev}"
    local rc=$?
    set -e
    # Hitachi SSDs reject the default initialization pattern with
    # "Invalid field in parameter list". Format those drives again
    # without --ip-def. The full write still fills the SSD afterwards.
    if [[ "$rc" -ne 0 && "$DRY_RUN" -ne 1 ]] && disk_is_ssd "$dev" \
      && format_log_current "$log" | grep -q 'Invalid field in parameter list'; then
      printf 'drive rejected --ip-def; formatting again without the initialization pattern\n'
      local -a retry_cmd=(sg_format --format --size="$target" --verbose --timeout=21600)
      printf 'command: stdbuf -oL -eL'
      printf ' %q' "${retry_cmd[@]}"
      printf ' %q\n' "/dev/${dev}"
      set +e
      stdbuf -oL -eL "${retry_cmd[@]}" "/dev/${dev}"
      rc=$?
      set -e
    fi
    if [[ "$rc" -ne 0 && "$DRY_RUN" -ne 1 ]] && mode_sense_not_ready "$(format_log_current "$log")"; then
      printf 'mode sense said Not Ready; sending FORMAT UNIT without changing the sector size\n'
      printf 'command: stdbuf -oL -eL'
      printf ' %q' "${unit_cmd[@]}"
      printf ' %q\n' "/dev/${dev}"
      set +e
      stdbuf -oL -eL "${unit_cmd[@]}" "/dev/${dev}"
      rc=$?
      set -e
    fi
    if [[ "$rc" -eq 0 && "$DRY_RUN" -ne 1 ]] && disk_is_ssd "$dev"; then
      if ! ssd_write_capacity "$serial" "$dev" "$log"; then
        rc=1
      fi
    fi
    printf '=== SG_FORMAT END UTC: %s | Serial: %s | exit=%s ===\n' \
      "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$serial" "$rc"
    return "$rc"
  } >> "$log" 2>&1
}

cleanup_meta() {
  [[ -t 1 ]] && tput cnorm 2>/dev/null || true
  if [[ -n "$META" && -d "$META" ]]; then
    rm -rf "$META"
  fi
}

main() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --dry-run) DRY_RUN=1 ;;
      --to-520) MODE="to520" ;;
      --to-512) MODE="to512" ;;
      -h|--help) usage; exit 0 ;;
      *) usage; exit 2 ;;
    esac
    shift
  done
  if [[ ! -x "$HDS_BIN" ]]; then
    printf 'Hard Disk Sentinel is not executable at %s\n' "$HDS_BIN" >&2
    exit 1
  fi
  if ! command -v sg_format >/dev/null 2>&1; then
    printf 'sg_format is not installed.\n' >&2
    exit 1
  fi
  if ! command -v sg_sanitize >/dev/null 2>&1 || ! command -v sg_opcodes >/dev/null 2>&1 || ! command -v sg_requests >/dev/null 2>&1; then
    printf 'sg_sanitize, sg_opcodes, and sg_requests are required for cryptographic or block erase.\n' >&2
    exit 1
  fi
  require_root

  mkdir -p /run/lock
  exec 9>"$LOCK_FILE"
  if ! flock -n 9; then
    printf 'Another process-drives run is already active.\n' >&2
    exit 1
  fi

  umask 022
  mkdir -p "$REP_DIR" "$LOG_DIR"
  publish "$REP_DIR" "$LOG_DIR"
  local ts
  ts=$(date -u +%Y-%m-%dT%H%M%SZ)
  RUN_LOG="${LOG_DIR}/run-${ts}.log"
  : > "$RUN_LOG"
  publish "$RUN_LOG"
  META=$(mktemp -d /tmp/process-drives.XXXXXX)
  trap cleanup_meta EXIT
  trap abort_run INT TERM HUP

  say "process-drives start UTC=${ts} dry_run=${DRY_RUN} mode=${MODE}"
  say "Reports: ${REP_DIR}"
  say "Logs: ${LOG_DIR}"
  gap

  collect_boot_disks
  local disk
  if [[ ${#ROOT_DISKS[@]} -eq 0 ]]; then
    say "Refusing to continue: could not identify the boot disk."
    hold_window
    exit 1
  fi
  say "Boot disks: ${!ROOT_DISKS[*]}"
  gap

  # Drives on the backplane show up one after another. Wait until no new
  # data drive appears for 30 seconds, so a drive that links late is included.
  # MegaRAID disks have a blank transport, so count the HBA's disks, not TRAN=sas.
  local prev_data=-1 data_count scan_try stable=0
  say "Waiting for data drives to finish appearing."
  for scan_try in $(seq 1 40); do
    rescan_data_hosts
    sleep 3
    data_count=$(count_visible_data_drives)
    say "Data drives visible: ${data_count}"
    if [[ "$data_count" == "$prev_data" && "$data_count" -gt 0 ]]; then
      stable=$((stable + 3))
      if [[ "$stable" -ge 30 ]]; then
        break
      fi
    else
      stable=0
      prev_data=$data_count
    fi
  done
  print_controller_warning "$data_count" "$(journalctl -k -b --no-pager -o cat 2>/dev/null || true)"
  print_missing_bays
  gap

  shopt -s nullglob
  local -a disks=()
  local path
  for path in /sys/block/sd*; do
    disks+=("$(basename "$path")")
  done
  shopt -u nullglob
  if [[ ${#disks[@]} -eq 0 ]]; then
    say "No sd disks found."
    hold_window
    exit 0
  fi
  set -f
  IFS=$'\n'
  disks=($(printf '%s\n' "${disks[@]}" | sort))
  IFS=$' \t\n'
  set +f

  local -a chosen_names=()
  local name serial model reason lbs
  for name in "${disks[@]}"; do
    serial=$(read_serial "$name")
    model=$(display_model "$name")
    reason=$(skip_reason "$name")
    printf '%s\n' "$serial" > "${META}/disk-serial-${name}"
    printf '%s\n' "$model" > "${META}/disk-model-${name}"
    if [[ -n "$reason" ]]; then
      EXCLUDED_DEVS+=("/dev/${name}")
      say "skip /dev/${name}  ${model}  ${reason}"
      continue
    fi
    if [[ -z "$serial" ]]; then
      say "missing-serial /dev/${name} ${model}; will try Hard Disk Sentinel before any format"
      printf '1\n' > "${META}/disk-need-serial-${name}"
    fi
    chosen_names+=("$name")
    lbs=$(tr -d '[:space:]' < "/sys/block/${name}/queue/logical_block_size")
    printf '%s\n' "$lbs" > "${META}/disk-lbs-${name}"
    say "select ${serial:-unknown}  ${model}  /dev/${name}  logical=${lbs}  format=$(format_size_for "$lbs")"
  done

  if [[ ${#chosen_names[@]} -eq 0 ]]; then
    case "$MODE" in
      to520) say "No 512-byte or 520-byte data drives to format to 520." ;;
      to512) say "No 512-byte or 520-byte data drives to format to 512." ;;
      *) say "No 512-byte or 520-byte data drives to process." ;;
    esac
    hold_window
    exit 0
  fi
  if [[ ${#EXCLUDED_DEVS[@]} -gt 0 ]]; then
    NODEV_JOINED=$(printf '%s,' "${EXCLUDED_DEVS[@]}")
    NODEV_JOINED=${NODEV_JOINED%,}
    NODEVS="$NODEV_JOINED"
  fi
  say "HDSentinel and sg_format will not open: ${NODEVS:-none}"
  if ! unmount_selected_disks "${chosen_names[@]}"; then
    hold_window
    exit 1
  fi
  gap

  local dev body discovered
  for name in "${chosen_names[@]}"; do
    serial=$(<"${META}/disk-serial-${name}")
    model=$(<"${META}/disk-model-${name}")
    if [[ -z "$serial" ]]; then
      body=$(mktemp "${META}/hds.XXXXXX")
      local probe_log="${LOG_DIR}/unknown-${name}.log"
      {
        local -a probe_cmd=("$HDS_BIN" -dev "/dev/${name}")
        if [[ -n "$NODEVS" ]]; then
          probe_cmd+=(-nodevs "$NODEVS")
        fi
        printf '=== SERIAL PROBE UTC: %s | Device: /dev/%s ===\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$name"
        printf 'boot/OS devices excluded from HDSentinel: %s\n' "${NODEVS:-none}"
        set +e
        LC_ALL=C "${probe_cmd[@]}" -r "$body"
        set -e
        if [[ ! -s "$body" ]]; then
          LC_ALL=C "${probe_cmd[@]}" -dump > "$body" || true
        fi
      } >> "$probe_log" 2>&1
      publish "$probe_log"
      discovered=$(extract_serial_from_report "$body" || true)
      if [[ -z "$discovered" ]]; then
        say "SKIP /dev/${name}: no serial number. Other drives continue."
        continue
      fi
      serial=$discovered
      printf '%s\n' "$serial" > "${META}/disk-serial-${name}"
      cp "$body" "${META}/prefetched-${serial}"
      say "serial-from-hdsentinel ${serial}  /dev/${name}"
    fi
    if [[ -e "${META}/model-${serial}" ]]; then
      say "SKIP duplicate serial ${serial} on /dev/${name}. Other drives continue."
      continue
    fi
    printf '%s\n' "$model" > "${META}/model-${serial}"
    printf '%s\n' "$name" > "${META}/dev-at-report-${serial}"
    apply_mode_capacity "$name"
    save_drive_facts "$name" "$serial"
    SELECTED+=("$serial")
    # Keep earlier runs in this file. The report txt is replaced; the log is not.
    touch "${LOG_DIR}/${serial}.log"
    publish "${LOG_DIR}/${serial}.log"
    note_status "$serial" "report:reading"
  done

  if [[ ${#SELECTED[@]} -eq 0 ]]; then
    say "No drive had a usable serial. Formatting nothing."
    hold_window
    exit 1
  fi

  {
    printf 'Disks from lsblk. HCTL is host:channel:target:lun. The Bay column below is the backplane slot, starting at 0.\n'
    lsblk -d -o NAME,HCTL,SIZE,MODEL,LOG-SEC,TRAN | awk 'NR==1 || $1 ~ /^sd/'
    printf '\n'
  } | tee -a "$RUN_LOG"
  gap
  draw

  for serial in "${SELECTED[@]}"; do
    dev=$(<"${META}/dev-at-report-${serial}")
    model=$(<"${META}/model-${serial}")
    body=$(mktemp "${META}/hds.XXXXXX")
    if [[ -f "${META}/prefetched-${serial}" ]]; then
      cp "${META}/prefetched-${serial}" "$body"
    else
      run_hdsentinel "$dev" "$body" "$serial"
    fi
    enrich_dell_pn "$serial" "$body"
    harvest_errors "$serial" "$body"
    if [[ ! -s "$body" ]]; then
      note_status "$serial" "report:failed"
      draw
      say "SKIP report for ${serial} (/dev/${dev}) is empty. Other drives continue."
      continue
    fi
    note_reported_capacity "$serial" "$dev" "$body"
    write_report "$serial" "$dev" "$model" "$body"
    report="${REP_DIR}/${serial}.txt"
    if [[ ! -s "$report" ]]; then
      note_status "$serial" "report:failed"
      draw
      say "SKIP report file for ${serial} was not written. Other drives continue."
      continue
    fi
    if grep -E -q 'MAC Address|IP Address|Computer Name|([0-9A-Fa-f]{2}:){5}[0-9A-Fa-f]{2}' "$report"; then
      note_status "$serial" "report:failed"
      draw
      say "SKIP report for ${serial} still contains host identity. Other drives continue."
      continue
    fi
    local excluded_dev report_bad=0
    for excluded_dev in "${EXCLUDED_DEVS[@]+"${EXCLUDED_DEVS[@]}"}"; do
      if grep -E -q "${excluded_dev}([^[:alpha:]]|$)" "$report"; then
        note_status "$serial" "report:failed"
        draw
        say "SKIP report for ${serial} still mentions boot/OS device ${excluded_dev}. Other drives continue."
        report_bad=1
        break
      fi
    done
    [[ "$report_bad" -eq 0 ]] || continue
    note_status "$serial" "report:saved"
    draw
    say "report saved ${REP_DIR}/${serial}.txt"
    sync_reports
  done

  local -a format_serials=()
  local -a format_devs=()
  local -a format_sizes=()
  local resolved resolved_reason lbs target st
  for serial in "${SELECTED[@]}"; do
    st=""
    [[ -f "${META}/status-${serial}" ]] && st=$(<"${META}/status-${serial}")
    if [[ "$st" == "report:failed" ]]; then
      say "SKIP ${serial}: report failed. Other drives continue."
      continue
    fi
    if ! resolved=$(resolve_selected_dev "$serial"); then
      note_status "$serial" "format:failed"
      say "SKIP ${serial} disappeared before format. Other drives continue."
      continue
    fi
    resolved_reason=$(skip_reason "$resolved")
    if [[ -n "$resolved_reason" ]]; then
      note_status "$serial" "format:failed"
      say "SKIP ${serial} is now /dev/${resolved} and is excluded (${resolved_reason}). Other drives continue."
      continue
    fi
    if ! unmount_data_disk "$resolved"; then
      note_status "$serial" "format:failed"
      say "SKIP could not unmount /dev/${resolved} before format. Other drives continue."
      continue
    fi
    lbs=$(tr -d '[:space:]' < "/sys/block/${resolved}/queue/logical_block_size")
    if [[ -f "${META}/report-lbs-${serial}" ]]; then
      lbs=$(tr -d '[:space:]' < "${META}/report-lbs-${serial}")
    fi
    if ! size_allowed "$lbs"; then
      note_status "$serial" "format:failed"
      say "SKIP ${serial} logical block size is ${lbs}. Other drives continue."
      continue
    fi
    target=$(format_size_for "$lbs")
    format_serials+=("$serial")
    format_devs+=("$resolved")
    format_sizes+=("$target")
    say "format-target ${serial} /dev/${resolved} logical=${lbs} format=${target}"
  done

  if [[ ${#format_serials[@]} -eq 0 ]]; then
    say "No drive was left to format."
    hold_window
    exit 1
  fi

  local i
  for i in "${!format_serials[@]}"; do
    run_format "${format_serials[$i]}" "${format_devs[$i]}" "${format_sizes[$i]}" &
    WORKER_PIDS+=("$!")
  done

  local alive pid
  while :; do
    alive=0
    for i in "${!WORKER_PIDS[@]}"; do
      pid=${WORKER_PIDS[$i]}
      if kill -0 "$pid" 2>/dev/null; then
        alive=1
      fi
      update_format_status "${format_serials[$i]}"
    done
    draw
    [[ "$alive" -eq 0 ]] && break
    sleep 1
  done

  local final=0 waited format_failed=0 err_n=0
  for pid in "${WORKER_PIDS[@]}"; do
    if ! wait "$pid"; then
      final=1
    fi
  done
  WORKER_PIDS=()
  for serial in "${SELECTED[@]}"; do
    update_format_status "$serial"
    if [[ -f "${META}/status-${serial}" && "$(<"${META}/status-${serial}")" == "format:failed" ]]; then
      format_failed=1
      final=1
    fi
    if drive_has_errors "$serial"; then
      err_n=$((err_n + 1))
      final=1
    fi
  done
  draw
  gap
  if [[ "$format_failed" -eq 0 && "$err_n" -eq 0 ]]; then
    announce "All drives are formatted and ready to pull out."
  else
    if [[ "$format_failed" -ne 0 ]]; then
      announce "Some drives failed. Do not pull a drive whose progress says failed."
    fi
    if [[ "$err_n" -gt 0 ]]; then
      if [[ "$format_failed" -eq 0 ]]; then
        announce "Formats finished. Drives with no errors are ready to pull out."
      fi
      announce "Drives that reported errors are not good."
      print_error_report
    fi
  fi
  announce "Reports: ${REP_DIR}"
  announce "Logs: ${LOG_DIR}"
  hold_window
  waited=$final
  return "$waited"
}

emit_line() {
  local plain=$1 colored=${2:-$1}
  if [[ -t 1 ]]; then
    printf '%s\n' "$colored"
  else
    printf '%s\n' "$plain"
  fi
  if [[ -n "${RUN_LOG:-}" ]]; then
    printf '%s\n' "$plain" >> "$RUN_LOG"
  fi
}

print_error_report() {
  local serial bay ts code progress message note report log color
  local -a bad=()
  while IFS=$'\t' read -r bay serial; do
    [[ -n "$serial" ]] && bad+=("$serial")
  done < <(
    for serial in "${SELECTED[@]}"; do
      drive_has_errors "$serial" || continue
      printf '%s\t%s\n' "$(meta_value "$serial" bay)" "$serial"
    done | sort -t $'\t' -k1,1n -k2,2
  )
  [[ ${#bad[@]} -gt 0 ]] || return 0
  emit_line ""
  emit_line "Drives that reported errors" $'\033[31mDrives that reported errors\033[0m'
  emit_line "These drives are not good. Read each report and each log for the full detail."
  emit_line "Uncorrectable errors and unknown errors do not stop a format. The format keeps going."
  emit_line "A hardware error, medium error, or other fatal sense stops that drive. The format cannot continue after the drive reports one."
  emit_line ""
  for serial in "${bad[@]}"; do
    report="${REP_DIR}/${serial}.txt"
    log="${LOG_DIR}/${serial}.log"
    if [[ -t 1 ]]; then
      emit_line "$(printf 'Bay %s' "$(meta_value "$serial" bay)")" \
        "$(printf '\033[37mBay %s\033[0m' "$(meta_value "$serial" bay)")"
      emit_line "$(printf 'Serial: %s' "$serial")" \
        "$(printf '\033[37mSerial: %s\033[0m' "$serial")"
    else
      emit_line "$(printf 'Bay %s' "$(meta_value "$serial" bay)")"
      emit_line "$(printf 'Serial: %s' "$serial")"
    fi
    emit_line "Health: $(meta_value "$serial" health)"
    emit_line "Model: $(meta_value "$serial" model)"
    emit_line "Capacity: $(meta_value "$serial" capacity)"
    emit_line "Interface: $(meta_value "$serial" bus)"
    emit_line "Format progress at first error: $(first_error_progress "$serial")"
    local format_progress
    format_progress=$(awk -F '\t' '$3 != "before format" && $3 != "" && $3 != "-" { print $3; exit }' "${META}/err-${serial}")
    if [[ -n "$format_progress" && "$format_progress" != "$(first_error_progress "$serial")" ]]; then
      emit_line "Format progress at first format error: ${format_progress}"
    fi
    emit_line "PWR Days: $(meta_value "$serial" pwrdays)"
    emit_line "TBW: $(meta_value "$serial" tbw)"
    emit_line "Errors:"
    while IFS=$'\t' read -r ts code progress message; do
      [[ -n "$message" ]] || continue
      if error_stops_format "$code"; then
        note="This stopped the format."
        color=$'\033[31m'
      else
        note="The format was allowed to continue."
        color=$'\033[33m'
      fi
      emit_line "  ${ts}  ${code}  progress ${progress}" \
        "$(printf '%s  %s  %s  progress %s\033[0m' "$color" "$ts" "$code" "$progress")"
      emit_line "    ${message}" \
        "$(printf '%s    %s\033[0m' "$color" "$message")"
      emit_line "    ${note}" \
        "$(printf '%s    %s\033[0m' "$color" "$note")"
    done < "${META}/err-${serial}"
    emit_line "Read the report and the log for the full detail."
    emit_line "Report: ${report}"
    emit_line "Log: ${log}"
    emit_line ""
  done
}

if [[ "${DRIVE_PROCESS_SOURCE_ONLY:-}" != 1 ]]; then
  main "$@"
fi
