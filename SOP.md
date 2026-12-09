# How to process a drive

This erases the drive. Everything on it will be gone.

Open the `drive-processing` folder on the Desktop. Before you click a script, wait until every drive you want processed has a solid green light. Then wait 2 more minutes. On this server, a drive can take about a minute after the light turns on before Linux can see it. The script also waits until no new drive appears for 30 seconds.

Click one of the script files. A terminal window opens and asks for the password. Blank lines separate each step.

## Process mix of 512 and 520 byte drives.sh

Use this for a normal drive.

A 512-byte drive stays 512. A 520-byte drive stays 520.

## Block 512 byte drives to 520.sh

Use this when every 512-byte data drive must become a 520-byte drive. A drive that is already 520 is skipped. The boot drives are skipped.

Changing the sector size is the format. You do not format the drive first. This one step erases the drive and sets the new sector size.

## Block 520 byte drives to 512.sh

Use this when every 520-byte data drive must become a 512-byte drive. A drive that is already 512 is skipped. The boot drives are skipped.

Same rule: this one step erases the drive and sets it to 512. No separate format first.

## What you see

The window first shows the disk list. Then it shows one updating line per drive:

| Column | Meaning |
| --- | --- |
| Bay | The SCSI number Linux gave that drive. On this server the front drives start at 28, not at slot 0 |
| Serial | Drive serial number. This is also the report file name |
| Sector | Size now, then the size it will be formatted to, such as 512 --> 512 |
| Report | yes after that drive's report file is written |
| Progress | Percent done, then complete |
| Health | Hard Disk Sentinel health, such as 100% Excellent, after the report is read |
| PN | First part number the drive reports, or a dash if it does not report one |
| Model | Drive model number |
| Capacity | Drive capacity, such as 279.4G |
| Interface | SAS or SATA |
| Speed | Link speed, such as 6Gbps, 12Gbps, or 24Gbps |
| RPM | Spin speed. Solid state drives leave this blank |
| TBW | Terabytes written over the life of the drive |
| PWR Days | Power-on days |

The same facts are written at the top of that drive's text file. The text file also has the world wide number. The terminal leaves that out so the line fits on one row. A dash means the drive did not provide that fact.

Do not unplug a drive until the window says all drives are formatted and ready to pull out. The window stays open until you press Enter. The drive list updates the same lines. It does not print a new copy of the list each time a report is saved.

The two small boot SSDs are skipped. The script does not open them. Extra SAS drives in the rear flex bay are included with the front drives.

## Where the report goes

The report is on the Desktop in the `drive-reports` folder. The file name is the serial number. That file is also uploaded to OneDrive:

`My files/2nd Cell/Inventory Processing/HD's & SSD/Google Server Syncing`

Logs stay on this computer in `drive-processing/logs`. They are not uploaded.
