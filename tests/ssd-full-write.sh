#!/usr/bin/env bash
# An SSD full write must cover the leftover bytes after the last 16 MiB block.
# dd reports "No space left on device" if it asks for a whole extra block.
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
export SYS_ROOT="$root/sys"
mkdir -p "$LOG_DIR" "$META" "$root/bin" "$SYS_ROOT/block/sdz/queue" "$SYS_ROOT/block/sdz/device"
: > "$RUN_LOG"
# 16 MiB plus 4096 bytes: one full block and a short tail.
printf '32776\n' > "$SYS_ROOT/block/sdz/size"
printf '0\n' > "$SYS_ROOT/block/sdz/queue/rotational"

cat > "$root/bin/dd" << 'EOF'
#!/usr/bin/env bash
printf 'dd-args:' >> "${DD_LOG}"
printf ' %s' "$@" >> "${DD_LOG}"
printf '\n' >> "${DD_LOG}"
# A write with no count asks for one block past the end of the disk.
has_count=0
for arg in "$@"; do
  [[ "$arg" == count=* ]] && has_count=1
done
if [[ "$has_count" -eq 0 ]]; then
  printf '%s\n' 'dd: error writing: No space left on device' >&2
  exit 1
fi
exit 0
EOF
chmod 755 "$root/bin/dd"
export PATH="$root/bin:$PATH"
export DD_LOG="$root/dd.log"
: > "$DD_LOG"

set +e
( ssd_write_capacity TAILWRITE sdz "$root/write.log" ) > "$root/write.out" 2>&1
rc=$?
set -e
if [[ "$rc" -ne 0 ]]; then
  printf 'SSD full write failed when the capacity was not a multiple of 16 MiB\n' >&2
  cat "$DD_LOG" >&2 || true
  cat "$root/write.out" >&2 || true
  exit 1
fi
if ! grep -q 'count=' "$DD_LOG"; then
  printf 'SSD full write did not limit dd to the blocks that fit\n' >&2
  cat "$DD_LOG" >&2
  exit 1
fi
if ! grep -q 'SSD full write done' "$root/write.out"; then
  printf 'SSD full write did not report that the whole capacity was written\n' >&2
  cat "$root/write.out" >&2 || true
  exit 1
fi

printf 'ok\n'
