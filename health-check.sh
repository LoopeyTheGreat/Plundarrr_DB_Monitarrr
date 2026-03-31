#!/bin/bash
# SQLite Database Health Monitor for Sonarr
# Monitors database integrity and auto-restores from backup if corruption detected

set -e

# Configuration
DB_PATH="${DB_PATH:-/config/sonarr.db}"
BACKUP_DIR="${BACKUP_DIR:-/config/Backups/scheduled}"
SERVICE_NAME="${SERVICE_NAME:-sonarr}"
WEBHOOK_URL="${WEBHOOK_URL:-}"
MAX_RETRIES="${MAX_RETRIES:-3}"

LOG_PREFIX="[DB-Monitor-${SERVICE_NAME}]"

log() {
    echo "$(date '+%Y-%m-%d %H:%M:%S') ${LOG_PREFIX} $1"
}

send_notification() {
    local message="$1"
    if [ -n "$WEBHOOK_URL" ]; then
        curl -s -X POST "$WEBHOOK_URL" \
            -H "Content-Type: application/json" \
            -d "{\"content\": \"${LOG_PREFIX} ${message}\"}" > /dev/null 2>&1 || true
    fi
    log "$message"
}

check_stale_file_handle() {
    local db="$1"
    
    # Try to open the database with a quick query
    if ! timeout 5 sqlite3 "$db" "SELECT 1;" > /dev/null 2>&1; then
        # Check if the error is related to stale file handle
        local error=$(timeout 5 sqlite3 "$db" "SELECT 1;" 2>&1 || true)
        if echo "$error" | grep -qi "stale\|file handle\|cannot open\|I/O error"; then
            return 1
        fi
    fi
    return 0
}

recover_stale_handle() {
    local db="$1"
    
    log "Attempting to recover from stale file handle..."
    
    # Wait a moment for the system to clear the handle
    sleep 3
    
    # Try to access the database again
    if timeout 10 sqlite3 "$db" "SELECT 1;" > /dev/null 2>&1; then
        return 0
    fi
    
    # If still failing, try to get lsof info for debugging
    local lsof_output=$(lsof "$db" 2>/dev/null || echo "lsof not available")
    log "File handles for $db: $lsof_output"
    
    # Final attempt after another wait
    sleep 5
    if timeout 10 sqlite3 "$db" "SELECT 1;" > /dev/null 2>&1; then
        return 0
    fi
    
    return 1
}

check_database() {
    local db="$1"
    
    if [ ! -f "$db" ]; then
        log "ERROR: Database file not found: $db"
        return 2
    fi
    
    # Check for stale file handles
    if ! check_stale_file_handle "$db"; then
        log "WARNING: Stale file handle detected on $db"
        send_notification "⚠️ Stale file handle detected on database. Attempting graceful recovery..."
        
        # Attempt to recover from stale handle
        if recover_stale_handle "$db"; then
            log "Successfully recovered from stale file handle"
            send_notification "✅ Recovered from stale file handle - continuing monitoring"
        else
            log "ERROR: Failed to recover from stale file handle"
            send_notification "❌ Failed to recover from stale file handle - manual intervention may be required"
            return 2
        fi
    fi
    
    # Run integrity check with error handling for stale handles
    local result=$(sqlite3 "$db" "PRAGMA integrity_check;" 2>&1)
    local exit_code=$?
    
    # Check if error is related to stale file handle
    if [ $exit_code -ne 0 ]; then
        if echo "$result" | grep -qi "stale\|file handle\|cannot open"; then
            log "Stale file handle detected during integrity check"
            send_notification "⚠️ Stale file handle encountered during database check. Retrying..."
            sleep 5
            # Retry once
            result=$(sqlite3 "$db" "PRAGMA integrity_check;" 2>&1)
            exit_code=$?
        fi
    fi
    
    if [ $exit_code -ne 0 ] || [ "$result" != "ok" ]; then
        log "CORRUPTION DETECTED: $result"
        return 1
    fi
    
    log "Database integrity check passed"
    return 0
}

find_latest_backup() {
    # Find the most recent backup (scheduled, then manual, then auto)
    local latest_backup=""
    
    for backup_type in scheduled manual auto; do
        local dir="${BACKUP_DIR}/../${backup_type}"
        if [ -d "$dir" ]; then
            latest_backup=$(find "$dir" -name "*.zip" -type f -printf '%T@ %p\n' 2>/dev/null | sort -rn | head -1 | cut -d' ' -f2-)
            if [ -n "$latest_backup" ]; then
                echo "$latest_backup"
                return 0
            fi
        fi
    done
    
    return 1
}

restore_database() {
    local backup_file="$1"
    local temp_dir="/tmp/${SERVICE_NAME}_restore_$$"
    
    log "Starting database restoration from: $(basename $backup_file)"
    send_notification "🚨 Database corruption detected! Starting auto-restore from backup: $(basename $backup_file)"
    
    # Create temp directory
    mkdir -p "$temp_dir"
    
    # Extract backup
    if ! unzip -q "$backup_file" -d "$temp_dir"; then
        log "ERROR: Failed to extract backup"
        rm -rf "$temp_dir"
        return 1
    fi
    
    # Find the database file in the backup
    local backup_db=$(find "$temp_dir" -name "*.db" | grep -E "(sonarr|radarr|lidarr|readarr|bazarr)\.db$" | head -1)
    
    if [ -z "$backup_db" ]; then
        log "ERROR: No database file found in backup"
        rm -rf "$temp_dir"
        return 1
    fi
    
    # Verify backup database integrity
    if ! check_database "$backup_db"; then
        log "ERROR: Backup database is also corrupted!"
        rm -rf "$temp_dir"
        return 1
    fi
    
    # Create safety backup of corrupted database
    local corrupted_backup="${DB_PATH}.corrupted.$(date +%Y%m%d_%H%M%S)"
    log "Backing up corrupted database to: $(basename $corrupted_backup)"
    cp "$DB_PATH" "$corrupted_backup"
    
    # Restore database
    log "Restoring database..."
    cp "$backup_db" "$DB_PATH"
    
    # Set permissions
    chmod 644 "$DB_PATH"
    
    # Cleanup
    rm -rf "$temp_dir"
    
    # Verify restoration
    if check_database "$DB_PATH"; then
        log "✅ Database successfully restored and verified!"
        send_notification "✅ Database successfully restored from $(basename $backup_file) - Service should recover automatically"
        return 0
    else
        log "ERROR: Restored database is still corrupted!"
        send_notification "❌ Database restore failed - manual intervention required"
        return 1
    fi
}

# Main monitoring loop
main() {
    log "Starting database health check..."
    
    if check_database "$DB_PATH"; then
        # Database is healthy
        exit 0
    fi
    
    # Database is corrupted - attempt auto-restore
    log "Database corruption detected - initiating auto-restore"
    
    local latest_backup=$(find_latest_backup)
    
    if [ -z "$latest_backup" ]; then
        send_notification "❌ CRITICAL: Database corrupted but no backup found! Manual intervention required."
        exit 1
    fi
    
    log "Found backup: $(basename $latest_backup)"
    
    # Attempt restore with retries
    local retry=0
    while [ $retry -lt $MAX_RETRIES ]; do
        if restore_database "$latest_backup"; then
            send_notification "✅ Database auto-restore completed successfully after $((retry+1)) attempt(s)"
            exit 0
        fi
        
        retry=$((retry+1))
        if [ $retry -lt $MAX_RETRIES ]; then
            log "Restore attempt $retry failed, retrying..."
            sleep 10
        fi
    done
    
    send_notification "❌ CRITICAL: All restore attempts failed after $MAX_RETRIES tries - manual intervention required"
    exit 1
}

main
