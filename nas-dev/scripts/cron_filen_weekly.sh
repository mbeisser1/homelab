#!/bin/bash
set -o pipefail

# Weekly Filen backup of /pool/docs and /pool/archive.
#
# For each source, Filen holds:
#   <name>-full/                 complete, browsable copy of the current state
#   <name>-changes/YYYY-MM-DD/   only the files that were new or changed in that run
#   <name>-previous/YYYY-MM-DD/  the old versions of files that run replaced or deleted
#
# Each run does two steps per source:
#   1. rclone sync --backup-dir <name>-previous/<date> -> brings <name>-full up to date and
#      writes the list of files it found new or changed
#   2. rclone copy --files-from that list -> uploads those files to <name>-changes/<date>
#
# Usage:
#   cron_filen_weekly.sh             # real run
#   cron_filen_weekly.sh --dry-run   # report what would happen; Filen is not modified, no email
#
# Koofr desktop app handles /pool 2-way sync; this script only targets filen-remote.

#######################################
# CONFIG
#######################################

BACKUP_NAME="Filen weekly backup"
LOCK_FILE="/var/lock/cron_filen_weekly.lock"
TIMESTAMP=$(date +%Y%m%d_%H%M%S)
RUN_DATE=$(date +%Y-%m-%d)
LOG_FILE="/tmp/filen_weekly_${TIMESTAMP}.log"
HTML_LOG_FILE="${LOG_FILE%.log}.html"
MAIL_TO="nas-dev@bitrealm.dev"

EXIT_CODE=0
DRY_RUN=0

RCLONE="/usr/bin/rclone"
RCLONE_CONFIG_FILE="/home/mbeisser/.config/rclone/rclone.conf"
REMOTE_FILEN="filen-remote"
MAILX="/usr/bin/mailx"

export RCLONE_DISABLE_HTTP2=true
export RCLONE_TRANSFERS=16
RCLONE_COMMON_OPTS=(
    "--config=${RCLONE_CONFIG_FILE}"
    "--log-level=INFO"
    "--stats=0"
    "--skip-links"
)

# Paths are relative to the source root. Not backed up to Filen:
DOCS_EXCLUDES=()
ARCHIVE_EXCLUDES=(
    "--exclude=/vm/win11/**"
    "--exclude=/cloud-backup/immich/**"
    # Extracted copy of the iPhone backups in /cloud-backup/apple/iphone/; only the
    # archives go to Filen, not the archive and its extracted contents.
    "--exclude=/cloud-backup/message-vault/**"
    "--exclude=/projects/message-vault/**"
)

#######################################
# UTILS
#######################################

log() {
    echo "$@" | tee -a "$LOG_FILE"
}

run_and_log() {
    local description="$1"
    shift

    log "=== ${description} ==="
    "$@" 2>&1 | tee -a "$LOG_FILE"
    local cmd_exit=${PIPESTATUS[0]}
    log ""

    if [[ $cmd_exit -ne 0 ]]; then
        log "ERROR: ${description} failed with exit code ${cmd_exit}"
        EXIT_CODE=1
    fi

    return "$cmd_exit"
}

send_email() {
    local subject="$1"
    local status="$2"

    /usr/bin/txt2html "$LOG_FILE" > "$HTML_LOG_FILE"

    if [[ $status -eq 0 ]]; then
        echo "Filen weekly backup completed successfully. See attached log." |
            "$MAILX" -A "$HTML_LOG_FILE" -s "$subject - SUCCESS" "$MAIL_TO"
        rm -f "$LOG_FILE" "$HTML_LOG_FILE"
    else
        echo "Filen weekly backup failed. See attached log for details." |
            "$MAILX" -A "$HTML_LOG_FILE" -s "$subject - FAILED" "$MAIL_TO"
    fi
}

# True if the remote directory exists and holds at least one entry.
remote_has_content() {
    local remote_dir="$1"
    [[ -n "$("$RCLONE" "--config=${RCLONE_CONFIG_FILE}" lsf --max-depth 1 "$remote_dir" 2>/dev/null | head -n 1)" ]]
}

# backup_source NAME LOCAL_DIR [rclone filter options...]
backup_source() {
    local name="$1"
    local src="$2"
    shift 2
    local -a filters=("$@")

    local full="${REMOTE_FILEN}:/${name}-full"
    local changes="${REMOTE_FILEN}:/${name}-changes/${RUN_DATE}"
    local previous="${REMOTE_FILEN}:/${name}-previous/${RUN_DATE}"
    local new_list="${WORK_DIR}/${name}-new.txt"
    local differ_list="${WORK_DIR}/${name}-differ.txt"
    local changed_list="${WORK_DIR}/${name}-changed.txt"
    local first_run=1
    local -a dry=()
    [[ $DRY_RUN -eq 1 ]] && dry=("--dry-run")

    if [[ ! -d "$src" ]] || [[ -z "$(ls -A "$src" 2>/dev/null)" ]]; then
        log "ERROR: ${src} is missing or empty; skipping ${name} so the full copy is not emptied"
        EXIT_CODE=1
        return 1
    fi

    remote_has_content "$full" && first_run=0
    : > "$new_list"
    : > "$differ_list"

    # Step 1: update the full copy. Replaced and deleted files move to the dated
    # previous folder instead of being erased. rclone writes the paths it found
    # missing on Filen (new) and different on Filen (changed) to the two lists.
    run_and_log \
        "${name}: update full copy ${src} -> ${full}" \
        "$RCLONE" "${RCLONE_COMMON_OPTS[@]}" "${dry[@]}" sync \
        "${filters[@]}" --backup-dir "$previous" \
        --missing-on-dst "$new_list" --differ "$differ_list" \
        "$src" "$full" || return 1

    if [[ $first_run -eq 1 ]]; then
        log "=== ${name}: first run, ${full} was empty; no changes folder is written ==="
        log ""
        return 0
    fi

    cat "$new_list" "$differ_list" > "$changed_list"
    log "${name}: $(wc -l < "$new_list") new and $(wc -l < "$differ_list") changed files"

    if [[ ! -s "$changed_list" ]]; then
        log "=== ${name}: nothing changed, no changes folder is written ==="
        log ""
        return 0
    fi

    # Step 2: upload the same new and changed files to the dated folder.
    run_and_log \
        "${name}: copy changed files ${src} -> ${changes}" \
        "$RCLONE" "${RCLONE_COMMON_OPTS[@]}" "${dry[@]}" copy \
        --files-from-raw "$changed_list" --no-traverse \
        "$src" "$changes"
}

#######################################
# MAIN
#######################################

if [[ "${1:-}" == "--dry-run" ]]; then
    DRY_RUN=1
elif [[ $# -gt 0 ]]; then
    echo "Usage: $(basename "$0") [--dry-run]" >&2
    exit 2
fi

exec 9>"$LOCK_FILE"
if ! flock -n 9; then
    echo "cron_filen_weekly.sh is already running, exiting."
    exit 0
fi

> "$LOG_FILE"
WORK_DIR=$(mktemp -d /tmp/filen_weekly_lists.XXXXXX)
trap 'rm -rf "$WORK_DIR"' EXIT

echo "Log file: $LOG_FILE"
log "Starting Filen weekly backup"
log "Started at: $(date)"
[[ $DRY_RUN -eq 1 ]] && log "DRY RUN: Filen is not modified"
log ""

backup_source "docs" "/pool/docs/" "${DOCS_EXCLUDES[@]}"
backup_source "archive" "/pool/archive/" "${ARCHIVE_EXCLUDES[@]}"

log "Filen weekly backup completed at: $(date)"

if [[ $DRY_RUN -eq 1 ]]; then
    echo "Dry run finished with exit code ${EXIT_CODE}. Log kept at: $LOG_FILE"
else
    send_email "$BACKUP_NAME: status" "$EXIT_CODE"
fi

exit "$EXIT_CODE"
