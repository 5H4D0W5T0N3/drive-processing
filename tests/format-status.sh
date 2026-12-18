#!/usr/bin/env bash
# Progress must follow the latest format in a log that older runs left binary.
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
mkdir -p "$LOG_DIR" "$META"
: > "$RUN_LOG"

serial=TESTDRIVE
log="${LOG_DIR}/${serial}.log"
{
  printf '%s\n' '=== SG_FORMAT START old ==='
  printf '%s\n' 'Format unit in progress, 70.00% done'
  printf '\0\0\0\0'
  printf '%s\n' 'Sense key: Hardware Error'
  printf '%s\n' 'Additional sense: Internal target failure'
  printf '%s\n' 'FORMAT UNIT Complete'
  printf '%s\n' '=== SG_FORMAT END UTC: 2026-12-10T00:00:00Z | Serial: TESTDRIVE | exit=0 ==='
  printf '%s\n' '=== REPORT START UTC: 2026-12-18T17:35:00Z | Serial: TESTDRIVE | Device: /dev/sdm ==='
  printf '%s\n' '=== SG_FORMAT START UTC: 2026-12-18T17:40:19Z | Serial: TESTDRIVE | Device: /dev/sdm | dry_run=0 ==='
  printf '%s\n' 'Format unit in progress, 1.70% done'
} > "$log"

if grep -E '1\.70%' "$log" 2>/dev/null | grep -q '1.70'; then
  printf 'plain grep showed the progress line after the NUL\n' >&2
  exit 1
fi

update_format_status "$serial"
[[ "$(<"${META}/status-${serial}")" == "format:1.70%" ]]
[[ "$(format_status "$(<"${META}/status-${serial}")")" == "1.70%" ]]

if format_sense_failed "$log"; then
  printf 'an old hardware sense failed the new format\n' >&2
  exit 1
fi

printf '%s\n' 'FORMAT UNIT Complete' >> "$log"
update_format_status "$serial"
[[ "$(<"${META}/status-${serial}")" == "format:complete" ]]
if [[ -f "${META}/err-${serial}" ]] && grep -q 'HARDWARE-ERROR' "${META}/err-${serial}"; then
  printf 'an old hardware sense was charged to this format\n' >&2
  exit 1
fi

pending="${LOG_DIR}/PENDING.log"
{
  printf '%s\n' '=== REPORT START UTC: 2026-12-10T00:00:00Z | Serial: PENDING ==='
  printf '%s\n' '=== SG_FORMAT START old ==='
  printf '%s\n' 'FORMAT UNIT Complete'
  printf '%s\n' '=== REPORT START UTC: 2026-12-18T17:35:00Z | Serial: PENDING ==='
  printf '%s\n' 'Health       : 100 %'
} > "$pending"
update_format_status PENDING
if [[ -f "${META}/status-PENDING" && "$(<"${META}/status-PENDING")" == "format:complete" ]]; then
  printf 'the previous run showed complete before this format started\n' >&2
  exit 1
fi

printf '%s\n' '=== SG_FORMAT START bad ===' >> "$log"
printf '%s\n' 'Sense key: Medium Error' >> "$log"
printf '%s\n' 'FORMAT UNIT Complete' >> "$log"
update_format_status "$serial"
[[ "$(<"${META}/status-${serial}")" == "format:failed" ]]

body="${root}/unknown.txt"
printf '%s\n' '    Health  . . . . . . . . . . . . . . . . . . . . . : ? (Unknown)' > "$body"
enrich_dell_pn "UNKNOWN" "$body"
harvest_errors "UNKNOWN"
[[ "$(<"${META}/health-UNKNOWN")" == "Unknown" ]]
grep -q $'UNKNOWN\tbefore format\tHealth Unknown' "${META}/err-UNKNOWN"

body="${root}/excellent.txt"
printf '%s\n' '    Health  . . . . . . . . . . . . . . . . . . . . . : #################### 100 % (Excellent)' > "$body"
printf '%s\n' '    Lifetime Writes . . . . . . . . . . . . . . . . . : 3.64 TB' >> "$body"
printf '%s\n' '    Power On Time . . . . . . . . . . . . . . . . . . : 2619 days, 16 hours' >> "$body"
enrich_dell_pn "$serial" "$body"
[[ "$(<"${META}/health-${serial}")" == "100% Excellent" ]]
[[ "$(<"${META}/tbw-${serial}")" == "3.64" ]]
[[ "$(<"${META}/pwrdays-${serial}")" == "2619" ]]

printf '%s\n' '    Health  . . . . . . . . . . . . . . . . . . . . . : ###################- 94 % (Excellent)' > "${root}/worn.txt"
enrich_dell_pn "WORN" "${root}/worn.txt"
harvest_errors "WORN"
[[ "$(<"${META}/health-WORN")" == "94% Excellent" ]]
if drive_has_errors "WORN"; then
  printf '94%% Excellent was treated as a drive error\n' >&2
  exit 1
fi

[[ "$(progress_text format:complete 0 1)" == "Ready to Remove" ]]
[[ "$(progress_text format:complete 1 1)" == "complete, has errors" ]]
[[ "$(progress_text format:complete 0 0)" == "complete" ]]
[[ "$(progress_text 'format:12.50%' 0 1)" == "12.50%" ]]
FAKE_UPLOADED="AAA,BBB"
report_uploaded AAA
if report_uploaded CCC; then
  printf 'a missing upload was treated as uploaded\n' >&2
  exit 1
fi

printf 'ok\n'
