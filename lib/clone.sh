#!/bin/bash
# clone.sh - ZFS clone and promote functions

# Source common functions if not already loaded
if [[ -z "$COMMON_LOADED" ]]; then
    SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
    source "$SCRIPT_DIR/common.sh"
fi

# Clone a snapshot to a new dataset
# Usage: clone_snapshot <snapshot> [clone_name]
clone_snapshot() {
    local snapshot="$1"
    local clone_name="${2:-}"
    local pool dataset snapname

    # Validate snapshot
    if ! validate_snapshot "$snapshot"; then
        return 3
    fi

    parse_snapshot "$snapshot" pool dataset snapname || return 1

    # Build default clone name if not provided
    if [[ -z "$clone_name" ]]; then
        local full_dataset
        if [[ -n "$dataset" ]]; then
            full_dataset="$pool/$dataset"
        else
            full_dataset="$pool"
        fi
        clone_name="${full_dataset}-clone"
    fi

    log_info "Cloning: $snapshot -> $clone_name"

    # Check if clone already exists
    if dataset_exists "$clone_name"; then
        log_error "Clone destination already exists: $clone_name"
        return 1
    fi

    if [[ "$DRY_RUN" == "true" ]]; then
        log_dry_run "zfs clone $snapshot $clone_name"
        return 0
    fi

    # Perform the clone
    if zfs clone "$snapshot" "$clone_name"; then
        log_info "Successfully cloned: $snapshot -> $clone_name"
        return 0
    else
        log_error "Failed to clone: $snapshot"
        return 4
    fi
}

# Promote a clone to become independent
# Usage: promote_clone <clone_name>
promote_clone() {
    local clone_name="$1"

    if ! validate_dataset "$clone_name"; then
        return 3
    fi

    log_info "Promoting clone: $clone_name"

    if [[ "$DRY_RUN" == "true" ]]; then
        log_dry_run "zfs promote $clone_name"
        return 0
    fi

    if zfs promote "$clone_name"; then
        log_info "Successfully promoted: $clone_name"
        return 0
    else
        log_error "Failed to promote: $clone_name"
        return 4
    fi
}

# Clone and promote to replace the original dataset
# Usage: clone_and_replace <snapshot>
clone_and_replace() {
    local snapshot="$1"
    local pool dataset snapname

    # Validate snapshot
    if ! validate_snapshot "$snapshot"; then
        return 3
    fi

    parse_snapshot "$snapshot" pool dataset snapname || return 1

    local full_dataset
    if [[ -n "$dataset" ]]; then
        full_dataset="$pool/$dataset"
    else
        full_dataset="$pool"
    fi

    local old_name="${full_dataset}-old-$(date +%Y%m%d%H%M%S)"

    log_info "Clone and replace: $snapshot -> $full_dataset"
    log_info "  Step 1: Rename $full_dataset -> $old_name"
    log_info "  Step 2: Clone $snapshot -> $full_dataset"
    log_info "  Step 3: Promote $full_dataset"

    if [[ "$DRY_RUN" == "true" ]]; then
        log_dry_run "zfs rename $full_dataset $old_name"
        log_dry_run "zfs clone $snapshot $full_dataset"
        log_dry_run "zfs promote $full_dataset"
        log_info "Note: After promotion, you can destroy $old_name if no longer needed"
        return 0
    fi

    # Step 1: Rename original dataset
    log_info "Step 1/3: Renaming original dataset..."
    if ! zfs rename "$full_dataset" "$old_name"; then
        log_error "Failed to rename original dataset"
        return 4
    fi

    # Step 2: Clone snapshot to original name
    log_info "Step 2/3: Cloning snapshot to original location..."
    if ! zfs clone "$snapshot" "$full_dataset"; then
        log_error "Failed to clone snapshot. Rolling back..."
        if zfs rename "$old_name" "$full_dataset"; then
            log_info "Rollback successful. Original dataset restored."
        else
            log_error "CRITICAL: Rollback failed! Original at: $old_name"
        fi
        return 4
    fi

    # Step 3: Promote the clone
    log_info "Step 3/3: Promoting clone..."
    if ! zfs promote "$full_dataset"; then
        log_error "Failed to promote clone. Rolling back..."
        # Rollback: destroy the clone, restore original name
        if zfs destroy "$full_dataset" 2>/dev/null && zfs rename "$old_name" "$full_dataset"; then
            log_info "Rollback successful. Original dataset restored."
        else
            log_error "CRITICAL: Rollback failed!"
            log_error "  Original dataset at: $old_name"
            log_error "  Failed clone at: $full_dataset"
            log_error "  Manual intervention required."
        fi
        return 4
    fi

    log_info "Successfully replaced $full_dataset with snapshot $snapname"
    log_warn "Old dataset preserved as: $old_name"
    log_warn "Run 'zfs destroy -r $old_name' to remove it when ready"

    return 0
}

# Clone snapshot from one pool to another (for tank/data cross-pool operations)
# Usage: clone_to_pool <snapshot> <target_pool>
clone_to_pool() {
    local snapshot="$1"
    local target_pool="$2"
    local pool dataset snapname

    # Validate snapshot
    if ! validate_snapshot "$snapshot"; then
        return 3
    fi

    parse_snapshot "$snapshot" pool dataset snapname || return 1

    # Build target path
    local target_dataset
    if [[ -n "$dataset" ]]; then
        target_dataset="$target_pool/$dataset"
    else
        target_dataset="$target_pool"
    fi

    local target_clone="${target_dataset}-clone"

    log_info "Cross-pool clone: $snapshot -> $target_clone"

    # For cross-pool cloning, we need to send/recv first, then the snapshot can be cloned
    # ZFS clone only works within the same pool

    if [[ "$pool" == "$target_pool" ]]; then
        # Same pool - direct clone
        clone_snapshot "$snapshot" "$target_clone"
        return $?
    fi

    # Different pool - need to replicate first
    log_info "Cross-pool operation requires replication first"

    if [[ "$DRY_RUN" == "true" ]]; then
        log_dry_run "zfs send $snapshot | zfs recv $target_dataset"
        log_dry_run "zfs clone ${target_dataset}@${snapname} $target_clone"
        return 0
    fi

    # Ensure parent exists
    ensure_parent_datasets "$target_dataset"

    # Replicate the snapshot
    if ! zfs send "$snapshot" | zfs recv -F "$target_dataset"; then
        log_error "Failed to replicate snapshot to $target_pool"
        return 4
    fi

    # Now clone from the replicated snapshot
    local replicated_snap="${target_dataset}@${snapname}"
    if ! zfs clone "$replicated_snap" "$target_clone"; then
        log_error "Failed to clone replicated snapshot"
        return 4
    fi

    log_info "Successfully cloned to: $target_clone"
    return 0
}

# Batch clone operation - clone multiple snapshots to live filesystems
# Usage: batch_clone <file> [-p|--promote]
batch_clone() {
    local file="$1"
    local promote="${2:-false}"
    local success=0
    local failed=0

    log_info "Batch clone from file: $file"
    if [[ "$promote" == "true" ]]; then
        log_info "Mode: Clone and replace (promote)"
    else
        log_info "Mode: Clone to new dataset"
    fi

    if [[ "$DRY_RUN" == "true" ]]; then
        log_info "DRY-RUN MODE - No changes will be made"
    fi

    echo ""

    while IFS= read -r snapshot; do
        if [[ -z "$snapshot" ]]; then
            continue
        fi

        log_debug "Processing: $snapshot"

        if [[ "$promote" == "true" ]]; then
            if clone_and_replace "$snapshot"; then
                ((++success))
            else
                ((++failed))
            fi
        else
            if clone_snapshot "$snapshot"; then
                ((++success))
            else
                ((++failed))
            fi
        fi

        echo ""
    done < <(read_snapshot_list "$file")

    print_summary "$success" "$failed"

    if [[ "$failed" -gt 0 ]]; then
        return 1
    fi
    return 0
}

# Strip N path components from a dataset path (used for recursive clone)
# Usage: clone_strip_path <path> <n>
clone_strip_path() {
    local path="$1"
    local n="$2"
    local result="$path"

    for ((i=0; i<n; i++)); do
        if [[ "$result" == */* ]]; then
            result="${result#*/}"
        else
            result=""
            break
        fi
    done

    echo "$result"
}

# Build clone destination path
# Usage: build_clone_dest <src_dataset> <dest_prefix> <strip_n>
build_clone_dest() {
    local src_dataset="$1"
    local dest_prefix="$2"
    local strip_n="${3:-0}"

    # Strip N components from source
    local remaining
    remaining=$(clone_strip_path "$src_dataset" "$strip_n")

    if [[ -z "$remaining" ]]; then
        echo "$dest_prefix"
    else
        echo "${dest_prefix}/${remaining}"
    fi
}

# Find latest snapshot common to all datasets in a tree
# Usage: find_clone_snapshot <dataset>
find_clone_snapshot() {
    local dataset="$1"

    # Get all datasets in tree
    local datasets
    mapfile -t datasets < <(zfs list -r -t filesystem -o name -H "$dataset" 2>/dev/null)

    if [[ ${#datasets[@]} -eq 0 ]]; then
        return 1
    fi

    # Get snapshot names from first dataset (sorted by creation)
    local first="${datasets[0]}"
    local candidates
    mapfile -t candidates < <(zfs list -t snapshot -o name -H -s creation "$first" 2>/dev/null | while read -r s; do echo "${s#*@}"; done)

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
        echo "${latest#*@}"
        return 0
    fi

    return 1
}

# Clone a dataset tree recursively with path remapping
# Usage: clone_recursive <src_dataset> <dest_prefix> <strip_n> [snapshot_name] [force]
clone_recursive() {
    local src_dataset="$1"
    local dest_prefix="$2"
    local strip_n="${3:-0}"
    local snap_name="${4:-}"
    local force="${5:-false}"

    # Detect if destination is a pool root (no slashes)
    local dest_is_pool_root=false
    if [[ "$dest_prefix" != */* ]]; then
        dest_is_pool_root=true
    fi

    # Detect if we need to skip the root dataset
    # This is needed when:
    # 1. Destination is a pool root (e.g., 'tank')
    # 2. Source is in the same pool (staging like 'tank/j1/tank')
    # Cloning to pool root would destroy the staging area
    local skip_root=false
    local src_pool="${src_dataset%%/*}"
    local dest_pool="${dest_prefix%%/*}"

    if [[ "$dest_is_pool_root" == "true" && "$src_pool" == "$dest_pool" ]]; then
        skip_root=true
        log_info "Pool root destination detected with same-pool staging"
        log_info "Will skip root dataset and only clone children (preserves staging)"
    fi

    # Validate source exists
    if [[ "$DRY_RUN" != "true" ]] && ! dataset_exists "$src_dataset"; then
        log_error "Source dataset does not exist: $src_dataset"
        return 3
    fi

    # Find snapshot if not specified
    if [[ -z "$snap_name" ]]; then
        snap_name=$(find_clone_snapshot "$src_dataset")
        if [[ -z "$snap_name" ]]; then
            log_error "No snapshots found in: $src_dataset"
            return 3
        fi
        log_info "Auto-detected snapshot: @$snap_name"
    fi

    # Remove @ prefix if present
    snap_name="${snap_name#@}"

    # Get all datasets in tree
    local datasets
    mapfile -t datasets < <(zfs list -r -t filesystem -o name -H "$src_dataset" 2>/dev/null)

    local child_count=${#datasets[@]}

    log_info "Recursive clone operation:"
    log_info "  Source: $src_dataset"
    log_info "  Snapshot: @$snap_name"
    log_info "  Strip components: $strip_n"
    log_info "  Destination prefix: $dest_prefix"
    log_info "  Datasets to clone: $child_count"
    if [[ "$force" == "true" ]]; then
        log_warn "  Force mode: existing destinations will be destroyed"
    fi

    # Show path mapping for root
    local root_dest
    root_dest=$(build_clone_dest "$src_dataset" "$dest_prefix" "$strip_n")
    if [[ "$skip_root" == "true" ]]; then
        log_info "  Root mapping: $src_dataset -> $root_dest (SKIPPED - pool root)"
    else
        log_info "  Root mapping: $src_dataset -> $root_dest"
    fi

    local success=0
    local failed=0
    local skipped=0
    local is_first=true
    local src_snap
    local dest_ds
    local src_mp
    local src_canmount
    local props_set
    local mp_info
    local mp_source
    local new_mp
    local path_after_pool

    # Clone each dataset in order (parents first)
    for ds in "${datasets[@]}"; do
        src_snap="${ds}@${snap_name}"
        dest_ds=$(build_clone_dest "$ds" "$dest_prefix" "$strip_n")

        # Skip root dataset if destination is pool root with same-pool staging
        # This preserves the staging area (e.g., tank/j1/tank) while cloning children
        if [[ "$skip_root" == "true" && "$is_first" == "true" ]]; then
            log_info "Skipping root: $ds (preserves staging at $src_dataset)"
            ((++skipped))
            is_first=false
            continue
        fi
        is_first=false

        log_info "Cloning: $ds@$snap_name -> $dest_ds"

        if [[ "$DRY_RUN" == "true" ]]; then
            if [[ "$force" == "true" ]] && dataset_exists "$dest_ds"; then
                log_dry_run "zfs destroy -r $dest_ds"
            fi
            log_dry_run "zfs clone $src_snap $dest_ds"
            # Show properties that would be set (calculate correct mountpoint)
            mp_info=$(zfs get -H -o value,source mountpoint "$ds" 2>/dev/null)
            src_mp="${mp_info%%	*}"
            mp_source="${mp_info#*	}"
            src_canmount=$(zfs get -H -o value canmount "$ds" 2>/dev/null)
            new_mp=""

            if [[ "$src_mp" == "legacy" || "$src_mp" == "none" ]]; then
                new_mp="$src_mp"
            elif [[ "$mp_source" == "local" && "$src_mp" != *"/j1/"* ]]; then
                new_mp="$src_mp"
            else
                path_after_pool="${dest_ds#*/}"
                if [[ "$path_after_pool" == zroot/* ]]; then
                    path_after_pool="${path_after_pool#zroot/}"
                elif [[ "$path_after_pool" == "zroot" ]]; then
                    path_after_pool=""
                fi
                [[ -n "$path_after_pool" ]] && new_mp="/$path_after_pool"
            fi

            if [[ -n "$new_mp" ]]; then
                log_dry_run "zfs set mountpoint=$new_mp $dest_ds"
                log_dry_run "zfs set mountpoint=none $ds  # unset source"
            fi
            if [[ -n "$src_canmount" && "$src_canmount" != "-" && "$src_canmount" != "on" ]]; then
                log_dry_run "zfs set canmount=$src_canmount $dest_ds"
            fi
            ((++success))
            continue
        fi

        # Validate snapshot exists
        if ! snapshot_exists "$src_snap"; then
            log_error "Snapshot does not exist: $src_snap"
            ((++failed))
            continue
        fi

        # Check if destination already exists
        if dataset_exists "$dest_ds"; then
            if [[ "$force" == "true" ]]; then
                log_warn "Destroying existing: $dest_ds"
                if ! zfs destroy -r "$dest_ds"; then
                    log_error "Failed to destroy existing destination: $dest_ds"
                    ((++failed))
                    continue
                fi
            else
                log_warn "Destination already exists, skipping: $dest_ds"
                ((++failed))
                continue
            fi
        fi

        # Ensure parent dataset exists
        ensure_parent_datasets "$dest_ds"

        # Perform the clone
        if zfs clone "$src_snap" "$dest_ds"; then
            # Get source mountpoint value and source (local/inherited)
            mp_info=$(zfs get -H -o value,source mountpoint "$ds" 2>/dev/null)
            src_mp="${mp_info%%	*}"
            mp_source="${mp_info#*	}"

            src_canmount=$(zfs get -H -o value canmount "$ds" 2>/dev/null)
            props_set=""
            new_mp=""

            # Determine correct mountpoint
            if [[ "$src_mp" == "legacy" || "$src_mp" == "none" ]]; then
                # Keep special values as-is
                new_mp="$src_mp"
            elif [[ "$mp_source" == "local" && "$src_mp" != *"/j1/"* ]]; then
                # Explicit local mountpoint without staging path - use as-is
                # (handles special cases like /var/lib/docker)
                new_mp="$src_mp"
            else
                # Inherited or contains staging path - calculate from dest
                path_after_pool="${dest_ds#*/}"

                # Strip zroot/ prefix if present (for tank pool structure)
                if [[ "$path_after_pool" == zroot/* ]]; then
                    path_after_pool="${path_after_pool#zroot/}"
                elif [[ "$path_after_pool" == "zroot" ]]; then
                    path_after_pool=""
                fi

                if [[ -n "$path_after_pool" ]]; then
                    new_mp="/$path_after_pool"
                fi
            fi

            # Set mountpoint on dest, then unset on source to avoid conflict
            if [[ -n "$new_mp" ]]; then
                if zfs set mountpoint="$new_mp" "$dest_ds" 2>/dev/null; then
                    props_set="mountpoint=$new_mp"
                    # Unset source mountpoint to prevent conflict
                    zfs set mountpoint=none "$ds" 2>/dev/null
                fi
            fi

            # Set canmount if not default
            if [[ -n "$src_canmount" && "$src_canmount" != "-" && "$src_canmount" != "on" ]]; then
                if zfs set canmount="$src_canmount" "$dest_ds" 2>/dev/null; then
                    [[ -n "$props_set" ]] && props_set="$props_set "
                    props_set="${props_set}canmount=$src_canmount"
                fi
            fi

            if [[ -n "$props_set" ]]; then
                log_info "  OK: $dest_ds ($props_set)"
            else
                log_info "  OK: $dest_ds"
            fi
            ((++success))
        else
            log_error "  FAILED: $dest_ds"
            ((++failed))
        fi
    done

    echo ""
    print_summary "$success" "$failed" "$skipped"

    if [[ "$failed" -gt 0 ]]; then
        return 1
    fi
    return 0
}

# Preview recursive clone operation (show path mappings)
# Usage: clone_preview <src_dataset> <dest_prefix> <strip_n>
clone_preview() {
    local src_dataset="$1"
    local dest_prefix="$2"
    local strip_n="${3:-0}"

    # Detect if root will be skipped
    local skip_root=false
    local src_pool="${src_dataset%%/*}"
    local dest_pool="${dest_prefix%%/*}"
    if [[ "$dest_prefix" != */* && "$src_pool" == "$dest_pool" ]]; then
        skip_root=true
    fi

    log_info "Clone preview for: $src_dataset"
    log_info "Destination prefix: $dest_prefix"
    log_info "Strip components: $strip_n"
    if [[ "$skip_root" == "true" ]]; then
        log_warn "Root dataset will be SKIPPED (pool root with same-pool staging)"
    fi
    echo ""

    # List all datasets and show mapping
    echo "Path mappings:"
    echo "=============="

    local datasets
    mapfile -t datasets < <(zfs list -r -t filesystem -o name -H "$src_dataset" 2>/dev/null)

    local is_first=true
    local dest
    for ds in "${datasets[@]}"; do
        dest=$(build_clone_dest "$ds" "$dest_prefix" "$strip_n")
        echo "  $ds"
        if [[ "$skip_root" == "true" && "$is_first" == "true" ]]; then
            echo "    -> $dest (SKIPPED - preserves staging)"
        else
            echo "    -> $dest"
        fi
        is_first=false
    done

    echo ""

    # Show available snapshots
    echo "Available snapshots in $src_dataset:"
    echo "====================================="
    local snaps
    mapfile -t snaps < <(zfs list -t snapshot -r -o name -H "$src_dataset" 2>/dev/null | while read -r s; do echo "${s#*@}"; done | sort -u)
    for s in "${snaps[@]}"; do
        echo "  @$s"
    done
}

# List clones for a dataset
# Usage: list_clones <dataset>
list_clones() {
    local dataset="$1"

    if [[ -z "$dataset" ]]; then
        log_error "Dataset required"
        return 2
    fi

    # Get origin property which shows what snapshot a clone was created from
    zfs list -t filesystem -o name,origin -r "${dataset%/*}" 2>/dev/null | \
        grep -v "^NAME" | \
        while read -r name origin; do
            if [[ "$origin" != "-" && "$origin" == *"$dataset"* ]]; then
                echo "$name (from $origin)"
            fi
        done
}
