# Set up a formatting machine

Use the same login on every machine: `lynxtek`. The scripts look in `/home/lynxtek`.

The scripts are the same on every machine. GitHub is the copy they share: `https://github.com/5H4D0W5T0N3/drive-processing`. A machine does not get its own fork. The script skips the disk that machine booted from, the other disks in that operating-system RAID, and the Google BOSS card. You do not type a serial number into the script.

## R730

The operating system goes on the 146 GB drive, serial `6SD20LTF0000B122JU2A`. That drive is 2.5 inch, so a 12-bay LFF chassis needs a 3.5 inch tray.

1. In the Dell setup menu, set the PERC to HBA mode before installing. HBA mode removes existing RAID volumes. RAID mode shows one virtual disk, and the format tool cannot see the physical drives behind it. Moving the BOSS card onto this machine brings the operating system. It does not bring the data controller. The PERC still has to be in HBA mode, and the SAS cables from the PERC to the backplane have to be seated, or the bays stay hidden. HBA mode on the H730 still does not show a drive the controller marks unsupported.
2. Unplug every other disk. Install Xubuntu 24.04 onto that serial only. The username is `lynxtek`.
3. Plug the data drives in after Ubuntu boots.

## Packages and reports

Install `sg3-utils` and `git`. Xubuntu already has the XFCE desktop and the terminal the scripts open.

Copy the `HDSentinel` file from Googol into `Desktop/drive-processing`. It is not in git.

Clone the scripts onto the Desktop:

```
git clone https://github.com/5H4D0W5T0N3/drive-processing.git
```

Before the first OneDrive sync, set these two lines in the OneDrive config:

```
upload_only = true
no_remote_delete = true
```

Sign in after that. Give this machine its own folder. Point `Desktop/drive-reports` at that folder. Deleting a report on the server does not delete it in OneDrive. This machine uploads only the reports it wrote.

## Later changes

On Googol, script changes are pushed to GitHub. On the other machine, click `Update scripts.sh`. If a format is running, it waits until the format finishes, then runs `git pull`. The HP server and the 72-bay shelves use this same repo when they are set up.
