#!/bin/bash
# replicate.sh - ZFS send/recv replication functions

# Source common functions if not already loaded
if [[ -z "$COMMON_LOADED" ]]; then
    SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
    source "$SCRIPT_DIR/common.sh"
fi

# Replication mode
INCREMENTAL_MODE="none"  # none, incremental (-i), replication (-I)
RECURSIVE_MODE=false     # Use -R for recursive sends

# Perform a full snapshot send/recv
# Usage: replicate_full <snapshot> <dest_prefix>
replicate_full() {
    local snapshot="$1"
    local dest_prefix="$2"
    local dest_path

    dest_path=$(build_dest_path "$snapshot" "$dest_prefix") || return 1

    log_info "Full send: $snapshot -> $dest_path"

    # Ensure parent datasets exist
    ensure_parent_datasets "$dest_path"

    if [[ "$DRY_RUN" == "true" ]]; then
        log_dry_run "zfs send $snapshot | zfs recv -F $dest_path"
        return 0
    fi

    # Check if destination already has this snapshot
    local dest_snapshot="${dest_path}@${snapshot#*@}"
    if snapshot_exists "$dest_snapshot"; then
        log_warn "Snapshot already exists at destination: $dest_snapshot (skipping)"
        return 0
    fi

    # Perform the send/recv with proper pipe error checking
    if run_zfs_pipe "" "-F" "$snapshot" "$dest_path"; then
        log_info "Successfully replicated: $snapshot"
        return 0
    else
        log_error "Failed to replicate: $snapshot"
        return 4
    fi
}

# Perform an incremental snapshot send/recv
# Usage: replicate_incremental <snapshot> <dest_prefix> [base_snapshot]
replicate_incremental() {
    local snapshot="$1"
    local dest_prefix="$2"
    local base_snapshot="${3:-}"
    local dest_path

    dest_path=$(build_dest_path "$snapshot" "$dest_prefix") || return 1

    # If no base provided, try to find the previous snapshot
    if [[ -z "$base_snapshot" ]]; then
        base_snapshot=$(get_previous_snapshot "$snapshot")
        if [[ -z "$base_snapshot" ]]; then
            log_warn "No previous snapshot found for $snapshot, falling back to full send"
            replicate_full "$snapshot" "$dest_prefix"
            return $?
        fi
    fi

    local base_snapname="${base_snapshot#*@}"
    log_info "Incremental send: $snapshot (base: @$base_snapname) -> $dest_path"

    # Ensure parent datasets exist
    ensure_parent_datasets "$dest_path"

    if [[ "$DRY_RUN" == "true" ]]; then
        log_dry_run "zfs send -i @$base_snapname $snapshot | zfs recv -F $dest_path"
        return 0
    fi

    # Check if base snapshot exists at destination
    local dest_base="${dest_path}@${base_snapname}"
    if ! snapshot_exists "$dest_base"; then
        log_warn "Base snapshot not found at destination: $dest_base"
        log_warn "Falling back to full send for: $snapshot"
        replicate_full "$snapshot" "$dest_prefix"
        return $?
    fi

    # Check if destination already has this snapshot
    local dest_snapshot="${dest_path}@${snapshot#*@}"
    if snapshot_exists "$dest_snapshot"; then
        log_warn "Snapshot already exists at destination: $dest_snapshot (skipping)"
        return 0
    fi

    # Perform the incremental send/recv with proper pipe error checking
    if run_zfs_pipe "-i @$base_snapname" "-F" "$snapshot" "$dest_path"; then
        log_info "Successfully replicated (incremental): $snapshot"
        return 0
    else
        log_error "Failed to replicate: $snapshot"
        return 4
    fi
}

# Perform a replication stream send/recv (includes all intermediary snapshots)
# Usage: replicate_stream <snapshot> <dest_prefix> [base_snapshot]
replicate_stream() {
    local snapshot="$1"
    local dest_prefix="$2"
    local base_snapshot="${3:-}"
    local dest_path

    dest_path=$(build_dest_path "$snapshot" "$dest_prefix") || return 1

    # If no base provided, try to find the previous snapshot
    if [[ -z "$base_snapshot" ]]; then
        base_snapshot=$(get_previous_snapshot "$snapshot")
        if [[ -z "$base_snapshot" ]]; then
            log_warn "No previous snapshot found for $snapshot, falling back to full send"
            replicate_full "$snapshot" "$dest_prefix"
            return $?
        fi
    fi

    local base_snapname="${base_snapshot#*@}"
    log_info "Replication stream: $snapshot (base: @$base_snapname) -> $dest_path"

    # Ensure parent datasets exist
    ensure_parent_datasets "$dest_path"

    if [[ "$DRY_RUN" == "true" ]]; then
        log_dry_run "zfs send -I @$base_snapname $snapshot | zfs recv -F $dest_path"
        return 0
    fi

    # Check if base snapshot exists at destination
    local dest_base="${dest_path}@${base_snapname}"
    if ! snapshot_exists "$dest_base"; then
        log_warn "Base snapshot not found at destination: $dest_base"
        log_warn "Falling back to full send for: $snapshot"
        replicate_full "$snapshot" "$dest_prefix"
        return $?
    fi

    # Perform the replication stream send/recv with proper pipe error checking
    if run_zfs_pipe_incremental "" "-F" "$base_snapname" "$snapshot" "$dest_path"; then
        log_info "Successfully replicated (stream): $snapshot"
        return 0
    else
        log_error "Failed to replicate: $snapshot"
        return 4
    fi
}

# Perform a recursive full snapshot send/recv
# Usage: replicate_recursive_full <snapshot> <dest_prefix>
replicate_recursive_full() {
    local snapshot="$1"
    local dest_prefix="$2"
    local dest_path

    dest_path=$(build_dest_path "$snapshot" "$dest_prefix") || return 1

    log_info "Recursive full send: $snapshot -> $dest_path"

    # Ensure parent datasets exist
    ensure_parent_datasets "$dest_path"

    if [[ "$DRY_RUN" == "true" ]]; then
        log_dry_run "zfs send -R $snapshot | zfs recv -Fu $dest_path"
        return 0
    fi

    # Perform the recursive send/recv with proper pipe error checking
    if run_zfs_pipe "-R" "-Fu" "$snapshot" "$dest_path"; then
        log_info "Successfully replicated (recursive): $snapshot"
        return 0
    else
        log_error "Failed to replicate: $snapshot"
        return 4
    fi
}

# Perform a recursive incremental send/recv
# Usage: replicate_recursive_incremental <snapshot> <dest_prefix> [base_snapshot]
replicate_recursive_incremental() {
    local snapshot="$1"
    local dest_prefix="$2"
    local base_snapshot="${3:-}"
    local dest_path

    dest_path=$(build_dest_path "$snapshot" "$dest_prefix") || return 1

    # Get the dataset (without snapshot part)
    local dataset="${snapshot%@*}"
    local snap_name="${snapshot#*@}"

    # If no base provided, try to find the previous snapshot
    if [[ -z "$base_snapshot" ]]; then
        base_snapshot=$(get_previous_snapshot "$snapshot")
        if [[ -z "$base_snapshot" ]]; then
            log_warn "No previous snapshot found for $snapshot, falling back to full recursive send"
            replicate_recursive_full "$snapshot" "$dest_prefix"
            return $?
        fi
    fi

    local base_snapname="${base_snapshot#*@}"
    log_info "Recursive incremental send: $snapshot (base: @$base_snapname) -> $dest_path"

    # Ensure parent datasets exist
    ensure_parent_datasets "$dest_path"

    if [[ "$DRY_RUN" == "true" ]]; then
        log_dry_run "zfs send -R -I @$base_snapname $snapshot | zfs recv -u $dest_path"
        return 0
    fi

    # Validate target snapshot exists on ALL datasets in tree
    if ! verify_snapshot_on_all "$dataset" "$snap_name"; then
        log_error "Target snapshot @$snap_name does not exist on all source datasets"
        log_error "Cannot perform recursive incremental - snapshot must exist on entire tree"
        return 3
    fi

    # Validate base snapshot exists on ALL datasets in tree
    if ! verify_snapshot_on_all "$dataset" "$base_snapname"; then
        log_error "Base snapshot @$base_snapname does not exist on all source datasets"
        log_error "Cannot perform recursive incremental - base must exist on entire tree"
        return 3
    fi

    # IMPORTANT: Don't use -F for incremental! It's destructive.
    # -F would destroy datasets that don't exist on source BEFORE recv completes
    # Just use -u (don't mount) for incremental receives
    if run_zfs_pipe_incremental "-R" "-u" "$base_snapname" "$snapshot" "$dest_path"; then
        log_info "Successfully replicated (recursive incremental): $snapshot"
        return 0
    else
        log_error "Failed to replicate: $snapshot"
        return 4
    fi
}

# Main replication function - routes to appropriate method
# Usage: replicate_snapshot <snapshot> <dest_prefix>
replicate_snapshot() {
    local snapshot="$1"
    local dest_prefix="$2"

    # Validate snapshot exists
    if ! validate_snapshot "$snapshot"; then
        return 3
    fi

    # Check if recursive mode
    if [[ "$RECURSIVE_MODE" == "true" ]]; then
        case "$INCREMENTAL_MODE" in
            incremental|replication)
                replicate_recursive_incremental "$snapshot" "$dest_prefix"
                ;;
            *)
                replicate_recursive_full "$snapshot" "$dest_prefix"
                ;;
        esac
        return $?
    fi

    # Non-recursive mode
    case "$INCREMENTAL_MODE" in
        incremental)
            replicate_incremental "$snapshot" "$dest_prefix"
            ;;
        replication)
            replicate_stream "$snapshot" "$dest_prefix"
            ;;
        *)
            replicate_full "$snapshot" "$dest_prefix"
            ;;
    esac
}

# Process a file of snapshots for replication
# Usage: replicate_from_file <file> <dest_prefix>
replicate_from_file() {
    local file="$1"
    local dest_prefix="$2"
    local success=0
    local failed=0
    local skipped=0

    log_info "Processing snapshot file: $file"
    log_info "Destination prefix: $dest_prefix"
    local mode_str="${INCREMENTAL_MODE:-full}"
    if [[ "$RECURSIVE_MODE" == "true" ]]; then
        mode_str="recursive $mode_str"
    fi
    log_info "Mode: $mode_str"

    if [[ "$DRY_RUN" == "true" ]]; then
        log_info "DRY-RUN MODE - No changes will be made"
    fi

    echo ""

    # Read and process each snapshot
    while IFS= read -r snapshot; do
        if [[ -z "$snapshot" ]]; then
            continue
        fi

        log_debug "Processing: $snapshot"

        if replicate_snapshot "$snapshot" "$dest_prefix"; then
            ((++success))
        else
            ((++failed))
        fi
    done < <(read_snapshot_list "$file")

    print_summary "$success" "$failed" "$skipped"

    if [[ "$failed" -gt 0 ]]; then
        return 1
    fi
    return 0
}

# List snapshots for a pool/dataset
# Usage: list_snapshots [pool/dataset]
list_snapshots() {
    local target="${1:-}"

    if [[ -n "$target" ]]; then
        zfs list -t snapshot -o name,creation,used,refer -r "$target" 2>/dev/null
    else
        zfs list -t snapshot -o name,creation,used,refer 2>/dev/null
    fi
}
