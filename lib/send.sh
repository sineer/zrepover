#!/bin/bash
# send.sh - ZFS send/recv functions with path remapping

# Source common functions if not already loaded
if [[ -z "$COMMON_LOADED" ]]; then
    SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
    source "$SCRIPT_DIR/common.sh"
fi

# Strip N path components from a dataset path
# Usage: strip_path_components <path> <n>
# Example: strip_path_components "jBAK/j1/tank/data" 2 -> "tank/data"
strip_path_components() {
    local path="$1"
    local n="$2"
    local result="$path"

    for ((i=0; i<n; i++)); do
        if [[ "$result" == */* ]]; then
            result="${result#*/}"
        else
            # No more components to strip
            result=""
            break
        fi
    done

    echo "$result"
}

# Build send destination path
# Usage: build_send_dest <src_dataset> <dest_prefix> <strip_components>
# Example: build_send_dest "jBAK/j1/tank/data" "tank/j1" 3 -> "tank/j1/data"
build_send_dest() {
    local src_dataset="$1"
    local dest_prefix="$2"
    local strip_n="${3:-0}"

    # Remove snapshot part if present
    local src_path="${src_dataset%@*}"

    # Strip N components
    local remaining
    remaining=$(strip_path_components "$src_path" "$strip_n")

    if [[ -z "$remaining" ]]; then
        # All components stripped, just use dest prefix
        echo "$dest_prefix"
    else
        echo "${dest_prefix}/${remaining}"
    fi
}

# Get snapshot name from full snapshot path
# Usage: get_snap_part "pool/data@snap" -> "snap"
get_snap_part() {
    local snapshot="$1"
    echo "${snapshot#*@}"
}

# List all snapshots under a dataset recursively
# Usage: list_snapshots_recursive <dataset>
list_snapshots_recursive() {
    local dataset="$1"
    zfs list -t snapshot -r -o name -H "$dataset" 2>/dev/null
}

# Get unique snapshot names (without dataset path) from a dataset tree
# Usage: get_snapshot_names <dataset>
get_snapshot_names() {
    local dataset="$1"
    list_snapshots_recursive "$dataset" | while read -r snap; do
        get_snap_part "$snap"
    done | sort -u
}

# Find latest snapshot name common to all datasets in tree
# Usage: find_send_snapshot <dataset>
find_send_snapshot() {
    local dataset="$1"

    # Get all datasets
    local datasets
    mapfile -t datasets < <(zfs list -r -t filesystem -o name -H "$dataset" 2>/dev/null)

    if [[ ${#datasets[@]} -eq 0 ]]; then
        return 1
    fi

    # Get snapshot names from first dataset
    local first="${datasets[0]}"
    local candidates
    mapfile -t candidates < <(zfs list -t snapshot -o name -H -s creation "$first" 2>/dev/null | while read -r s; do get_snap_part "$s"; done)

    if [[ ${#candidates[@]} -eq 0 ]]; then
        return 1
    fi

    # Find latest that exists in all datasets (iterate from end)
    local snap_name
    local found_all

    for ((i=${#candidates[@]}-1; i>=0; i--)); do
        snap_name="${candidates[$i]}"
        found_all=true

        for ds in "${datasets[@]}"; do
            if ! zfs list -t snapshot -o name "${ds}@${snap_name}" &>/dev/null; then
                found_all=false
                break
            fi
        done

        if [[ "$found_all" == "true" ]]; then
            echo "$snap_name"
            return 0
        fi
    done

    # Fallback to latest from root dataset
    local latest
    latest=$(zfs list -t snapshot -o name -H -s creation "$dataset" 2>/dev/null | tail -1)
    if [[ -n "$latest" ]]; then
        get_snap_part "$latest"
        return 0
    fi

    return 1
}

# Find common snapshot that exists on ALL datasets in BOTH source and dest trees
# Usage: find_recursive_sync_base <src_dataset> <dest_dataset> <strip_n> <dest_prefix>
find_recursive_sync_base() {
    local src_dataset="$1"
    local dest_dataset="$2"
    local strip_n="$3"
    local dest_prefix="$4"

    # Get snapshot names from source root (sorted by creation)
    local candidates
    mapfile -t candidates < <(zfs list -t snapshot -o name -H -s creation "$src_dataset" 2>/dev/null | while read -r s; do echo "${s#*@}"; done)

    if [[ ${#candidates[@]} -eq 0 ]]; then
        return 1
    fi

    # Find latest snapshot that exists on ALL source AND dest datasets
    local snap_name
    local all_dest_have
    local src_datasets
    local dest_ds

    for ((i=${#candidates[@]}-1; i>=0; i--)); do
        snap_name="${candidates[$i]}"

        # Check source tree
        if ! verify_snapshot_on_all "$src_dataset" "$snap_name"; then
            log_debug "Snapshot @$snap_name missing on some source datasets"
            continue
        fi

        # Check destination tree - need to map each source dataset to dest
        all_dest_have=true
        mapfile -t src_datasets < <(zfs list -r -t filesystem -o name -H "$src_dataset" 2>/dev/null)

        for src_ds in "${src_datasets[@]}"; do
            dest_ds=$(build_send_dest "$src_ds" "$dest_prefix" "$strip_n")

            if dataset_exists "$dest_ds"; then
                if ! snapshot_exists "${dest_ds}@${snap_name}"; then
                    log_debug "Missing at dest: ${dest_ds}@${snap_name}"
                    all_dest_have=false
                    break
                fi
            fi
            # If dest doesn't exist, that's OK - it will be created by recv
        done

        if [[ "$all_dest_have" == "true" ]]; then
            echo "$snap_name"
            return 0
        fi
    done

    return 1
}

# Send a dataset tree with path remapping (zfs send -R | zfs recv)
# Usage: send_recursive <src_dataset> <dest_prefix> <strip_n> [snapshot_name]
send_recursive() {
    local src_dataset="$1"
    local dest_prefix="$2"
    local strip_n="${3:-0}"
    local snap_name="${4:-}"

    # Validate source exists
    if [[ "$DRY_RUN" != "true" ]] && ! dataset_exists "$src_dataset"; then
        log_error "Source dataset does not exist: $src_dataset"
        return 3
    fi

    # Find snapshot if not specified
    if [[ -z "$snap_name" ]]; then
        snap_name=$(find_send_snapshot "$src_dataset")
        if [[ -z "$snap_name" ]]; then
            log_error "No snapshots found in: $src_dataset"
            return 3
        fi
        log_info "Auto-detected snapshot: @$snap_name"
    fi

    # Remove @ prefix if present
    snap_name="${snap_name#@}"

    local src_snap="${src_dataset}@${snap_name}"
    local dest_dataset
    dest_dataset=$(build_send_dest "$src_dataset" "$dest_prefix" "$strip_n")

    # Count datasets
    local child_count
    child_count=$(zfs list -r -t filesystem -o name -H "$src_dataset" 2>/dev/null | wc -l)

    log_info "Send operation:"
    log_info "  Source: $src_dataset"
    log_info "  Snapshot: @$snap_name"
    log_info "  Strip components: $strip_n"
    log_info "  Destination: $dest_dataset"
    log_info "  Datasets in tree: $child_count"

    # Show path mapping example
    log_info "  Path mapping: $src_dataset -> $dest_dataset"

    # Ensure parent exists
    ensure_parent_datasets "$dest_dataset"

    if [[ "$DRY_RUN" == "true" ]]; then
        log_dry_run "zfs send -R $src_snap | zfs recv -Fu $dest_dataset"
        return 0
    fi

    # Validate source snapshot exists on ALL datasets in tree
    if ! verify_snapshot_on_all "$src_dataset" "$snap_name"; then
        log_error "Snapshot @$snap_name does not exist on all source datasets"
        log_error "Cannot perform recursive send - snapshot must exist on entire tree"
        return 3
    fi

    # Check if destination already exists
    if dataset_exists "$dest_dataset"; then
        log_warn "Destination exists: $dest_dataset"
        log_warn "Will attempt incremental send if possible"

        # Try to find common snapshot for incremental - checks ALL datasets
        local base_snap
        base_snap=$(find_recursive_sync_base "$src_dataset" "$dest_dataset" "$strip_n" "$dest_prefix")

        if [[ -n "$base_snap" ]]; then
            log_info "Found common snapshot for incremental: @$base_snap"
            log_info "Verified @$base_snap exists on all source and destination datasets"

            # IMPORTANT: Don't use -F for incremental! It's destructive.
            # -F would destroy datasets that don't exist on source BEFORE recv completes
            # Just use -u (don't mount) for incremental receives
            if run_zfs_pipe_incremental "-R" "-u" "$base_snap" "$src_snap" "$dest_dataset"; then
                log_info "Successfully sent (incremental): $src_dataset -> $dest_dataset"
                return 0
            else
                log_error "Incremental send failed"
                return 4
            fi
        else
            log_warn "No common snapshot found on ALL datasets in tree"
            log_warn "Use -F to force full send (destroys destination)"
            return 1
        fi
    fi

    # Perform full send (safe to use -Fu here since dest doesn't exist)
    if run_zfs_pipe "-R" "-Fu" "$src_snap" "$dest_dataset"; then
        log_info "Successfully sent: $src_dataset -> $dest_dataset"
        return 0
    else
        log_error "Failed to send: $src_dataset"
        return 4
    fi
}

# Send with force option (destroys existing destination)
# Usage: send_recursive_force <src_dataset> <dest_prefix> <strip_n> [snapshot_name]
send_recursive_force() {
    local src_dataset="$1"
    local dest_prefix="$2"
    local strip_n="${3:-0}"
    local snap_name="${4:-}"

    # Find snapshot if not specified
    if [[ -z "$snap_name" ]]; then
        snap_name=$(find_send_snapshot "$src_dataset")
        if [[ -z "$snap_name" ]]; then
            log_error "No snapshots found in: $src_dataset"
            return 3
        fi
        log_info "Auto-detected snapshot: @$snap_name"
    fi
    snap_name="${snap_name#@}"

    local src_snap="${src_dataset}@${snap_name}"
    local dest_dataset
    dest_dataset=$(build_send_dest "$src_dataset" "$dest_prefix" "$strip_n")

    # Count datasets
    local child_count
    child_count=$(zfs list -r -t filesystem -o name -H "$src_dataset" 2>/dev/null | wc -l)

    log_info "Force send operation:"
    log_info "  Source: $src_dataset"
    log_info "  Snapshot: @$snap_name"
    log_info "  Strip components: $strip_n"
    log_info "  Destination: $dest_dataset"
    log_info "  Datasets in tree: $child_count"
    log_warn "  Mode: FORCE (will destroy existing destination)"

    # Ensure parent exists
    ensure_parent_datasets "$dest_dataset"

    if [[ "$DRY_RUN" == "true" ]]; then
        if dataset_exists "$dest_dataset"; then
            log_dry_run "zfs destroy -r $dest_dataset"
        fi
        log_dry_run "zfs send -R $src_snap | zfs recv -Fu $dest_dataset"
        return 0
    fi

    # Validate source snapshot exists on ALL datasets in tree
    if ! verify_snapshot_on_all "$src_dataset" "$snap_name"; then
        log_error "Snapshot @$snap_name does not exist on all source datasets"
        log_error "Cannot perform recursive send - snapshot must exist on entire tree"
        return 3
    fi

    # Destroy existing destination if present
    if dataset_exists "$dest_dataset"; then
        log_warn "Destroying existing destination: $dest_dataset"
        if ! zfs destroy -r "$dest_dataset"; then
            log_error "Failed to destroy existing destination"
            return 4
        fi
    fi

    # Perform send (safe to use -Fu since dest was just destroyed or doesn't exist)
    if run_zfs_pipe "-R" "-Fu" "$src_snap" "$dest_dataset"; then
        log_info "Successfully sent: $src_dataset -> $dest_dataset"
        return 0
    else
        log_error "Failed to send: $src_dataset"
        return 4
    fi
}

# Preview send operation (show path mappings)
# Usage: send_preview <src_dataset> <dest_prefix> <strip_n>
send_preview() {
    local src_dataset="$1"
    local dest_prefix="$2"
    local strip_n="${3:-0}"

    log_info "Send preview for: $src_dataset"
    log_info "Destination prefix: $dest_prefix"
    log_info "Strip components: $strip_n"
    echo ""

    # List all datasets and show mapping
    echo "Path mappings:"
    echo "=============="

    local datasets
    mapfile -t datasets < <(zfs list -r -t filesystem -o name -H "$src_dataset" 2>/dev/null)

    for ds in "${datasets[@]}"; do
        local dest
        dest=$(build_send_dest "$ds" "$dest_prefix" "$strip_n")
        echo "  $ds"
        echo "    -> $dest"
    done

    echo ""

    # Show available snapshots
    echo "Available snapshots in $src_dataset:"
    echo "====================================="
    local snaps
    mapfile -t snaps < <(get_snapshot_names "$src_dataset")
    for s in "${snaps[@]}"; do
        echo "  @$s"
    done
}
