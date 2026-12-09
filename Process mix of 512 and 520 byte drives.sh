#!/usr/bin/env bash
# Save a Hard Disk Sentinel report for each data drive, one at a time, then
# format those drives in parallel.
#   default: 512-byte drives stay 512, 520-byte drives stay 520
#   --to-520: 512-byte drives are reformatted to 520-byte sectors
#   --to-512: 520-byte drives are reformatted to 512-byte sectors
# The BOSS card (PCI 1b4b:9230) and the disk Linux booted from are never opened.
# A double-click from the file manager is not root and may have no terminal.
if [[ "${EUID}" -ne 0 ]]; then
  if [[ -t 1 ]]; then
    exec sudo -- "$0" "$@"
  elif command -v x-terminal-emulator >/dev/null 2>&1; then
    exec x-terminal-emulator -e sudo -- "$0" "$@"
  fi
fi
set -euo pipefail
export LC_ALL=C
cd /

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
declare -A ROOT_BDFS=()
NODEVS=""

usage() {
  printf 'Usage: sudo %s [--to-520 | --to-512] [--dry-run]\n' "$0" >&2
  printf '  default    report, then format 512-byte drives at 512 and 520-byte drives at 520\n' >&2
  printf '  --to-520   report, then reformat every 512-byte data drive to 520-byte sectors\n' >&2
  printf '  --to-512   report, then reformat every 520-byte data drive to 512-byte sectors\n' >&2
  printf '  --dry-run  write the reports, then run sg_format --dry-run --format\n' >&2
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
    printf '\nPress Enter to close this window.\n'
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
  if [[ ! -r "$f" ]]; then
    printf ''
    return 0
  fi
  len=$(od -An -tu1 -N4 "$f" | awk '{print $4}')
  if [[ "$len" =~ ^[0-9]+$ && "$len" -gt 0 && "$len" -le 64 ]]; then
    ser=$(dd if="$f" bs=1 skip=4 count="$len" 2>/dev/null | tr -cd 'A-Za-z0-9._-' || true)
  else
    ser=$(tr -cd 'A-Za-z0-9._-' < "$f" || true)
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

collect_boot_disks() {
  local line name pk type mnt ptype pflags disk system target src pkname base ctrl bdf
  while IFS= read -r line; do
    name=$(field NAME "$line")
    pk=$(field PKNAME "$line")
    type=$(field TYPE "$line")
    mnt=$(field MOUNTPOINT "$line")
    ptype=${line:+$(field PARTTYPE "$line")}
    pflags=$(field PARTFLAGS "$line")
    ptype=${ptype,,}
    pflags=${pflags,,}
    disk=""
    if [[ "$type" == "disk" ]]; then
      disk=$name
    elif [[ -n "$pk" ]]; then
      disk=$pk
    fi
    [[ "$disk" == sd* ]] || continue
    system=0
    case "$mnt" in
      /|/boot|/boot/*|/usr|/usr/*|/var|/var/*) system=1 ;;
    esac
    if [[ "$system" -eq 1 || "$ptype" == "$ESP_GUID" || "$ptype" == "$BIOS_BOOT_GUID" || "$pflags" == *esp* || "$pflags" == *boot* ]]; then
      ROOT_DISKS["$disk"]=1
    fi
  done < <(lsblk -P -o NAME,PKNAME,TYPE,MOUNTPOINT,PARTTYPE,PARTFLAGS)

  for target in / /boot /boot/efi; do
    src=$(findmnt -no SOURCE "$target" 2>/dev/null || true)
    [[ -z "$src" ]] && continue
    pkname=$(lsblk -no PKNAME "$src" 2>/dev/null | awk 'NF {print; exit}' || true)
    if [[ -n "$pkname" ]]; then
      ROOT_DISKS["$pkname"]=1
    else
      base=${src##*/}
      if [[ -e "/sys/block/${base}" ]]; then
        ROOT_DISKS["$base"]=1
      fi
    fi
  done

  for disk in "${!ROOT_DISKS[@]}"; do
    if ctrl=$(read_controller "$disk"); then
      bdf=${ctrl##* }
      ROOT_BDFS["$bdf"]=1
    fi
  done
}

skip_reason() {
  local name=$1
  local ctrl id bdf lbs rem joined="" reason
  local -a reasons=()
  if ! ctrl=$(read_controller "$name"); then
    printf 'no-storage-controller'
    return 0
  fi
  id=${ctrl%% *}
  bdf=${ctrl##* }
  if [[ "$id" == "$BOSS_ID" ]]; then
    reasons+=("boss-controller ${BOSS_ID}")
  fi
  if [[ -n "${ROOT_DISKS[$name]:-}" ]]; then
    reasons+=("boot-disk")
  fi
  if [[ -n "${ROOT_BDFS[$bdf]:-}" ]]; then
    reasons+=("same-controller-as-boot ${bdf}")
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
  case "$MODE" in
    to520) [[ "$lbs" == "512" ]] ;;
    to512) [[ "$lbs" == "520" ]] ;;
    *) [[ "$lbs" == "512" || "$lbs" == "520" ]] ;;
  esac
}

format_size_for() {
  local lbs=$1
  case "$MODE" in
    to520) printf '520' ;;
    to512) printf '512' ;;
    *) printf '%s' "$lbs" ;;
  esac
}

drive_bay() {
  local name=$1 hctl
  hctl=$(lsblk -dn -o HCTL "/dev/${name}" 2>/dev/null | awk 'NF {print; exit}')
  if [[ "$hctl" =~ ^1:0:([0-9]+):[0-9]+$ ]]; then
    printf '%s' "${BASH_REMATCH[1]}"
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
  size=$(lsblk -dn -o SIZE "/dev/${name}" 2>/dev/null | awk 'NF {print; exit}')
  printf '%s' "${size:--}"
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
    /Health/ && /%/ {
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

body_has_serial() {
  local file=$1 serial=$2
  local body want short
  body=$(normalize_alnum < "$file")
  want=$(printf '%s' "$serial" | normalize_alnum)
  [[ -n "$want" && "$body" == *"$want"* ]] && return 0
  # HDSentinel often prints only the first 8 characters of a longer disk serial.
  if [[ ${#want} -gt 8 ]]; then
    short=${want:0:8}
    [[ "$body" == *"$short"* ]] && return 0
  fi
  return 1
}

# Drop the host machine's identity and every boot/OS disk from a HDSentinel
# report. The drive being processed keeps its own serial; that is the file name.
sanitize_report_body() {
  local src=$1 serial=$2 dest=$3
  local excluded="" dev
  for dev in "${EXCLUDED_DEVS[@]+"${EXCLUDED_DEVS[@]}"}"; do
    excluded+="${dev}"$'\n'
  done
  awk -v serial="$serial" -v excluded="$excluded" '
    function flush_disk() {
      if (disk != "" && index(disk, serial) > 0) {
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

status_row() {
  local serial=$1 st now to
  st=$(<"${META}/status-${serial}")
  now=$(meta_value "$serial" now)
  to=$(meta_value "$serial" to)
  printf '%s\x1f' \
    "$(meta_value "$serial" bay)" \
    "$serial" \
    "${now} --> ${to}" \
    "$(report_written "$st")" \
    "$(format_status "$st")" \
    "$(meta_value "$serial" health)" \
    "$(meta_value "$serial" pn)" \
    "$(meta_value "$serial" model)" \
    "$(meta_value "$serial" capacity)" \
    "$(meta_value "$serial" bus)" \
    "$(meta_value "$serial" speed)" \
    "$(meta_value "$serial" rpm)" \
    "$(meta_value "$serial" tbw)" \
    "$(meta_value "$serial" pwrdays)"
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

draw() {
  local -a headers=(
    Bay Serial Sector Report Progress Health PN Model Capacity
    Interface Speed RPM TBW "PWR Days"
  )
  local serial line prev new_lines=0 i width rule cells_line
  local -a widths=()
  local -a lines=()
  for i in "${!headers[@]}"; do
    widths[$i]=${#headers[$i]}
  done
  local -a cells=()
  local IFS
  for serial in "${SELECTED[@]}"; do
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
  render_row() {
    local -a cells=("$@")
    local i out=""
    for i in "${!cells[@]}"; do
      [[ "$i" -gt 0 ]] && out+="  "
      out+=$(printf '%-*s' "${widths[$i]}" "${cells[$i]}")
    done
    printf '%s' "$out"
  }
  local rendered_header rendered_rule
  rendered_header=$(render_row "${headers[@]}")
  rendered_rule=$(printf '%*s' "${#rendered_header}" '' | tr ' ' '-')
  if [[ -t 1 && "$STATUS_LINES" -gt 0 ]]; then
    printf '\033[%dA' "$STATUS_LINES"
  fi
  if [[ -t 1 ]]; then
    printf '\033[2K%s\n' "$rendered_header"
    printf '\033[2K%s\n' "$rendered_rule"
    new_lines=2
  fi
  local row_index=0 row_count=${#SELECTED[@]}
  for serial in "${SELECTED[@]}"; do
    IFS=$'\x1f'
    read -r -a cells <<< "$(status_row "$serial")"
    IFS=$' \t\n'
    if [[ ${#cells[@]} -gt 0 && -z "${cells[-1]}" ]]; then
      unset 'cells[-1]'
    fi
    cells_line=$(render_row "${cells[@]}")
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
    if [[ -n "$ser" && "$ser" == "$want" ]]; then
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

update_format_status() {
  local serial=$1
  local log="${LOG_DIR}/${serial}.log"
  local line="" pct="" rc=""
  [[ -f "$log" ]] || return 0
  line=$(grep -E 'SG_FORMAT START|commence in|in progress,|FORMAT UNIT Complete|FORMAT UNIT failed|SG_FORMAT END' "$log" 2>/dev/null | tail -n 1 || true)
  case "$line" in
    *"SG_FORMAT END"*)
      rc=$(sed -n 's/.*exit=\([0-9][0-9]*\).*/\1/p' <<<"$line")
      if [[ "$rc" == "0" ]]; then
        if [[ "$DRY_RUN" -eq 1 ]]; then
          note_status "$serial" "format:dry-run"
        else
          note_status "$serial" "format:complete"
        fi
      else
        note_status "$serial" "format:failed"
      fi
      ;;
    *"FORMAT UNIT Complete"*)
      note_status "$serial" "format:complete"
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

run_format() {
  local serial=$1 dev=$2 target=$3
  local log="${LOG_DIR}/${serial}.log"
  local -a cmd=(sg_format --format --size="$target" --verbose --timeout=21600)
  if [[ "$DRY_RUN" -eq 1 ]]; then
    cmd+=(--dry-run)
  fi
  {
    printf '=== SG_FORMAT START UTC: %s | Serial: %s | Device: /dev/%s | dry_run=%s ===\n' \
      "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$serial" "$dev" "$DRY_RUN"
    printf 'logical_block_size=%s\n' "$(tr -d '[:space:]' < "/sys/block/${dev}/queue/logical_block_size")"
    printf 'command: stdbuf -oL -eL'
    printf ' %q' "${cmd[@]}"
    printf ' %q\n' "/dev/${dev}"
    set +e
    stdbuf -oL -eL "${cmd[@]}" "/dev/${dev}"
    local rc=$?
    set -e
    printf '=== SG_FORMAT END UTC: %s | Serial: %s | exit=%s ===\n' \
      "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$serial" "$rc"
    exit "$rc"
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
  say "Boot controllers: ${!ROOT_BDFS[*]}"
  gap

  # Drives on the backplane show up one after another. Wait until no new
  # SAS drive appears for 30 seconds, so a drive that links late is included.
  local prev_sas=-1 sas_count scan_try stable=0
  say "Waiting for SAS drives to finish appearing."
  for scan_try in $(seq 1 40); do
    if [[ -w /sys/class/scsi_host/host1/scan ]]; then
      echo "- - -" > /sys/class/scsi_host/host1/scan || true
    fi
    sleep 3
    sas_count=$(lsblk -dn -o NAME,TRAN | awk '$2=="sas" { n++ } END { print n+0 }')
    say "SAS drives visible: ${sas_count}"
    if [[ "$sas_count" == "$prev_sas" && "$sas_count" -gt 0 ]]; then
      stable=$((stable + 3))
      if [[ "$stable" -ge 30 ]]; then
        break
      fi
    else
      stable=0
      prev_sas=$sas_count
    fi
  done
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
      to520) say "No 512-byte data drives to reformat to 520." ;;
      to512) say "No 520-byte data drives to reformat to 512." ;;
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
  gap

  local dev body discovered report_ok=1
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
        say "FAIL /dev/${name}: no serial number. Formatting nothing."
        report_ok=0
        continue
      fi
      serial=$discovered
      printf '%s\n' "$serial" > "${META}/disk-serial-${name}"
      cp "$body" "${META}/prefetched-${serial}"
      say "serial-from-hdsentinel ${serial}  /dev/${name}"
    fi
    if [[ -e "${META}/model-${serial}" ]]; then
      say "FAIL duplicate serial ${serial}. Formatting nothing."
      report_ok=0
      continue
    fi
    printf '%s\n' "$model" > "${META}/model-${serial}"
    printf '%s\n' "$name" > "${META}/dev-at-report-${serial}"
    save_drive_facts "$name" "$serial"
    SELECTED+=("$serial")
    : > "${LOG_DIR}/${serial}.log"
    publish "${LOG_DIR}/${serial}.log"
    note_status "$serial" "report:reading"
  done

  if [[ "$report_ok" -ne 1 || ${#SELECTED[@]} -ne ${#chosen_names[@]} ]]; then
    say "FAIL: a selected drive has no usable serial. Formatting nothing."
    hold_window
    exit 1
  fi

  {
    printf 'Disks from lsblk. HCTL is host:channel:bay:lun. Bay is the slot on the backplane.\n'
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
    if [[ ! -s "$body" ]] || ! body_has_serial "$body" "$serial"; then
      note_status "$serial" "report:failed"
      draw
      say "FAIL report for ${serial} (/dev/${dev}) is empty or does not contain that serial. Formatting nothing."
      report_ok=0
      break
    fi
    lbs=$(tr -d '[:space:]' < "/sys/block/${dev}/queue/logical_block_size")
    write_report "$serial" "$dev" "$model" "$body" "$lbs" "$(format_size_for "$lbs")"
    report="${REP_DIR}/${serial}.txt"
    if ! body_has_serial "$report" "$serial"; then
      note_status "$serial" "report:failed"
      draw
      say "FAIL sanitized report for ${serial} lost the drive serial. Formatting nothing."
      report_ok=0
      break
    fi
    if grep -E -q 'MAC Address|IP Address|Computer Name|([0-9A-Fa-f]{2}:){5}[0-9A-Fa-f]{2}' "$report"; then
      note_status "$serial" "report:failed"
      draw
      say "FAIL report for ${serial} still contains host identity. Formatting nothing."
      report_ok=0
      break
    fi
    local excluded_dev
    for excluded_dev in "${EXCLUDED_DEVS[@]+"${EXCLUDED_DEVS[@]}"}"; do
      if grep -E -q "${excluded_dev}([^[:alpha:]]|$)" "$report"; then
        note_status "$serial" "report:failed"
        draw
        say "FAIL report for ${serial} still mentions boot/OS device ${excluded_dev}. Formatting nothing."
        report_ok=0
        break
      fi
    done
    [[ "$report_ok" -eq 1 ]] || break
    note_status "$serial" "report:saved"
    draw
    say "report saved ${REP_DIR}/${serial}.txt"
    sync_reports
  done

  if [[ "$report_ok" -ne 1 ]]; then
    hold_window
    exit 1
  fi

  local -a format_devs=()
  local -a format_sizes=()
  local resolved resolved_reason lbs target
  for serial in "${SELECTED[@]}"; do
    if ! resolved=$(find_dev_by_serial "$serial"); then
      say "FAIL ${serial} disappeared before format. Formatting nothing."
      hold_window
      exit 1
    fi
    resolved_reason=$(skip_reason "$resolved")
    if [[ -n "$resolved_reason" ]]; then
      say "FAIL ${serial} is now /dev/${resolved} and is excluded (${resolved_reason}). Formatting nothing."
      hold_window
      exit 1
    fi
    lbs=$(tr -d '[:space:]' < "/sys/block/${resolved}/queue/logical_block_size")
    if ! size_allowed "$lbs"; then
      say "FAIL ${serial} logical block size is ${lbs}. Formatting nothing."
      hold_window
      exit 1
    fi
    target=$(format_size_for "$lbs")
    format_devs+=("$resolved")
    format_sizes+=("$target")
    say "format-target ${serial} /dev/${resolved} logical=${lbs} format=${target}"
  done

  local i
  for i in "${!SELECTED[@]}"; do
    run_format "${SELECTED[$i]}" "${format_devs[$i]}" "${format_sizes[$i]}" &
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
      update_format_status "${SELECTED[$i]}"
    done
    draw
    [[ "$alive" -eq 0 ]] && break
    sleep 1
  done

  local final=0 waited
  for pid in "${WORKER_PIDS[@]}"; do
    if ! wait "$pid"; then
      final=1
    fi
  done
  WORKER_PIDS=()
  for serial in "${SELECTED[@]}"; do
    update_format_status "$serial"
  done
  draw
  gap
  if [[ "$final" -eq 0 ]]; then
    announce "All drives are formatted and ready to pull out."
    announce "Reports: ${REP_DIR}"
    announce "Logs: ${LOG_DIR}"
  else
    announce "Some drives failed. Do not pull a drive whose progress says failed."
    announce "Logs: ${LOG_DIR}"
  fi
  hold_window
  waited=$final
  return "$waited"
}

main "$@"
