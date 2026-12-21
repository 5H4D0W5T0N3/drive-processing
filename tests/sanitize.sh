#!/usr/bin/env bash
# A drive that can cryptographic-erase or block-erase is sanitized before the
# 512/520 format. The table shows that erase while it is running.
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
mkdir -p "$LOG_DIR" "$META" "$root/bin"
: > "$RUN_LOG"

crypto_ops=$'  Sanitize [block erase]                48h    2\n  Sanitize [cryptographic erase]      48h    3\n'
block_ops=$'  Sanitize [block erase]                48h    2\n'
none_ops=$'  Format unit                           04h\n  Write                                 2ah\n'

[[ "$(sanitize_method_from_opcodes "$crypto_ops")" == "crypto" ]]
[[ "$(sanitize_method_from_opcodes "$block_ops")" == "block" ]]
[[ "$(sanitize_method_from_opcodes "$none_ops")" == "none" ]]

[[ "$(format_status 'format:crypto 12.50%')" == "crypto 12.50%" ]]
[[ "$(format_status 'format:block 3.00%')" == "block 3.00%" ]]
[[ "$(progress_text 'format:crypto 12.50%' 0 1)" == "crypto 12.50%" ]]
[[ "$(progress_text format:complete 0 1)" == "Ready to Remove" ]]

serial=SANCRYPTO
log="${LOG_DIR}/${serial}.log"
{
  printf '%s\n' '=== REPORT START UTC: 2026-12-21T16:00:00Z | Serial: SANCRYPTO ==='
  printf '%s\n' '=== SG_SANITIZE START UTC: 2026-12-21T16:01:00Z | Serial: SANCRYPTO | method=crypto ==='
  printf '%s\n' 'Sanitize crypto in progress, 12.50% done'
} > "$log"
update_format_status "$serial"
[[ "$(<"${META}/status-${serial}")" == "format:crypto 12.50%" ]]
[[ "$(progress_label "$(<"${META}/status-${serial}")" "$serial")" == "crypto 12.50%" ]]

printf '%s\n' '=== SG_SANITIZE END UTC: 2026-12-21T16:01:20Z | Serial: SANCRYPTO | exit=0 ===' >> "$log"
printf '%s\n' '=== SG_FORMAT START UTC: 2026-12-21T16:01:21Z | Serial: SANCRYPTO ===' >> "$log"
printf '%s\n' 'Format unit in progress, 4.00% done' >> "$log"
update_format_status "$serial"
[[ "$(<"${META}/status-${serial}")" == "format:4.00%" ]]

fail="${LOG_DIR}/SANFAIL.log"
{
  printf '%s\n' '=== REPORT START UTC: 2026-12-21T16:00:00Z | Serial: SANFAIL ==='
  printf '%s\n' '=== SG_SANITIZE START UTC: 2026-12-21T16:01:00Z | Serial: SANFAIL | method=block ==='
  printf '%s\n' 'Sanitize block failed'
  printf '%s\n' '=== SG_SANITIZE END UTC: 2026-12-21T16:01:05Z | Serial: SANFAIL | exit=1 ==='
} > "$fail"
update_format_status SANFAIL
[[ "$(<"${META}/status-SANFAIL")" == "format:failed" ]]

# Fake sg_* tools so a dry-run format records sanitize-before-format without
# touching a real disk.
cat > "$root/bin/sg_opcodes" << 'EOF'
#!/usr/bin/env bash
printf '%s\n' '  Sanitize [cryptographic erase]      48h    3'
EOF
cat > "$root/bin/sg_sanitize" << 'EOF'
#!/usr/bin/env bash
printf 'sanitize-args:'
printf ' %s' "$@"
printf '\n'
exit 0
EOF
cat > "$root/bin/sg_format" << 'EOF'
#!/usr/bin/env bash
printf 'format-args:'
printf ' %s' "$@"
printf '\n'
printf '%s\n' 'FORMAT UNIT Complete'
exit 0
EOF
cat > "$root/bin/sg_requests" << 'EOF'
#!/usr/bin/env bash
printf '%s\n' 'Sense key: No Sense'
exit 0
EOF
chmod 755 "$root/bin/"*

if [[ -b /dev/sda ]]; then
  export PATH="$root/bin:$PATH"
  export DRY_RUN=1
  mkdir -p "$root/sys/block/sda/queue"
  printf '0\n' > "$root/sys/block/sda/queue/rotational"
  : > "${LOG_DIR}/ORDER.log"
  set +e
  ( run_format ORDER sda 512 )
  fmt_rc=$?
  set -e
  [[ "$fmt_rc" -eq 0 ]]
  order=$(tr -d '\000' < "${LOG_DIR}/ORDER.log")
  printf '%s\n' "$order" | grep -q 'SG_SANITIZE START'
  printf '%s\n' "$order" | grep -q -- '--crypto'
  printf '%s\n' "$order" | grep -q 'SG_FORMAT START'
  python3 - "$order" << 'PY'
import sys
text = sys.argv[1]
san = text.find("SG_SANITIZE START")
fmt = text.find("SG_FORMAT START")
if san < 0 or fmt < 0 or not san < fmt:
    raise SystemExit("sanitize did not start before the format")
PY
fi

printf 'ok\n'
