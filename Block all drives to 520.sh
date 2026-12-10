#!/usr/bin/env bash
# Format every data drive to 520-byte sectors. A 512 becomes 520. A 520 is formatted again at 520.
exec "/home/lynxtek/Desktop/drive-processing/Process mix of 512 to 512 and 520 to 520 byte drives.sh" --to-520 "$@"
