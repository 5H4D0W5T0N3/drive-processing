#!/usr/bin/env bash
# Reformat 512-byte data drives to 520-byte sectors.
exec /home/lynxtek/Desktop/drive-processing/process-drives.sh --to-520 "$@"
