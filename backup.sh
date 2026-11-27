#!/bin/bash
# Back up the whole system disk (/ and /boot/efi) to a USB stick, with
# progress.  See README.md.
#
# Usage: ./backup.sh          Back up.
#        ./backup.sh --trial  Do every step but write nothing to the
#                             stick: list what is on it, and sleep 60
#                             seconds in place of the copying.
#
# The stick must have one ext4 partition with room for the backup.  The
# backup goes in laptop/ on the stick; --delete keeps that an exact copy
# of the laptop, and touches nothing else on the stick.
#
# Your home folder is copied on its own.  If BACKUP_OLD_HOME names an
# older copy of it on the same stick (a path under /mnt/backup), it is
# given to rsync as --link-dest: files unchanged since then are hard
# links to it (no new space), so only the changes are copied, and the
# older copy is kept as it was.

set -u
MNT=/mnt/backup
DEST=$MNT/laptop
OLD_HOME=${BACKUP_OLD_HOME-}
EXCLUDES=(--exclude=/swapfile --exclude="$HOME/")
HOME_EXCLUDES=(--exclude=/.cache/)
RSYNC=(rsync -aAXHx --numeric-ids --delete)

die() { echo "backup.sh: $*" >&2; exit 1; }

TRIAL=false
case "${1-}" in
    "") ;;
    --trial) TRIAL=true; echo "Trial run: nothing will be written to the stick." ;;
    *) die "usage: ./backup.sh [--trial]" ;;
esac

ask_yes() {
    local a
    read -r -p "$1 Type yes to go on: " a
    [ "$a" = yes ] || die "stopped."
}

usb_disks() { lsblk -dnrpo NAME,TRAN | awk '$2 == "usb" { print $1 }'; }

# Ask for sudo now, so the password prompt doesn't come in the middle.
sudo -v || die "sudo is needed."

if pgrep -x -u "$USER" 'firefox|thunderbird' >/dev/null; then
    ask_yes "Firefox or Thunderbird is running; quit them first for a clean copy."
fi

read -r -p "Insert the memory stick into a USB slot and press Enter: " _

# Wait up to 15 seconds for the stick to show up.
for _ in $(seq 15); do
    disks=$(usb_disks)
    [ -n "$disks" ] && break
    sleep 1
done
[ -n "$disks" ] || die "no USB disk found."
[ "$(wc -l <<<"$disks")" -eq 1 ] ||
    die "more than one USB disk; unplug the others: $(tr "\n" " " <<<"$disks")"
disk=$disks

echo
lsblk -o NAME,SIZE,FSTYPE,LABEL,MOUNTPOINTS,MODEL "$disk"
echo

# The ext4 partition (or the whole disk, if it is ext4 with no partitions).
parts=$(lsblk -nrpo NAME,FSTYPE "$disk" | awk '$2 == "ext4" { print $1 }')
[ -n "$parts" ] ||
    die "no ext4 partition on $disk; see backup.md step 2 to format it."
[ "$(wc -l <<<"$parts")" -eq 1 ] ||
    die "more than one ext4 partition on $disk: $(tr "\n" " " <<<"$parts")"
part=$parts

ask_yes "Back up to $part (shown above)?"

# Unmount wherever KDE put it, then mount it at $MNT.
sudo umount "$part" 2>/dev/null
mountpoint -q "$MNT" && die "$MNT is already in use; unmount it first."
sudo mkdir -p "$MNT"
sudo mount "$part" "$MNT" || die "could not mount $part."
trap 'sync; sudo umount "$MNT" 2>/dev/null' EXIT

# Rough check: the stick's whole size against the laptop's used space,
# since what is already on the stick is reused.
need_kb=$(df --output=used -k / | tail -1)
have_kb=$(df --output=size -k "$MNT" | tail -1)
free_kb=$(df --output=avail -k "$MNT" | tail -1)
echo "Laptop uses $((need_kb / 1048576)) GB; stick holds $((have_kb / 1048576)) GB, $((free_kb / 1048576)) GB free."
[ "$have_kb" -gt "$need_kb" ] || die "not enough room on the stick."

start=$(date +%s)

if $TRIAL; then
    echo
    echo "On the stick now:"
    sudo ls -la "$MNT"
    [ -d "$DEST" ] && { echo; echo "In $DEST:"; sudo ls -la "$DEST"; }
    if [ -n "$OLD_HOME" ] && [ -d "$OLD_HOME" ]; then
        echo "Old home backup found: $OLD_HOME (will be linked to)."
    else
        echo "No old home backup (BACKUP_OLD_HOME); home will be copied in full."
    fi
    echo
    echo "Trial: sleeping 60 seconds instead of copying."
    sleep 60
else
    sudo mkdir -p "$DEST/root" "$DEST/efi"

    # --no-inc-recursion scans everything first (a minute or two with no
    # output), so the percentage and time left are for the whole backup.
    echo
    echo "Copying / (scanning first, then: bytes copied, %, speed, time left)."
    sudo "${RSYNC[@]}" --info=progress2 --no-inc-recursive "${EXCLUDES[@]}" \
        / "$DEST/root/"
    rc=$?
    # 24 = some files vanished during the copy, which is normal.
    [ $rc -eq 0 ] || [ $rc -eq 24 ] || die "rsync of / failed (exit code $rc)."

    link=()
    [ -n "$OLD_HOME" ] && [ -d "$OLD_HOME" ] && link=(--link-dest="$OLD_HOME")
    echo "Copying $HOME (unchanged files are linked to any old backup)."
    sudo mkdir -p "$DEST/root$HOME"
    sudo "${RSYNC[@]}" --info=progress2 --no-inc-recursive "${link[@]}" \
        "${HOME_EXCLUDES[@]}" "$HOME/" "$DEST/root$HOME/"
    rc=$?
    [ $rc -eq 0 ] || [ $rc -eq 24 ] ||
        die "rsync of $HOME failed (exit code $rc)."

    echo "Copying /boot/efi."
    sudo "${RSYNC[@]}" --info=progress2 /boot/efi/ "$DEST/efi/" ||
        die "rsync of /boot/efi failed."

    dpkg --get-selections | sudo tee "$DEST/dpkg-selections.txt" >/dev/null
    snap list | sudo tee "$DEST/snap-list.txt" >/dev/null
    date | sudo tee "$DEST/DATE.txt" >/dev/null

    echo
    echo "Checking: files that still differ (a few recent ones are normal):"
    sudo "${RSYNC[@]}" -n --itemize-changes "${EXCLUDES[@]}" / "$DEST/root/" |
        head -10
    sudo "${RSYNC[@]}" -n --itemize-changes "${HOME_EXCLUDES[@]}" \
        "$HOME/" "$DEST/root$HOME/" | head -10
fi

echo
echo "Unmounting; wait for this to finish before pulling the stick out."
sync
sudo umount "$MNT" || die "could not unmount $MNT; try 'sudo umount $MNT'."
trap - EXIT
echo "Done in $(( ($(date +%s) - start) / 60 )) minutes."
echo "Backup complete.  Remove the USB stick."
