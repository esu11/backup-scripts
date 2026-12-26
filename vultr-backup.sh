#!/usr/bin/env bash

# ============================================================
# Vultr Web Server Backup
# Version 2.4.2
#
# Daily:   Latest verified backup
# Weekly:  Sunday - retain 4 complete backups
# Monthly: First day of month - retain 4 complete backups
#
# Google Drive trash behavior is configurable below.
#
# Dependencies:
# bash, rclone, tar, gzip, util-linux, AutoMySQLBackup
# ============================================================

set -Eeuo pipefail
umask 077
export LC_ALL=C

# ------------------------------------------------------------
# Configuration
# ------------------------------------------------------------

base="/mnt/backups"
remote="GDrive:"
log="/var/log/vultr-backup.log"

# Number of complete backup sets to retain

weekly_retention=4
monthly_retention=4

# Google Drive trash behavior
# true  = Move deleted backups to trash (default Google Drive behavior)
# false = Permanently delete expired backups to conserve storage
#
# Shared Drive permission requirements:
# true  = Content Manager or Manager
# false = Manager
#
# Permanent deletion bypasses trash and cannot be undone
# through the Google Drive user interface.

use_trash=true

# ------------------------------------------------------------
# System variables
# ------------------------------------------------------------

hostname=$(cat /etc/hostname)
stamp=$(date +'%Y-%m-%d_%H%M')
today=${stamp%_*}
dow=$(date -d "$today" +%u)

backupfolder="${hostname}_backup_${today}"

parts=(etc mysql www logs cron home)

# ------------------------------------------------------------
# Logging
# ------------------------------------------------------------

exec >>"$log" 2>&1

# ------------------------------------------------------------
# Validate configuration
# ------------------------------------------------------------

if [[ ! "$hostname" =~ ^[a-zA-Z0-9][a-zA-Z0-9.-]*$ ]]; then
    echo "ERROR: Invalid or empty hostname."
    exit 1
fi

if [[ ! -d "$base" ]]; then
    echo "ERROR: Backup directory $base does not exist."
    exit 1
fi

if [[ ! "$weekly_retention" =~ ^[1-9][0-9]*$ ]]; then
    echo "ERROR: Invalid weekly retention setting."
    exit 1
fi

if [[ ! "$monthly_retention" =~ ^[1-9][0-9]*$ ]]; then
    echo "ERROR: Invalid monthly retention setting."
    exit 1
fi

if [[ "$use_trash" != "true" && "$use_trash" != "false" ]]; then
    echo "ERROR: Invalid Google Drive trash setting."
    echo "The use_trash setting must be true or false."
    exit 1
fi

# ------------------------------------------------------------
# Prevent overlapping backup operations
# ------------------------------------------------------------

exec 9>"$base/.backup.lock"

flock -n 9 || {
    echo "$(date) - $hostname - Backup already running. Exiting."
    exit 1
}

echo ""
echo "============================================================"
echo "Vultr Web Server Backup v2.4.2"
echo "Hostname: $hostname"
echo "Started: $(date)"
echo "Weekly retention: $weekly_retention"
echo "Monthly retention: $monthly_retention"
echo "Google Drive trash enabled: $use_trash"
echo "============================================================"

# ------------------------------------------------------------
# Temporary workspace and error handling
# ------------------------------------------------------------

stage=$(mktemp -d "$base/.backup.XXXXXXXX")

finish() {

    rc=$?

    rm -rf -- "$stage"

    echo "------------------------------------------------------------"
    echo "Hostname: $hostname"
    echo "Finished: $(date)"
    echo "Exit code: $rc"

    if [[ $rc -eq 0 ]]; then
        echo "Status: SUCCESS"
    else
        echo "Status: FAILED"
    fi

    echo "============================================================"

}

trap finish EXIT
trap 'echo "ERROR at line $LINENO: $BASH_COMMAND"' ERR

mkdir "$stage/latest" "$stage/flat"

# ------------------------------------------------------------
# Google Drive transfer function
# ------------------------------------------------------------

drive() {

    nice -n 19 rclone "$@" \
        --drive-use-trash="$use_trash" \
        --retries 5 \
        --retries-sleep 60s \
        --log-level INFO

}

# ------------------------------------------------------------
# Archive creation and verification function
# ------------------------------------------------------------

archive() {

    local part=$1
    local source=$2
    local name="${hostname}_${part}_backup_${stamp}.tar.gz"

    echo "Archiving /$source"

    mkdir "$stage/latest/$part"

    nice -n 19 tar -czf "$stage/flat/$name" -C / "$source"

    echo "Verifying $name"

    nice -n 19 tar -tzf "$stage/flat/$name" >/dev/null

    # Use hard links to avoid duplicating local storage

    ln "$stage/flat/$name" "$stage/latest/$part/$name"

}

# ------------------------------------------------------------
# Google Drive upload and verification function
# ------------------------------------------------------------

upload() {

    local source=$1
    local destination=$2

    echo "Uploading backups to $destination"

    drive copy "$source" "$destination" --checksum

    echo "Verifying backups at $destination"

    drive check "$source" "$destination" --one-way

    echo "Verification successful: $destination"

}

# ------------------------------------------------------------
# Count-based backup retention function
# ------------------------------------------------------------

prune() {

    local root=$1
    local keep=$2
    local folders
    local folder
    local day
    local files
    local file
    local part
    local suffix
    local key
    local remaining
    local complete
    local count=0

    local -A seen=()

    echo "Checking retention for $root"
    echo "Retaining $keep most recent complete backup sets"

    # List backup folders from newest to oldest

    folders=$(drive lsf "$root" \
        --dirs-only \
        --max-depth 1 | sort -ru)

    while IFS= read -r folder; do

        folder=${folder%/}

        # Only process folders belonging to this hostname

        [[ $folder == "${hostname}_backup_"* ]] || continue

        # Extract date from folder name

        day=${folder#"${hostname}_backup_"}

        # Only process dates in YYYY-MM-DD format

        [[ $day =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] || continue

        # Ignore future-dated folders

        [[ $day > $today ]] && continue

        # Retrieve archive filenames

        files=$(drive lsf "$root/$folder" \
            --files-only \
            --max-depth 1)

        seen=()

        # Identify recognized archives for this hostname and date

        while IFS= read -r file; do

            for part in "${parts[@]}"; do

                suffix=${file#"${hostname}_${part}_backup_${day}_"}

                [[ $suffix != "$file" ]] || continue

                [[ $suffix =~ ^[0-9]{4}\.tar\.gz$ ]] || continue

                seen["$suffix/$part"]=1

            done

        done <<< "$files"

        # Confirm all six archives share a common timestamp

        complete=0

        for key in "${!seen[@]}"; do

            suffix=${key%/*}
            complete=1

            for part in "${parts[@]}"; do

                if [[ -z ${seen[$suffix/$part]:-} ]]; then
                    complete=0
                    break
                fi

            done

            if (( complete )); then
                count=$((count + 1))
                break
            fi

        done

        if (( complete )); then

            echo "Complete backup found: $folder"

        else

            echo "WARNING: Incomplete backup found: $folder"
            continue

        fi

        # Preserve the requested number of complete backup sets

        if (( count <= keep )); then

            echo "Retaining backup: $folder"
            continue

        fi

        echo "Removing expired backup: $folder"

        # Delete only recognized backup archives

        for key in "${!seen[@]}"; do

            part=${key#*/}
            suffix=${key%/*}

            file="${hostname}_${part}_backup_${day}_${suffix}"

            echo "Deleting $file"

            drive deletefile "$root/$folder/$file"

        done

        # Remove the backup folder only if completely empty

        remaining=$(drive lsf "$root/$folder")

        if [[ -z "$remaining" ]]; then

            drive rmdir "$root/$folder"

        fi

    done <<< "$folders"

}

# ------------------------------------------------------------
# Verify AutoMySQLBackup has generated recent database dumps
# ------------------------------------------------------------

echo "Checking database backup freshness..."

dump=$(find /var/lib/automysqlbackup/latest \
    -type f \
    -size +0c \
    -name '*.sql*' \
    -mmin -1440 \
    -print -quit)

if [[ -z "$dump" ]]; then

    echo "ERROR: No recent database dump found."
    echo "Check AutoMySQLBackup."

    exit 1

fi

echo "Recent database backup found."

# ------------------------------------------------------------
# Create daily backups
# ------------------------------------------------------------

echo "------------------------------------------------------------"
echo "Creating daily backup archives..."
echo "------------------------------------------------------------"

archive etc etc
archive mysql var/lib/automysqlbackup/latest
archive www var/www
archive logs var/log/apache2
archive cron var/spool/cron/crontabs
archive home home

echo "All local archives created and verified."

# ------------------------------------------------------------
# Display backup sizes
# ------------------------------------------------------------

echo "Backup archive sizes:"

du -sh "$stage/flat/"*.tar.gz

echo "Total backup size:"

du -sh "$stage/flat"

# ------------------------------------------------------------
# Define managed backup filename filters
# ------------------------------------------------------------

latest_filters=()
flat_filters=()

for part in "${parts[@]}"; do

    mask="${hostname}_${part}_backup_????-??-??_????.tar.gz"

    latest_filters+=(--include "/$part/$mask")

    flat_filters+=(--include "/$mask")

done

# ------------------------------------------------------------
# Upload and verify daily backups
# ------------------------------------------------------------

echo "------------------------------------------------------------"
echo "Starting daily Google Drive backup..."
echo "------------------------------------------------------------"

upload "$stage/latest" "$remote/Latest"

# ------------------------------------------------------------
# Determine weekly and monthly backup schedule
# ------------------------------------------------------------

tiers=()

# Weekly backup - Sunday

if [[ $dow == 7 ]]; then
    tiers+=(Weekly)
fi

# Monthly backup - First day of month

if [[ $today == *-01 ]]; then
    tiers+=(Monthly)
fi

# ------------------------------------------------------------
# Upload and verify weekly and monthly backups
# ------------------------------------------------------------

for tier in "${tiers[@]}"; do

    echo "------------------------------------------------------------"
    echo "Starting $tier Google Drive backup..."
    echo "------------------------------------------------------------"

    upload "$stage/flat" "$remote/$tier/$backupfolder"

done

# ------------------------------------------------------------
# Save verified daily backups locally
# ------------------------------------------------------------

echo "Saving verified daily backups locally..."

for part in "${parts[@]}"; do

    mkdir -p "$base/Latest/$part"

    ln -f "$stage/latest/$part/"*.tar.gz "$base/Latest/$part/"

done

# ------------------------------------------------------------
# Remove previous daily Google Drive backups
# ------------------------------------------------------------

echo "Cleaning up previous Google Drive daily backups..."

drive sync "$stage/latest" "$remote/Latest" \
    --delete-after \
    "${latest_filters[@]}"

# ------------------------------------------------------------
# Remove duplicate archives from same-day reruns
# ------------------------------------------------------------

for tier in "${tiers[@]}"; do

    drive sync "$stage/flat" "$remote/$tier/$backupfolder" \
        --delete-after \
        "${flat_filters[@]}"

done

# ------------------------------------------------------------
# Remove previous local daily backups
# ------------------------------------------------------------

echo "Cleaning up previous local daily backups..."

for part in "${parts[@]}"; do

    for old in "$base/Latest/$part/${hostname}_${part}_backup_"????-??-??_????.tar.gz; do

        if [[ -f "$old" && "$old" != *"_$stamp.tar.gz" ]]; then

            rm -- "$old"

        fi

    done

done

# ------------------------------------------------------------
# Weekly backup retention
# ------------------------------------------------------------

if [[ $dow == 7 ]]; then

    echo "------------------------------------------------------------"
    echo "Processing weekly backup retention..."
    echo "------------------------------------------------------------"

    prune "$remote/Weekly" "$weekly_retention"

fi

# ------------------------------------------------------------
# Monthly backup retention
# ------------------------------------------------------------

if [[ $today == *-01 ]]; then

    echo "------------------------------------------------------------"
    echo "Processing monthly backup retention..."
    echo "------------------------------------------------------------"

    prune "$remote/Monthly" "$monthly_retention"

fi

# ------------------------------------------------------------
# Backup complete
# ------------------------------------------------------------

echo "All scheduled backups completed and verified successfully."
