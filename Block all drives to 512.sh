#!/usr/bin/env bash
# Format every data drive to 512-byte sectors. A 520 becomes 512. A 512 is formatted again at 512.
exec "/home/lynxtek/Desktop/drive-processing/Process mix of 512 to 512 and 520 to 520 byte drives.sh" --to-512 "$@"
