#!/bin/bash
# common.sh - Shared utility functions for zrep-clone

# Global variables
DRY_RUN=false
VERBOSE=false

# Colors for output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
CYAN='\033[0;36m'
NC='\033[0m' # No Color

# Logging functions
log_info() {
    echo -e "${GREEN}[INFO]${NC} $*"
}

log_warn() {
    echo -e "${YELLOW}[WARN]${NC} $*" >&2
}

log_error() {
    echo -e "${RED}[ERROR]${NC} $*" >&2
}

log_debug() {
    if [[ "$VERBOSE" == "true" ]]; then
        echo -e "${CYAN}[DEBUG]${NC} $*"
    fi
}

log_dry_run() {
    echo -e "${BLUE}[DRY-RUN]${NC} $*"
}

# Execute command with dry-run support
run_cmd() {
    if [[ "$DRY_RUN" == "true" ]]; then
        log_dry_run "$*"
        return 0
    else
        log_debug "Executing: $*"
        "$@"
        return $?
    fi
}

# Execute ZFS command with error handling
run_zfs() {
    local ret
    if [[ "$DRY_RUN" == "true" ]]; then
        log_dry_run "zfs $*"
        return 0
    else
        log_debug "Executing: zfs $*"
        zfs "$@"
        ret=$?
        if [[ $ret -ne 0 ]]; then
            log_error "ZFS command failed: zfs $*"
        fi
        return $ret
    fi
}

# Parse snapshot into components
# Usage: parse_snapshot "pool/dataset@snap" pool_var dataset_var snap_var
parse_snapshot() {
    local snapshot="$1"
    local -n _pool="$2"
    local -n _dataset="$3"
    local -n _snapname="$4"

    if [[ ! "$snapshot" =~ @ ]]; then
        log_error "Invalid snapshot format: $snapshot (missing @)"
        return 1
    fi

    local full_path="${snapshot%@*}"
    _snapname="${snapshot#*@}"
    _pool="${full_path%%/*}"
    _dataset="${full_path#*/}"

    # If dataset equals pool, it's a root dataset
    if [[ "$_dataset" == "$_pool" ]]; then
        _dataset=""
    fi

    return 0
}

# Validate snapshot exists
validate_snapshot() {
    local snapshot="$1"

    if [[ "$DRY_RUN" == "true" ]]; then
        log_debug "Skipping validation in dry-run mode: $snapshot"
        return 0
    fi

    if ! zfs list -t snapshot -o name "$snapshot" &>/dev/null; then
        log_error "Snapshot does not exist: $snapshot"
        return 3
    fi

    return 0
}

# Validate dataset exists
validate_dataset() {
    local dataset="$1"

    if [[ "$DRY_RUN" == "true" ]]; then
        log_debug "Skipping validation in dry-run mode: $dataset"
        return 0
    fi

    if ! zfs list -o name "$dataset" &>/dev/null; then
        log_error "Dataset does not exist: $dataset"
        return 3
    fi

    return 0
}

# Check if dataset exists (returns 0 if exists, 1 if not)
dataset_exists() {
    local dataset="$1"
    zfs list -o name "$dataset" &>/dev/null
}

# Check if snapshot exists (returns 0 if exists, 1 if not)
snapshot_exists() {
    local snapshot="$1"
    zfs list -t snapshot -o name "$snapshot" &>/dev/null
}

# Verify a snapshot exists on ALL datasets in a tree
# Usage: verify_snapshot_on_all <dataset> <snap_name>
# Returns 0 if snapshot exists on all, 1 if any missing
verify_snapshot_on_all() {
    local dataset="$1"
    local snap_name="$2"

    local datasets
    mapfile -t datasets < <(zfs list -r -t filesystem -o name -H "$dataset" 2>/dev/null)

    for ds in "${datasets[@]}"; do
        if ! snapshot_exists "${ds}@${snap_name}"; then
            log_debug "Missing snapshot: ${ds}@${snap_name}"
            return 1
        fi
    done

    return 0
}

# Get the previous snapshot for a dataset
# Returns the snapshot name that comes before the given one
get_previous_snapshot() {
    local snapshot="$1"
    local pool dataset snapname

    parse_snapshot "$snapshot" pool dataset snapname || return 1

    local full_dataset
    if [[ -n "$dataset" ]]; then
        full_dataset="$pool/$dataset"
    else
        full_dataset="$pool"
    fi

    # List all snapshots for this dataset, find the one before our target
    local prev_snap=""
    local found=false

    while IFS= read -r snap; do
        local current_snapname="${snap#*@}"
        if [[ "$current_snapname" == "$snapname" ]]; then
            found=true
            break
        fi
        prev_snap="$snap"
    done < <(zfs list -t snapshot -o name -s creation "$full_dataset" 2>/dev/null)

    if [[ "$found" == "true" && -n "$prev_snap" ]]; then
        echo "$prev_snap"
        return 0
    fi

    return 1
}

# Read snapshot list from file
# Filters comments and empty lines, validates format
read_snapshot_list() {
    local file="$1"

    if [[ ! -f "$file" ]]; then
        log_error "File not found: $file"
        return 1
    fi

    local line_num=0
    while IFS= read -r line || [[ -n "$line" ]]; do
        ((++line_num))

        # Remove comments (everything after #)
        line="${line%%#*}"

        # Trim leading and trailing whitespace only (preserve internal spaces if any)
        line="${line#"${line%%[![:space:]]*}"}"
        line="${line%"${line##*[![:space:]]}"}"

        # Skip empty lines
        if [[ -z "$line" ]]; then
            continue
        fi

        # Validate snapshot format
        if ! validate_snapshot_format "$line"; then
            log_warn "Skipping invalid entry at line $line_num: $line"
            continue
        fi

        echo "$line"
    done < "$file"
}

# Build destination path from source snapshot and dest prefix
# Example: build_dest_path "tank/data/docs@snap" "backup" -> "backup/data/docs"
build_dest_path() {
    local snapshot="$1"
    local dest_prefix="$2"
    local pool dataset snapname

    parse_snapshot "$snapshot" pool dataset snapname || return 1

    if [[ -n "$dataset" ]]; then
        echo "${dest_prefix}/${dataset}"
    else
        echo "${dest_prefix}"
    fi
}

# Create parent datasets if they don't exist
ensure_parent_datasets() {
    local dataset="$1"
    local parent="${dataset%/*}"

    if [[ "$parent" == "$dataset" ]]; then
        # No parent (root level)
        return 0
    fi

    if ! dataset_exists "$parent"; then
        log_info "Creating parent dataset: $parent"
        run_zfs create -p "$parent"
    fi
}

# Display a summary line
print_summary() {
    local success="$1"
    local failed="$2"
    local skipped="${3:-0}"

    echo ""
    echo "========================================="
    echo -e "  ${GREEN}Success:${NC} $success"
    if [[ "$failed" -gt 0 ]]; then
        echo -e "  ${RED}Failed:${NC}  $failed"
    fi
    if [[ "$skipped" -gt 0 ]]; then
        echo -e "  ${YELLOW}Skipped:${NC} $skipped"
    fi
    echo "========================================="
}

# Confirmation prompt
confirm() {
    local prompt="${1:-Are you sure?}"
    local response

    if [[ "$DRY_RUN" == "true" ]]; then
        return 0
    fi

    read -r -p "$prompt [y/N] " response
    case "$response" in
        [yY][eE][sS]|[yY])
            return 0
            ;;
        *)
            return 1
            ;;
    esac
}

# Check for root/sudo
check_privileges() {
    if [[ $EUID -ne 0 ]]; then
        log_warn "Not running as root. ZFS operations may fail."
        return 1
    fi
    return 0
}

# Check if a pool exists
# Usage: pool_exists <pool_name>
pool_exists() {
    local pool="$1"
    zpool list -H -o name "$pool" &>/dev/null
}

# Get pool name from dataset path
# Usage: get_pool_name <dataset>
get_pool_name() {
    local dataset="$1"
    echo "${dataset%%/*}"
}

# Get the relative path (without pool)
# Usage: get_relative_path <dataset>
get_relative_path() {
    local dataset="$1"
    local pool="${dataset%%/*}"

    if [[ "$dataset" == "$pool" ]]; then
        echo ""
    else
        echo "${dataset#*/}"
    fi
}

# Check if string is a pool name (no slashes)
# Usage: is_pool_root <name>
is_pool_root() {
    local name="$1"
    [[ ! "$name" =~ / ]]
}

# Format bytes to human readable
# Usage: format_size <bytes>
format_size() {
    local bytes="$1"
    if [[ $bytes -ge 1073741824 ]]; then
        echo "$(( bytes / 1073741824 ))G"
    elif [[ $bytes -ge 1048576 ]]; then
        echo "$(( bytes / 1048576 ))M"
    elif [[ $bytes -ge 1024 ]]; then
        echo "$(( bytes / 1024 ))K"
    else
        echo "${bytes}B"
    fi
}

# Validate snapshot format
# Usage: validate_snapshot_format <snapshot>
validate_snapshot_format() {
    local snap="$1"

    # Must contain @ separator
    if [[ ! "$snap" =~ @ ]]; then
        log_error "Invalid snapshot format (missing @): $snap"
        return 1
    fi

    # Validate characters - allow alphanumeric, underscore, dash, dot, slash, colon, percent
    # Format: pool/path@snapname
    if [[ ! "$snap" =~ ^[a-zA-Z0-9_][a-zA-Z0-9_./-]*@[a-zA-Z0-9_][a-zA-Z0-9_.:%-]*$ ]]; then
        log_error "Invalid snapshot format (invalid characters): $snap"
        return 1
    fi

    return 0
}

# Run ZFS send/recv pipeline with proper error checking
# Usage: run_zfs_pipe <send_args> <recv_args> <src_snapshot> <dest_dataset>
# Example: run_zfs_pipe "-R" "-Fu" "tank/data@snap" "backup/data"
run_zfs_pipe() {
    local send_flags="$1"
    local recv_flags="$2"
    local src_snap="$3"
    local dest_ds="$4"

    local send_cmd="zfs send ${send_flags} ${src_snap}"
    local recv_cmd="zfs recv ${recv_flags} ${dest_ds}"

    if [[ "$DRY_RUN" == "true" ]]; then
        log_dry_run "$send_cmd | $recv_cmd"
        return 0
    fi

    log_debug "Executing: $send_cmd | $recv_cmd"

    # Run pipeline and capture PIPESTATUS
    zfs send ${send_flags} "${src_snap}" 2>&1 | zfs recv ${recv_flags} "${dest_ds}" 2>&1
    local pipe_status=("${PIPESTATUS[@]}")

    if [[ ${pipe_status[0]} -ne 0 ]]; then
        log_error "zfs send failed (exit code: ${pipe_status[0]})"
        return 4
    fi

    if [[ ${pipe_status[1]} -ne 0 ]]; then
        log_error "zfs recv failed (exit code: ${pipe_status[1]})"
        return 4
    fi

    return 0
}

# Run ZFS incremental send/recv pipeline
# Usage: run_zfs_pipe_incremental <send_flags> <recv_flags> <base_snap> <src_snapshot> <dest_dataset>
run_zfs_pipe_incremental() {
    local send_flags="$1"
    local recv_flags="$2"
    local base_snap="$3"
    local src_snap="$4"
    local dest_ds="$5"

    local send_cmd="zfs send ${send_flags} -I @${base_snap} ${src_snap}"
    local recv_cmd="zfs recv ${recv_flags} ${dest_ds}"

    if [[ "$DRY_RUN" == "true" ]]; then
        log_dry_run "$send_cmd | $recv_cmd"
        return 0
    fi

    log_debug "Executing: $send_cmd | $recv_cmd"

    # Run pipeline and capture PIPESTATUS
    zfs send ${send_flags} -I "@${base_snap}" "${src_snap}" 2>&1 | zfs recv ${recv_flags} "${dest_ds}" 2>&1
    local pipe_status=("${PIPESTATUS[@]}")

    if [[ ${pipe_status[0]} -ne 0 ]]; then
        log_error "zfs send failed (exit code: ${pipe_status[0]})"
        return 4
    fi

    if [[ ${pipe_status[1]} -ne 0 ]]; then
        log_error "zfs recv failed (exit code: ${pipe_status[1]})"
        return 4
    fi

    return 0
}

# Trim leading and trailing whitespace from a string
# Usage: trim <string>
trim() {
    local str="$1"
    # Remove leading whitespace
    str="${str#"${str%%[![:space:]]*}"}"
    # Remove trailing whitespace
    str="${str%"${str##*[![:space:]]}"}"
    echo "$str"
}
