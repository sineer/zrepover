#!/bin/bash
#
# zrepover - ZFS Replication Takeover Tool
#
# Companion tool for zrep that enables system cloning and takeover
# from zrep snapshots. Stages snapshots to local pool, then creates
# space-efficient clones as live bootable filesystems.
#
# https://github.com/sineer/zrepover
#

set -eo pipefail

# Require Bash 4.3+ for mapfile and local -n (nameref)
if [[ "${BASH_VERSINFO[0]}" -lt 4 ]] || [[ "${BASH_VERSINFO[0]}" -eq 4 && "${BASH_VERSINFO[1]}" -lt 3 ]]; then
    echo "Error: Bash 4.3+ required (found ${BASH_VERSION})" >&2
    exit 1
fi

# Script directory and version
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
VERSION="1.0.0"

# Signal handling for graceful cleanup
cleanup() {
    local exit_code=$?
    if [[ $exit_code -ne 0 ]]; then
        echo "" >&2
        echo "[WARN] Operation interrupted (exit code: $exit_code)" >&2
        echo "[WARN] Check for partial transfers that may need cleanup." >&2
    fi
    exit $exit_code
}

trap cleanup SIGINT SIGTERM

# Mark common as loaded to prevent double-sourcing
COMMON_LOADED=1

# Source library files
source "$SCRIPT_DIR/lib/common.sh"
source "$SCRIPT_DIR/lib/replicate.sh"
source "$SCRIPT_DIR/lib/clone.sh"
source "$SCRIPT_DIR/lib/recursive.sh"
source "$SCRIPT_DIR/lib/send.sh"

# Show version
show_version() {
    echo "zrepover version $VERSION"
}

# Show usage
show_usage() {
    cat << 'EOF'
Usage: zrepover <command> [options]

ZFS Snapshot Replication and Clone Tool

Commands:
  send          Send snapshots with path remapping (zfs send -R | zfs recv)
  sync          Alias for 'send --strip 1' (simple pool-to-pool sync)
  clone         Clone snapshots to live filesystems
  takeover      Alias for 'clone -R -F' (recursive clone with force)
  replicate     Replicate snapshots from file list using zfs send/recv
  list          List available snapshots
  help          Show this help message
  version       Show version information

Use 'zrepover <command> --help' for more information about a command.
EOF
}

# Show replicate help
show_replicate_help() {
    cat << 'EOF'
Usage: zrepover replicate [options]

Replicate snapshots from a file list to a destination using zfs send/recv.

Options:
  -f, --file FILE       Input file with snapshot list (required)
  -d, --dest PREFIX     Destination pool/dataset prefix (required)
  -i, --incremental     Use incremental send (single snapshot base)
  -I, --replication     Use replication stream (all intermediary snapshots)
  -R, --recursive       Use recursive send (zfs send -R) for each snapshot
  -n, --dry-run         Show what would be done without executing
  -v, --verbose         Verbose output
  -h, --help            Show this help message

Examples:
  # Full replication
  zrepover replicate -f snapshots.txt -d backup

  # Incremental replication
  zrepover replicate -f snapshots.txt -d backup -i

  # Recursive replication (includes child datasets)
  zrepover replicate -f snapshots.txt -d backup -R

  # Recursive incremental
  zrepover replicate -f snapshots.txt -d backup -R -i

  # Dry-run mode
  zrepover replicate -f snapshots.txt -d backup -n

Input File Format:
  One snapshot per line: pool/dataset@snapname
  Lines starting with # are comments
  Empty lines are ignored

Note: For intelligent recursive sync without a file list, use 'zrepover sync' instead.
EOF
}

# Show clone help
show_clone_help() {
    cat << 'EOF'
Usage: zrepover clone <source> <dest> [options]

Clone snapshots to create live filesystems. Supports both single snapshot
cloning and recursive cloning of entire dataset trees.

Arguments:
  source                Source snapshot or dataset (for recursive clone)
  dest                  Destination (for recursive clone with --strip)

Options:
  -R, --recursive       Recursive clone of dataset tree (requires dest)
  -S, --strip N         Strip N path components from source (for -R)
  -s, --snapshot SNAP   Snapshot to clone (for -R, default: auto-detect)
  -F, --force           Force clone (destroy existing destinations)
  -c, --clone-name NAME Custom name for single clone
  -p, --promote         Clone and promote to replace original dataset
  -t, --target-pool     Target pool for cross-pool clone operations
  -P, --preview         Preview path mappings without executing
  -n, --dry-run         Show what would be done without executing
  -v, --verbose         Verbose output
  -h, --help            Show this help message

Single Snapshot Clone:
  # Clone to new dataset (creates pool/dataset-clone)
  zrepover clone tank/data@snap1

  # Clone with custom name
  zrepover clone tank/data@snap1 -c tank/data-restored

  # Clone and promote (replace original)
  zrepover clone tank/data@snap1 -p

Recursive Clone (with path stripping):
  # Clone entire tree to live filesystems
  zrepover clone tank/j1/tank tank --strip 2 -R

  # Force re-clone (destroys existing live FS)
  zrepover clone tank/j1/tank tank --strip 2 -R -F

  # Preview mappings first
  zrepover clone tank/j1/tank tank --strip 2 -R --preview

Note: Use 'takeover' command as shortcut for 'clone -R -F'
EOF
}

# Show takeover help
show_takeover_help() {
    cat << 'EOF'
Usage: zrepover takeover <source> <dest> [options]

Take over live filesystems with clones from staging area.
This is an alias for 'clone -R -F' (recursive clone with force).

Destroys existing destinations and replaces them with clones from snapshots.
This is Stage 2 of the two-stage laptop clone workflow.

SMART ROOT HANDLING: When destination is a pool root (e.g., 'tank') and source
is in the same pool (e.g., 'tank/j1/tank'), the root dataset is automatically
SKIPPED to preserve the staging area. Only children are cloned.

Arguments:
  source                Source dataset (staging area)
  dest                  Destination prefix (live filesystem)

Options:
  -S, --strip N         Strip N path components from source (default: 0)
  -s, --snapshot SNAP   Snapshot to clone (default: auto-detect latest)
  -P, --preview         Preview path mappings without executing
  -n, --dry-run         Show what would be done without executing
  -v, --verbose         Verbose output
  -h, --help            Show this help message

Examples:
  # Takeover from same-pool staging (root skipped, children cloned)
  zrepover takeover tank/j1/tank tank --strip 3

  # Preview what would happen
  zrepover takeover tank/j1/tank tank --strip 3 --preview

  # Takeover specific snapshot
  zrepover takeover tank/j1/tank tank --strip 3 -s zrep_000005

Two-Stage Laptop Clone Workflow:
  # Stage 1: Send to same-pool staging
  zrepover send jBAK/j1/tank tank/j1 --strip 2    # -> tank/j1/tank/*
  zrepover send jBAK/j1/data data/j1 --strip 2    # -> data/j1/data/*

  # Stage 2: Takeover (skips root, clones children, preserves staging)
  zrepover takeover tank/j1/tank tank --strip 3   # -> tank/ROOT, tank/home
  zrepover takeover data/j1/data data --strip 3   # -> data/backups

Alternative - Direct Send (no cloning needed):
  zrepover send jBAK/j1/tank tank --strip 3
  zrepover send jBAK/j1/data data --strip 3
EOF
}

# Show sync help
show_sync_help() {
    cat << 'EOF'
Usage: zrepover sync <source> <dest> [options]

Alias for 'send --strip 1'. Convenient for simple pool-to-pool sync
where source path component (pool name) is stripped.

Arguments:
  source                Source dataset (e.g., tank/data)
  dest                  Destination pool (e.g., backup)

Options:
  -s, --snapshot SNAP   Target snapshot name (default: auto-detect latest)
  -F, --force           Force send (destroys existing destination)
  -P, --preview         Preview path mappings without executing
  -n, --dry-run         Show what would be done without executing
  -v, --verbose         Verbose output
  -h, --help            Show this help message

Examples:
  # Sync tank/data to backup (strips 'tank', result: backup/data)
  zrepover sync tank/data backup

  # Sync specific snapshot
  zrepover sync tank/data backup -s autosnap_2024-01-06

  # Dry-run to preview
  zrepover sync tank/data backup -n

Path Mapping (--strip 1 implied):
  tank/data/docs -> backup/data/docs
  tank/home      -> backup/home

For more control over path stripping, use 'send' command directly:
  zrepover send tank/data backup --strip 1   # Same as sync
  zrepover send tank/data backup --strip 0   # Keep full path
EOF
}

# Show send help
show_send_help() {
    cat << 'EOF'
Usage: zrepover send <source> <dest> [options]

Send snapshots with path remapping using zfs send -R | zfs recv.
Use --strip to control how source paths map to destination paths.

Arguments:
  source                Source dataset (e.g., jBAK/j1/tank)
  dest                  Destination prefix (e.g., tank/j1)

Options:
  -S, --strip N         Strip N path components from source (default: 0)
  -s, --snapshot SNAP   Snapshot to send (default: auto-detect latest)
  -F, --force           Force send (destroys existing destination)
  -P, --preview         Preview path mappings without executing
  -n, --dry-run         Show what would be done without executing
  -v, --verbose         Verbose output
  -h, --help            Show this help message

Examples:
  # Send with path stripping (strip 2: jBAK/j1)
  zrepover send jBAK/j1/tank tank/j1 --strip 2

  # Preview path mappings first
  zrepover send jBAK/j1/tank tank/j1 --strip 2 --preview

  # Dry-run to see commands
  zrepover send jBAK/j1/tank tank/j1 --strip 2 -n

  # Force send (destroys existing destination)
  zrepover send jBAK/j1/tank tank/j1 --strip 2 -F

  # Send specific snapshot
  zrepover send jBAK/j1/tank tank/j1 --strip 2 -s zrep_000005

Path Mapping Examples:
  --strip 0: jBAK/j1/tank/data -> dest/jBAK/j1/tank/data
  --strip 1: jBAK/j1/tank/data -> dest/j1/tank/data
  --strip 2: jBAK/j1/tank/data -> dest/tank/data
  --strip 3: jBAK/j1/tank/data -> dest/data

Two-Stage Laptop Clone Workflow:
  # Stage 1: Send snapshots (preserves zrep_* for incremental updates)
  zrepover send jBAK/j1/tank tank/j1 --strip 2   # -> tank/j1/tank/*
  zrepover send jBAK/j1/data data/j1 --strip 2   # -> data/j1/data/*

  # Stage 2: Clone to live FS (creates bootable filesystems)
  zrepover clone tank/j1/tank tank --strip 2 -R  # -> tank/*
  zrepover clone data/j1/data data --strip 2 -R  # -> data/*

  # Incremental updates (after more zrep snapshots):
  zrepover send jBAK/j1/tank tank/j1 --strip 2   # Auto-detects base
EOF
}

# Show list help
show_list_help() {
    cat << 'EOF'
Usage: zrepover list [pool/dataset]

List available ZFS snapshots.

Arguments:
  pool/dataset          Optional: limit to specific pool or dataset

Options:
  -h, --help            Show this help message

Examples:
  # List all snapshots
  zrepover list

  # List snapshots in tank pool
  zrepover list tank

  # List snapshots for specific dataset
  zrepover list tank/data
EOF
}

# Parse and execute replicate command
cmd_replicate() {
    local file=""
    local dest=""
    INCREMENTAL_MODE="none"
    RECURSIVE_MODE=false
    DRY_RUN=false
    VERBOSE=false

    while [[ $# -gt 0 ]]; do
        case "$1" in
            -f|--file)
                file="$2"
                shift 2
                ;;
            -d|--dest)
                dest="$2"
                shift 2
                ;;
            -i|--incremental)
                INCREMENTAL_MODE="incremental"
                shift
                ;;
            -I|--replication)
                INCREMENTAL_MODE="replication"
                shift
                ;;
            -R|--recursive)
                RECURSIVE_MODE=true
                shift
                ;;
            -n|--dry-run)
                DRY_RUN=true
                shift
                ;;
            -v|--verbose)
                VERBOSE=true
                shift
                ;;
            -h|--help)
                show_replicate_help
                exit 0
                ;;
            *)
                log_error "Unknown option: $1"
                show_replicate_help
                exit 2
                ;;
        esac
    done

    # Validate required arguments
    if [[ -z "$file" ]]; then
        log_error "Missing required option: -f/--file"
        show_replicate_help
        exit 2
    fi

    if [[ -z "$dest" ]]; then
        log_error "Missing required option: -d/--dest"
        show_replicate_help
        exit 2
    fi

    if [[ ! -f "$file" ]]; then
        log_error "File not found: $file"
        exit 1
    fi

    # Check privileges (warning only)
    check_privileges

    # Execute replication
    replicate_from_file "$file" "$dest"
    exit $?
}

# Parse and execute clone command
cmd_clone() {
    local source=""
    local dest=""
    local clone_name=""
    local promote=false
    local target_pool=""
    local recursive=false
    local strip_n=0
    local snapshot=""
    local preview=false
    local force=false
    DRY_RUN=false
    VERBOSE=false

    # Parse arguments
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -R|--recursive)
                recursive=true
                shift
                ;;
            -S|--strip|--strip-components)
                strip_n="$2"
                shift 2
                ;;
            -s|--snapshot)
                snapshot="$2"
                shift 2
                ;;
            -c|--clone-name)
                clone_name="$2"
                shift 2
                ;;
            -p|--promote)
                promote=true
                shift
                ;;
            -t|--target-pool)
                target_pool="$2"
                shift 2
                ;;
            -F|--force)
                force=true
                shift
                ;;
            -P|--preview)
                preview=true
                shift
                ;;
            -n|--dry-run)
                DRY_RUN=true
                shift
                ;;
            -v|--verbose)
                VERBOSE=true
                shift
                ;;
            -h|--help)
                show_clone_help
                exit 0
                ;;
            -*)
                log_error "Unknown option: $1"
                show_clone_help
                exit 2
                ;;
            *)
                if [[ -z "$source" ]]; then
                    source="$1"
                elif [[ -z "$dest" ]]; then
                    dest="$1"
                else
                    log_error "Unexpected argument: $1"
                    show_clone_help
                    exit 2
                fi
                shift
                ;;
        esac
    done

    # Validate required arguments
    if [[ -z "$source" ]]; then
        log_error "Missing required argument: source"
        show_clone_help
        exit 2
    fi

    # Validate strip_n is a number
    if ! [[ "$strip_n" =~ ^[0-9]+$ ]]; then
        log_error "Invalid strip value: $strip_n (must be a number)"
        exit 2
    fi

    # Check privileges (warning only)
    check_privileges

    # Execute appropriate clone operation
    if [[ "$recursive" == "true" ]]; then
        # Recursive clone mode requires dest
        if [[ -z "$dest" ]]; then
            log_error "Recursive clone requires destination argument"
            show_clone_help
            exit 2
        fi

        if [[ "$preview" == "true" ]]; then
            clone_preview "$source" "$dest" "$strip_n"
            exit $?
        else
            clone_recursive "$source" "$dest" "$strip_n" "$snapshot" "$force"
            exit $?
        fi
    elif [[ -n "$target_pool" ]]; then
        clone_to_pool "$source" "$target_pool"
        exit $?
    elif [[ "$promote" == "true" ]]; then
        clone_and_replace "$source"
        exit $?
    else
        clone_snapshot "$source" "$clone_name"
        exit $?
    fi
}

# Parse and execute takeover command (alias for clone -R -F)
cmd_takeover() {
    local show_help=false

    # Check for help flag first
    for arg in "$@"; do
        if [[ "$arg" == "-h" || "$arg" == "--help" ]]; then
            show_help=true
            break
        fi
    done

    if [[ "$show_help" == "true" ]]; then
        show_takeover_help
        exit 0
    fi

    # Call cmd_clone with -R -F injected
    cmd_clone "$@" -R -F
}

# Parse and execute list command
cmd_list() {
    local target=""

    while [[ $# -gt 0 ]]; do
        case "$1" in
            -h|--help)
                show_list_help
                exit 0
                ;;
            *)
                if [[ -z "$target" && ! "$1" =~ ^- ]]; then
                    target="$1"
                    shift
                else
                    log_error "Unknown option: $1"
                    show_list_help
                    exit 2
                fi
                ;;
        esac
    done

    list_snapshots "$target"
    exit $?
}

# Parse and execute sync command (alias for send --strip 1)
cmd_sync() {
    local args=()
    local has_strip=false
    local show_help=false

    # Check for help flag first
    for arg in "$@"; do
        if [[ "$arg" == "-h" || "$arg" == "--help" ]]; then
            show_help=true
            break
        fi
    done

    if [[ "$show_help" == "true" ]]; then
        show_sync_help
        exit 0
    fi

    # Pass through all arguments, injecting --strip 1 if not specified
    for arg in "$@"; do
        if [[ "$arg" == "-S" || "$arg" == "--strip" || "$arg" == "--strip-components" ]]; then
            has_strip=true
        fi
        args+=("$arg")
    done

    # Inject --strip 1 if not explicitly set
    if [[ "$has_strip" == "false" ]]; then
        args+=("--strip" "1")
    fi

    # Call cmd_send with the modified arguments
    cmd_send "${args[@]}"
}

# Parse and execute send command
cmd_send() {
    local source=""
    local dest=""
    local strip_n=0
    local snapshot=""
    local force=false
    local preview=false
    DRY_RUN=false
    VERBOSE=false

    # Parse arguments
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -S|--strip|--strip-components)
                strip_n="$2"
                shift 2
                ;;
            -s|--snapshot)
                snapshot="$2"
                shift 2
                ;;
            -F|--force)
                force=true
                shift
                ;;
            -P|--preview)
                preview=true
                shift
                ;;
            -n|--dry-run)
                DRY_RUN=true
                shift
                ;;
            -v|--verbose)
                VERBOSE=true
                shift
                ;;
            -h|--help)
                show_send_help
                exit 0
                ;;
            -*)
                log_error "Unknown option: $1"
                show_send_help
                exit 2
                ;;
            *)
                if [[ -z "$source" ]]; then
                    source="$1"
                elif [[ -z "$dest" ]]; then
                    dest="$1"
                else
                    log_error "Unexpected argument: $1"
                    show_send_help
                    exit 2
                fi
                shift
                ;;
        esac
    done

    # Validate required arguments
    if [[ -z "$source" ]]; then
        log_error "Missing required argument: source"
        show_send_help
        exit 2
    fi

    if [[ -z "$dest" ]]; then
        log_error "Missing required argument: dest"
        show_send_help
        exit 2
    fi

    # Validate strip_n is a number
    if ! [[ "$strip_n" =~ ^[0-9]+$ ]]; then
        log_error "Invalid strip value: $strip_n (must be a number)"
        exit 2
    fi

    # Check privileges (warning only)
    check_privileges

    # Execute appropriate send operation
    if [[ "$preview" == "true" ]]; then
        send_preview "$source" "$dest" "$strip_n"
        exit $?
    elif [[ "$force" == "true" ]]; then
        send_recursive_force "$source" "$dest" "$strip_n" "$snapshot"
        exit $?
    else
        send_recursive "$source" "$dest" "$strip_n" "$snapshot"
        exit $?
    fi
}

# Main entry point
main() {
    if [[ $# -eq 0 ]]; then
        show_usage
        exit 0
    fi

    local command="$1"
    shift

    case "$command" in
        send)
            cmd_send "$@"
            ;;
        sync)
            cmd_sync "$@"
            ;;
        takeover)
            cmd_takeover "$@"
            ;;
        replicate)
            cmd_replicate "$@"
            ;;
        clone)
            cmd_clone "$@"
            ;;
        list)
            cmd_list "$@"
            ;;
        help|-h|--help)
            show_usage
            exit 0
            ;;
        version|-V|--version)
            show_version
            exit 0
            ;;
        *)
            log_error "Unknown command: $command"
            show_usage
            exit 2
            ;;
    esac
}

main "$@"
