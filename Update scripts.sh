#!/usr/bin/env bash
# Wait until a format finishes, then pull the latest scripts from GitHub.
set -euo pipefail
self=$(readlink -f "$0")

if [[ ! -t 1 ]]; then
  if command -v xfce4-terminal >/dev/null 2>&1; then
    exec xfce4-terminal --maximize --hide-menubar --title="Update scripts" \
      -e "bash -lc $(printf '%q' "bash $(printf '%q' "$self"); printf '\\n'; exec bash -l")"
  fi
  exec x-terminal-emulator -e "bash -lc $(printf '%q' "bash $(printf '%q' "$self"); printf '\\n'; exec bash -l")"
fi

cd "$(dirname "$self")"
lock=/run/lock/process-drives.lock
if [[ -e "$lock" ]]; then
  exec 9<"$lock"
  while ! flock -n 9; do
    printf 'A format is running. Waiting until it finishes.\n'
    sleep 5
  done
fi

printf 'Pulling the latest scripts.\n'
if git remote get-url github >/dev/null 2>&1; then
  pull=(git pull --ff-only github main)
else
  pull=(git pull --ff-only origin main)
fi
if GIT_TERMINAL_PROMPT=0 "${pull[@]}"; then
  printf '\nScripts are up to date.\n'
else
  printf '\nThe update did not finish. The scripts on this computer were left as they were.\n'
fi
if [[ -t 0 ]]; then
  printf 'Press Enter to return to the command line.\n'
  read -r _
fi
