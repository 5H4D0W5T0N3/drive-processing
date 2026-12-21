#!/usr/bin/env bash
# A drive with no Linux serial is still found from the device saved at report
# time. One missing drive must not hide the others.
set -euo pipefail
cd "$(dirname "$0")/.."

export DRIVE_PROCESS_SOURCE_ONLY=1
# shellcheck disable=SC1091
source "./Process mix of 512 to 512 and 520 to 520 byte drives.sh"

root=$(mktemp -d)
trap 'rm -rf "$root"' EXIT
export META="$root/meta"
mkdir -p "$META"

if [[ -b /dev/sdq ]]; then
  linux_serial=$(read_serial sdq)
  if [[ -z "$linux_serial" ]]; then
    if find_dev_by_serial S0N41CLF >/dev/null; then
      printf 'find_dev_by_serial unexpectedly saw a Linux serial on sdq\n' >&2
      exit 1
    fi
    printf '%s\n' sdq > "${META}/dev-at-report-S0N41CLF"
    printf '%s\n' "$(display_model sdq)" > "${META}/model-S0N41CLF"
    printf '%s\n' "$(drive_bay sdq)" > "${META}/bay-S0N41CLF"
    resolved=$(resolve_selected_dev S0N41CLF)
    [[ "$resolved" == "sdq" ]]
  fi
fi

printf '%s\n' missingdisk > "${META}/dev-at-report-GONE"
printf '%s\n' 'NO SUCH MODEL' > "${META}/model-GONE"
printf '%s\n' 99 > "${META}/bay-GONE"
if resolve_selected_dev GONE >/dev/null; then
  printf 'a vanished drive was resolved\n' >&2
  exit 1
fi

printf 'ok\n'
