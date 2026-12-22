# How to process a drive

This erases the drive. Everything on it will be gone. If a data drive in a bay has a volume mounted, the script unmounts it first. The boot disk, the operating-system disks, and the RAID that holds the system are left mounted.

Open the `drive-processing` folder on the Desktop. Before you click a script, wait until every drive you want processed has a solid green light. Then wait 2 more minutes. On this server, a drive can take about a minute after the light turns on before Linux can see it. The script also waits until no new drive appears for 30 seconds.

Click one of the script files. A terminal window opens across the screen and asks for the password. The text is sized so every column fits and the drive rows stay on screen. Blank lines separate each step. When the run finishes, press Enter. The window stays open and returns to the command line so the table can be scrolled.

## Process mix of 512 to 512 and 520 to 520 byte drives.sh

Use this for a normal drive.

A 512-byte drive stays 512. A 520-byte drive stays 520.

Before the format, a drive that supports cryptographic erase is crypto-erased with `sg_sanitize`. A drive that supports block erase, and not cryptographic erase, is block-erased. Then the sector size is set.

## Block all drives to 520.sh

Use this when every data drive must be 520 bytes per sector. A 512-byte drive becomes 520. A drive that is already 520 is formatted again at 520. The operating system disks are skipped.

The same sanitize step runs first when the drive supports cryptographic erase or block erase.

Changing the sector size is the format. You do not format the drive first. This one step erases the drive and sets the new sector size.

## Block all drives to 512.sh

Use this when every data drive must be 512 bytes per sector. A 520-byte drive becomes 512. A drive that is already 512 is formatted again at 512. The operating system disks are skipped.

The same sanitize step runs first when the drive supports cryptographic erase or block erase.

Same rule: this one step erases the drive and sets it to 512. No separate format first.

## What you see

The window first shows the disk list. Then it shows one updating line per drive:

| Column | Meaning |
| --- | --- |
| Bay | The slot on the backplane. The first slot is 0. An empty slot is skipped, so the numbers can have a gap |
| Serial | Drive serial number. This is also the report file name |
| Sector | Size now, then the size it will be formatted to. A 520-byte drive formatted to 512 shows 520 --> 512. A drive that stays 512 shows 512 --> 512. A drive Linux shows as 0B is not assumed to be 520. The number comes from the mode page block size, or from Bytes Per Sector in the report |
| Report | yes after that drive's report file is written |
| Progress | If the drive supports a SCSI sanitize, the row first shows that erase: crypto and a percent for cryptographic erase, or block and a percent for block erase. Cryptographic erase is used when the drive lists it. Block erase is used when the drive lists block erase and not cryptographic erase. A drive that lists neither goes straight to the format. Then the percent done while the format is running. Ready to Remove when the format finished clean and that drive's report is uploaded. A drive with an error does not say Ready to Remove. complete means the format finished but the upload is not confirmed yet. report done means the report is saved and this row has not yet seen a format line. A solid-state drive is not done when the format command returns. The script then writes the drive's whole capacity, and the percent stays on screen until that write finishes. Yellow while it is running. Green for Ready to Remove and a clean finish. Red when the drive could not format |
| Health | Hard Disk Sentinel health, such as 100% Excellent, after the report is read. 100% is green. Any other percent is yellow. Unknown when the report says the health is unknown |
| PN | First part number the drive reports, or a dash if it does not report one |
| Model | Drive model number |
| Capacity | Drive capacity. Linux's size when it has one, such as 931.5G. When Linux shows 0B, the size from the drive's mode page (block count times sector size), read before the format starts. If that page is missing, the size from the drive report |
| Interface | SAS or SATA |
| Speed | Link speed, such as 6Gbps, 12Gbps, or 24Gbps |
| RPM | Spin speed. Solid state drives leave this blank |
| TBW | Terabytes written over the life of the drive |
| PWR Days | Power-on days |
| Error | Error - check report when the drive reported any error. A green dash when it reported none |

The same facts are written at the top of that drive's text file. The text file also has the world wide number. The terminal leaves that out so the line fits on one row. A dash means the drive did not provide that fact.

The row uses four colors. White is the drive facts. Yellow is work still running, health that is not 100%, or a size Linux could not read. Green is a clean finish, 100% health, and a dash when the drive reported no error. Red is Error - check report, or a drive that could not format.

Uncorrectable errors and unknown errors do not stop a format. The format keeps going, and the drive is not marked good. A hardware error or other fatal sense stops that drive, because the drive itself ended the format. If the drive answers Not Ready when the tool reads its current format, the script still sends the format command. That emergency format cannot change the sector size. Some solid-state drives reject the full-provision format flag. The script then formats that drive again without the flag, and the full write still fills the drive.

A problem on one drive does not stop the others. If a drive has no Linux serial, the script uses the serial from Hard Disk Sentinel and still formats that drive. If one drive disappears, cannot be unmounted, or has a bad report, that drive is skipped and the rest are sanitized and formatted.

When the batch finishes, drives with errors are listed again: bay, serial, health, model, capacity, interface, how far the format got, power-on days, terabytes written, and the time and code of each error. Read that drive's report and log for the full detail.

Do not unplug a drive until the window says the drives with no errors are ready to pull out. Do not treat a drive listed under errors as good. When the run finishes, press Enter to return to the command line. The window stays open so the table can be scrolled. A line of plain dashes separates each drive.

A data drive is still processed when it has an old EFI partition that is not mounted as this computer's system. If Linux has no serial page for a drive, the script uses the serial from lsblk. A bay with no disk visible to Linux is named before the table. The disk this computer booted from is skipped. Every other disk in the RAID that holds that system is skipped too. On this server those are the two small SSDs on the BOSS card. The motherboard SATADOM is skipped too. The script does not open them. A data drive that used to sit in some other RAID is still processed. Extra SAS drives in the rear flex bay are included with the front drives.

The script rescans the data controller, including a PERC, and counts a drive even when Linux leaves its transport blank. If the PERC reports a bad link on a slot, that drive is not in the list. A PERC H730 that is already in HBA mode still hides a drive it marks unsupported, and it hides a drive that still belongs to a foreign RAID. Clearing the foreign config can show the healthy drive. An unsupported drive stays hidden.

## Update scripts.sh

Click this to bring over script changes from the main machine. If a format is running, the window waits until that format finishes, then downloads the latest scripts. You can also run `git pull` in this folder.

## Where the report goes

The report is on the Desktop in the `drive-reports` folder. The file name is the serial number. That file is also uploaded to this machine's OneDrive folder:

`My files/2nd Cell/Inventory Processing/HD's & SSD/Google Server Syncing`

The upload is one way. Each formatting machine gets its own OneDrive folder when that machine is initialized, and it uploads only the reports it just wrote. It does not download another machine's folder. The OneDrive client must stay upload-only. Do not turn on a two-way sync.

Logs stay on this computer in `drive-processing/logs`. They are not uploaded.
