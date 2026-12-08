# How to process a drive

This erases the drive. Everything on it will be gone.

## Keep the size it already has

Use this for a normal drive.

1. Plug the drive into the server. Leave the two small boot SSDs alone.
2. On the desktop, double-click **Process 512 520 byte drives**.
3. Type the password.
4. Wait. Each line is one drive. Do not unplug it.
5. When the line says format complete and the window says Finished, unplug it.

A 512-byte drive stays 512. A 520-byte drive stays 520.

## Turn a 512 drive into a 520 drive

1. Plug in a 512-byte drive.
2. Double-click **Process 512 to 520 byte drives**.
3. Type the password and wait until it says Finished.

That changes the drive from 512-byte sectors to 520-byte sectors. A drive that is already 520 is skipped by this button.

## What the script does

It looks at one drive at a time. Hard Disk Sentinel writes that drive's report. Then it starts the format. If several data drives are plugged in, the reports are finished first, and the formats run together.

The boot drives are skipped. The script does not open them.

## Where the report goes

The report is on the Desktop in the `drive-reports` folder. The file name is that drive's serial number. That same file is uploaded to OneDrive:

`My files/2nd Cell/Inventory Processing/HD's & SSD/Google Server Syncing`

Logs stay on this computer in `drive-processing/logs`. They are not uploaded.
