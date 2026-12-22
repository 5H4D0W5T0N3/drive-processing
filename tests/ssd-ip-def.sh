#!/usr/bin/env bash
# Some SSDs reject the default initialization pattern. The format must still
# finish at the requested sector size when that happens.
set -euo pipefail
cd "$(dirname "$0")/.."

export DRIVE_PROCESS_SOURCE_ONLY=1
# shellcheck disable=SC1091
source "./Process mix of 512 to 512 and 520 to 520 byte drives.sh"

root=$(mktemp -d)
trap 'rm -rf "$root"' EXIT
export LOG_DIR="$root/logs"
export META="$root/meta"
export RUN_LOG="$root/run.log"
export DRY_RUN=0
export SYS_ROOT="$root/sys"
mkdir -p "$LOG_DIR" "$META" "$root/bin" "$SYS_ROOT/block/sdz/queue"
: > "$RUN_LOG"
printf '0\n' > "$SYS_ROOT/block/sdz/queue/rotational"
printf '512\n' > "$SYS_ROOT/block/sdz/queue/logical_block_size"
printf '1000\n' > "$SYS_ROOT/block/sdz/size"

# disk_is_ssd reads the live /sys tree, and sdz is not a real disk.
disk_is_ssd() {
  [[ "$1" == "sdz" ]]
}

# Do not write a real disk if this fake name is reused.
ssd_write_capacity() {
  printf 'SSD full write done: stub\n'
  return 0
}

cat > "$root/bin/sg_opcodes" << 'EOF'
#!/usr/bin/env bash
printf '%s\n' '  Format unit                           04h'
EOF
cat > "$root/bin/sg_requests" << 'EOF'
#!/usr/bin/env bash
printf '%s\n' 'Sense key: No Sense'
exit 0
EOF
cat > "$root/bin/sg_format" << 'EOF'
#!/usr/bin/env bash
printf 'format-args:'
printf ' %s' "$@"
printf '\n'
for arg in "$@"; do
  if [[ "$arg" == "--ip-def" ]]; then
    printf '%s\n' 'Sense key: Illegal Request'
    printf '%s\n' 'Additional sense: Invalid field in parameter list'
    printf '%s\n' 'FORMAT UNIT failed'
    exit 19
  fi
done
printf '%s\n' 'FORMAT UNIT Complete'
exit 0
EOF
chmod 755 "$root/bin/"*
export PATH="$root/bin:$PATH"

serial=IPDEFSSD
: > "${LOG_DIR}/${serial}.log"
set +e
( run_format "$serial" sdz 512 )
rc=$?
set -e
log=$(tr -d '\000' < "${LOG_DIR}/${serial}.log")
if [[ "$rc" -ne 0 ]]; then
  printf 'SSD format failed after the drive rejected --ip-def\n' >&2
  printf '%s\n' "$log" >&2
  exit 1
fi
if ! printf '%s\n' "$log" | grep -q 'FORMAT UNIT Complete'; then
  printf 'SSD format did not finish after retrying without --ip-def\n' >&2
  printf '%s\n' "$log" >&2
  exit 1
fi
if ! printf '%s\n' "$log" | grep -q -- '--size=512'; then
  printf 'SSD format retry did not keep the 512-byte size\n' >&2
  exit 1
fi
if format_sense_failed "${LOG_DIR}/${serial}.log"; then
  printf 'the rejected initialization pattern was kept as a format failure\n' >&2
  exit 1
fi
harvest_errors "$serial"
if drive_has_errors "$serial"; then
  printf 'the rejected initialization pattern was kept as a drive error\n' >&2
  cat "${META}/err-${serial}" >&2
  exit 1
fi

printf 'ok\n'
