#!/bin/bash
# recursive.sh - Intelligent recursive ZFS sync functions

# Source common functions if not already loaded
if [[ -z "$COMMON_LOADED" ]]; then
    SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
    source "$SCRIPT_DIR/common.sh"
fi

# Get all child datasets of a parent (recursive tree)
# Usage: get_dataset_tree <dataset>
get_dataset_tree() {
    local dataset="$1"

    if [[ "$DRY_RUN" == "true" ]]; then
        log_debug "Would list datasets under: $dataset"
        echo "$dataset"
        return 0
    fi

    zfs list -r -t filesystem -o name -H "$dataset" 2>/dev/null
}

# Count child datasets
# Usage: count_child_datasets <dataset>
count_child_datasets() {
    local dataset="$1"
    get_dataset_tree "$dataset" | wc -l
}

# Get all snapshots for a dataset (not recursive)
# Usage: get_dataset_snapshots <dataset>
get_dataset_snapshots() {
    local dataset="$1"
    zfs list -t snapshot -o name -H -s creation "$dataset" 2>/dev/null
}

# Get the latest snapshot for a dataset
# Usage: get_latest_snapshot <dataset>
get_latest_snapshot() {
    local dataset="$1"
    zfs list -t snapshot -o name -H -s creation "$dataset" 2>/dev/null | tail -1
}

# Get just the snapshot name (part after @)
# Usage: get_snapname <snapshot>
get_snapname() {
    local snapshot="$1"
    echo "${snapshot#*@}"
}

# Find common snapshot name present in all datasets of a tree
# Usage: find_common_snapshot <root_dataset>
# Returns: snapshot name (without @) that exists in all descendants
find_common_snapshot() {
    local root_dataset="$1"
    local datasets
    local first_dataset=""
    local candidate_snaps=()
    local common_snap=""

    # Get all datasets in tree
    mapfile -t datasets < <(get_dataset_tree "$root_dataset")

    if [[ ${#datasets[@]} -eq 0 ]]; then
        log_error "No datasets found under: $root_dataset"
        return 1
    fi

    log_debug "Analyzing ${#datasets[@]} datasets for common snapshots"

    # Get snapshots from first dataset as candidates
    first_dataset="${datasets[0]}"
    mapfile -t candidate_snaps < <(get_dataset_snapshots "$first_dataset" | while read -r snap; do get_snapname "$snap"; done)

    if [[ ${#candidate_snaps[@]} -eq 0 ]]; then
        log_error "No snapshots found in: $first_dataset"
        return 1
    fi

    # For each candidate, check if it exists in all other datasets
    # Start from the latest (end of array) and work backwards
    local snap_name
    local found_in_all

    for ((i=${#candidate_snaps[@]}-1; i>=0; i--)); do
        snap_name="${candidate_snaps[$i]}"
        found_in_all=true

        for ds in "${datasets[@]}"; do
            if ! zfs list -t snapshot -o name "${ds}@${snap_name}" &>/dev/null; then
                found_in_all=false
                break
            fi
        done

        if [[ "$found_in_all" == "true" ]]; then
            common_snap="$snap_name"
            break
        fi
    done

    if [[ -z "$common_snap" ]]; then
        log_warn "No common snapshot found across all datasets"
        return 1
    fi

    echo "$common_snap"
    return 0
}

# Find the latest common snapshot between source and destination
# Usage: find_sync_base <src_dataset> <dest_dataset>
find_sync_base() {
    local src_dataset="$1"
    local dest_dataset="$2"

    if [[ "$DRY_RUN" == "true" ]]; then
        log_debug "Would find sync base between $src_dataset and $dest_dataset"
        return 1
    fi

    # Get snapshots from both sides
    local src_snaps dest_snaps

    mapfile -t src_snaps < <(get_dataset_snapshots "$src_dataset" | while read -r s; do get_snapname "$s"; done)
    mapfile -t dest_snaps < <(get_dataset_snapshots "$dest_dataset" | while read -r s; do get_snapname "$s"; done)

    if [[ ${#dest_snaps[@]} -eq 0 ]]; then
        log_debug "No snapshots at destination"
        return 1
    fi

    # Find the latest snapshot that exists on both sides
    # Start from latest source snapshot
    local snap

    for ((i=${#src_snaps[@]}-1; i>=0; i--)); do
        snap="${src_snaps[$i]}"
        for dest_snap in "${dest_snaps[@]}"; do
            if [[ "$snap" == "$dest_snap" ]]; then
                echo "$snap"
                return 0
            fi
        done
    done

    return 1
}

# Detect the optimal sync strategy
# Usage: detect_sync_strategy <src_dataset> <dest_pool>
# Returns: "full" or "incremental:base_snap"
detect_sync_strategy() {
    local src_dataset="$1"
    local dest_pool="$2"

    # Build destination path
    local src_pool="${src_dataset%%/*}"
    local src_path="${src_dataset#*/}"
    local dest_dataset

    if [[ "$src_path" == "$src_dataset" ]]; then
        # Root dataset
        dest_dataset="$dest_pool"
    else
        dest_dataset="$dest_pool/$src_path"
    fi

    log_debug "Checking sync strategy: $src_dataset -> $dest_dataset"

    # Check if destination exists
    if ! dataset_exists "$dest_dataset"; then
        log_debug "Destination doesn't exist, need full send"
        echo "full"
        return 0
    fi

    # Try to find common snapshot
    local base_snap
    base_snap=$(find_sync_base "$src_dataset" "$dest_dataset")

    if [[ -n "$base_snap" ]]; then
        log_debug "Found common snapshot: $base_snap"
        echo "incremental:$base_snap"
        return 0
    fi

    echo "full"
    return 0
}

# Build destination dataset path from source
# Usage: build_recursive_dest <src_dataset> <dest_pool>
build_recursive_dest() {
    local src_dataset="$1"
    local dest_pool="$2"

    local src_pool="${src_dataset%%/*}"
    local src_path="${src_dataset#*/}"

    if [[ "$src_path" == "$src_dataset" ]]; then
        # Source is pool root
        echo "$dest_pool"
    else
        echo "$dest_pool/$src_path"
    fi
}

# Perform recursive full send
# Usage: sync_recursive_full <src_dataset> <dest_pool> [snapshot_name]
sync_recursive_full() {
    local src_dataset="$1"
    local dest_pool="$2"
    local snap_name="${3:-}"

    # If no snapshot specified, find the latest common one
    if [[ -z "$snap_name" ]]; then
        snap_name=$(find_common_snapshot "$src_dataset")
        if [[ -z "$snap_name" ]]; then
            # Fallback to latest snapshot of root dataset
            local latest
            latest=$(get_latest_snapshot "$src_dataset")
            snap_name=$(get_snapname "$latest")
        fi
    fi

    # Remove @ prefix if present
    snap_name="${snap_name#@}"

    local src_snap="${src_dataset}@${snap_name}"
    local dest_dataset
    dest_dataset=$(build_recursive_dest "$src_dataset" "$dest_pool")

    local child_count
    child_count=$(count_child_datasets "$src_dataset")

    log_info "Recursive full sync: $src_dataset@$snap_name -> $dest_dataset"
    log_info "  Datasets in tree: $child_count"

    # Ensure parent exists at destination
    ensure_parent_datasets "$dest_dataset"

    if [[ "$DRY_RUN" == "true" ]]; then
        log_dry_run "zfs send -R $src_snap | zfs recv -Fu $dest_dataset"
        return 0
    fi

    # Validate source snapshot exists
    if ! snapshot_exists "$src_snap"; then
        log_error "Source snapshot does not exist: $src_snap"
        return 3
    fi

    # Perform recursive send with proper pipe error checking
    if run_zfs_pipe "-R" "-Fu" "$src_snap" "$dest_dataset"; then
        log_info "Successfully synced: $src_dataset -> $dest_dataset"
        return 0
    else
        log_error "Failed to sync: $src_dataset"
        return 4
    fi
}

# Perform recursive incremental send
# Usage: sync_recursive_incremental <src_dataset> <dest_pool> <target_snap> [base_snap]
sync_recursive_incremental() {
    local src_dataset="$1"
    local dest_pool="$2"
    local target_snap="${3:-}"
    local base_snap="${4:-}"

    local dest_dataset
    dest_dataset=$(build_recursive_dest "$src_dataset" "$dest_pool")

    # Auto-detect base snapshot if not provided
    if [[ -z "$base_snap" ]]; then
        local strategy
        strategy=$(detect_sync_strategy "$src_dataset" "$dest_pool")

        if [[ "$strategy" == "full" ]]; then
            log_warn "No base snapshot found, falling back to full sync"
            sync_recursive_full "$src_dataset" "$dest_pool" "$target_snap"
            return $?
        fi

        base_snap="${strategy#incremental:}"
    fi

    # Remove @ prefix if present
    base_snap="${base_snap#@}"
    target_snap="${target_snap#@}"

    # If no target specified, find latest common snapshot
    if [[ -z "$target_snap" ]]; then
        target_snap=$(find_common_snapshot "$src_dataset")
        if [[ -z "$target_snap" ]]; then
            local latest
            latest=$(get_latest_snapshot "$src_dataset")
            target_snap=$(get_snapname "$latest")
        fi
    fi

    local src_snap="${src_dataset}@${target_snap}"
    local child_count
    child_count=$(count_child_datasets "$src_dataset")

    log_info "Recursive incremental sync: $src_dataset"
    log_info "  Base: @$base_snap -> Target: @$target_snap"
    log_info "  Destination: $dest_dataset"
    log_info "  Datasets in tree: $child_count"

    if [[ "$DRY_RUN" == "true" ]]; then
        log_dry_run "zfs send -R -I @$base_snap $src_snap | zfs recv -u $dest_dataset"
        return 0
    fi

    # Validate target snapshot exists on ALL datasets in tree
    if ! verify_snapshot_on_all "$src_dataset" "$target_snap"; then
        log_error "Target snapshot @$target_snap does not exist on all source datasets"
        log_error "Cannot perform recursive incremental - snapshot must exist on entire tree"
        return 3
    fi

    # Validate base snapshot exists on ALL datasets in tree
    if ! verify_snapshot_on_all "$src_dataset" "$base_snap"; then
        log_error "Base snapshot @$base_snap does not exist on all source datasets"
        log_error "Cannot perform recursive incremental - base must exist on entire tree"
        return 3
    fi

    # IMPORTANT: Don't use -F for incremental! It's destructive.
    # -F would destroy datasets that don't exist on source BEFORE recv completes
    # Just use -u (don't mount) for incremental receives
    if run_zfs_pipe_incremental "-R" "-u" "$base_snap" "$src_snap" "$dest_dataset"; then
        log_info "Successfully synced (incremental): $src_dataset -> $dest_dataset"
        return 0
    else
        log_error "Failed to sync: $src_dataset"
        return 4
    fi
}

# Main intelligent sync function - auto-detects best strategy
# Usage: sync_smart <src_dataset> <dest_pool> [options]
sync_smart() {
    local src_dataset="$1"
    local dest_pool="$2"
    local target_snap="${3:-}"
    local force_incremental="${4:-false}"

    # Validate source dataset exists
    if [[ "$DRY_RUN" != "true" ]] && ! dataset_exists "$src_dataset"; then
        log_error "Source dataset does not exist: $src_dataset"
        return 3
    fi

    log_info "Analyzing $src_dataset for sync..."

    local child_count
    child_count=$(count_child_datasets "$src_dataset")
    log_info "Found $child_count dataset(s) in hierarchy"

    # Find target snapshot
    if [[ -z "$target_snap" ]]; then
        target_snap=$(find_common_snapshot "$src_dataset")
        if [[ -z "$target_snap" ]]; then
            local latest
            latest=$(get_latest_snapshot "$src_dataset")
            if [[ -z "$latest" ]]; then
                log_error "No snapshots found in $src_dataset"
                return 3
            fi
            target_snap=$(get_snapname "$latest")
            log_warn "No common snapshot found, using latest: @$target_snap"
        else
            log_info "Latest common snapshot: @$target_snap"
        fi
    fi

    # Detect strategy
    local strategy
    strategy=$(detect_sync_strategy "$src_dataset" "$dest_pool")
    log_info "Detected strategy: $strategy"

    if [[ "$strategy" == "full" ]] || [[ "$force_incremental" == "false" && "$strategy" == "full" ]]; then
        sync_recursive_full "$src_dataset" "$dest_pool" "$target_snap"
    else
        local base_snap="${strategy#incremental:}"
        log_info "Incremental base: @$base_snap"
        sync_recursive_incremental "$src_dataset" "$dest_pool" "$target_snap" "$base_snap"
    fi
}

# Sync entire pool
# Usage: sync_pool <src_pool> <dest_pool>
sync_pool() {
    local src_pool="$1"
    local dest_pool="$2"
    local incremental="${3:-false}"
    local target_snap="${4:-}"

    # Validate source pool exists
    if [[ "$DRY_RUN" != "true" ]] && ! pool_exists "$src_pool"; then
        log_error "Source pool does not exist: $src_pool"
        return 3
    fi

    log_info "Pool sync: $src_pool -> $dest_pool"

    # Get all root-level datasets in the pool
    local datasets
    if ! mapfile -t datasets < <(zfs list -r -t filesystem -o name -H "$src_pool" -d 1 2>/dev/null); then
        log_error "Failed to list datasets in pool: $src_pool"
        return 1
    fi

    if [[ ${#datasets[@]} -eq 0 ]]; then
        log_error "No datasets found in pool: $src_pool"
        return 1
    fi

    log_info "Found ${#datasets[@]} root dataset(s) in $src_pool"

    local success=0
    local failed=0

    for ds in "${datasets[@]}"; do
        echo ""
        log_info "Processing: $ds"

        if [[ "$incremental" == "true" ]]; then
            if sync_smart "$ds" "$dest_pool" "$target_snap" "true"; then
                ((++success))
            else
                ((++failed))
            fi
        else
            if sync_smart "$ds" "$dest_pool" "$target_snap" "false"; then
                ((++success))
            else
                ((++failed))
            fi
        fi
    done

    print_summary "$success" "$failed"

    if [[ "$failed" -gt 0 ]]; then
        return 1
    fi
    return 0
}
