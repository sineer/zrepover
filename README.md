# zrep-clone

A Bash tool for ZFS snapshot replication and cloning, designed to work with `zrep` snapshots for cloning system setups between machines (e.g., cloning a Gentoo laptop via USB SSD).

## Use Case

Replicate ZFS snapshots created by `zrep` from a backup pool (e.g., `jBAK` on USB SSD) to live pools (`tank`, `data`) on a target machine, then clone them to create bootable filesystems.

## Features

- **Send with Path Remapping**: Send `zrep` snapshots with `--strip` for flexible path mapping
- **Takeover Command**: One-command Stage 2 to replace live FS with clones
- **Recursive Clone**: Clone entire dataset trees to live filesystems with path stripping
- **Two-Stage Workflow**: Send (preserves snapshots) then Takeover (creates live FS)
- **Snapshot Replication**: Full and incremental `zfs send | zfs recv` on localhost
- **Multi-pool Support**: Works with both `tank` and `data` pools
- **Dry-run Mode**: Preview operations before executing
- **Auto-detection**: Automatically finds common snapshots (including `zrep_*` naming)

## Installation

```bash
git clone <repository-url>
cd zrep-clone
chmod +x zrep-clone.sh
```

Optionally, add to your PATH:
```bash
ln -s $(pwd)/zrep-clone.sh /usr/local/bin/zrep-clone
```

## Usage

### Commands Overview

```
zrep-clone.sh <command> [options]

Commands:
  send        Send snapshots with path remapping (zfs send -R | zfs recv)
  sync        Alias for 'send --strip 1' (simple pool-to-pool sync)
  clone       Clone snapshots to live filesystems
  takeover    Alias for 'clone -R -F' (recursive clone with force)
  replicate   Replicate snapshots from file list using zfs send/recv
  list        List available snapshots
  help        Show this help message
```

### Two-Stage Laptop Clone Workflow

This is the primary use case: clone a laptop setup via USB SSD.

**Stage 1: Send snapshots** (preserves `zrep_*` for incremental updates)
```bash
# Import USB SSD pool
zpool import jBAK

# Send from jBAK to local staging area
zrep-clone.sh send jBAK/j1/tank tank/j1 --strip 2   # -> tank/j1/tank/*
zrep-clone.sh send jBAK/j1/data data/j1 --strip 2   # -> data/j1/data/*
```

**Stage 2: Takeover live FS** (clones children, preserves staging)
```bash
# Takeover clones children to pool root, skips root to preserve staging
zrep-clone.sh takeover tank/j1/tank tank --strip 3  # -> tank/ROOT, tank/home, etc.
zrep-clone.sh takeover data/j1/data data --strip 3  # -> data/backups, etc.

# Export USB SSD and boot!
zpool export jBAK
```

**How it works:**
- When destination is a pool root (`tank`) and source is in the same pool (`tank/j1/tank`),
  the tool automatically **skips cloning the root** to preserve the staging area.
- Only children are cloned: `tank/j1/tank/ROOT` -> `tank/ROOT`, etc.
- The staging area `tank/j1/tank/*` with all snapshots remains intact for future incremental updates.

**Incremental updates** (after more zrep snapshots):
```bash
# Re-run send (auto-detects incremental)
zrep-clone.sh send jBAK/j1/tank tank/j1 --strip 2
zrep-clone.sh send jBAK/j1/data data/j1 --strip 2

# Re-run takeover (destroys old clones, creates new ones from latest snapshot)
zrep-clone.sh takeover tank/j1/tank tank --strip 3
zrep-clone.sh takeover data/j1/data data --strip 3
```

**Alternative: Direct Send (Simpler, No Cloning)**
```bash
# Send directly to live location (no staging, no clones)
zrep-clone.sh send jBAK/j1/tank tank --strip 3   # -> tank/*
zrep-clone.sh send jBAK/j1/data data --strip 3   # -> data/*
```

### Send (Snapshot Transfer with Path Remapping)

Send snapshots using `zfs send -R | zfs recv` with flexible path remapping:

```bash
# Send with path stripping (strip 2: jBAK/j1)
zrep-clone.sh send jBAK/j1/tank tank/j1 --strip 2

# Preview path mappings first
zrep-clone.sh send jBAK/j1/tank tank/j1 --strip 2 --preview

# Dry-run to see commands
zrep-clone.sh send jBAK/j1/tank tank/j1 --strip 2 -n

# Force send (destroys existing destination)
zrep-clone.sh send jBAK/j1/tank tank/j1 --strip 2 -F

# Send specific snapshot
zrep-clone.sh send jBAK/j1/tank tank/j1 --strip 2 -s zrep_000005
```

**Options:**
| Option | Long | Description |
|--------|------|-------------|
| `-S` | `--strip` | Strip N path components from source |
| `-s` | `--snapshot` | Target snapshot name (default: auto-detect) |
| `-F` | `--force` | Force send (destroys existing destination) |
| `-P` | `--preview` | Preview path mappings without executing |
| `-n` | `--dry-run` | Show commands without executing |
| `-v` | `--verbose` | Verbose output |

**Path Mapping Examples:**
```
Source: jBAK/j1/tank/data with dest: tank/j1

--strip 0: -> tank/j1/jBAK/j1/tank/data
--strip 1: -> tank/j1/j1/tank/data
--strip 2: -> tank/j1/tank/data  (correct for staging)
--strip 3: -> tank/j1/data
```

### Takeover (Stage 2 - Clone to Live FS)

Take over live filesystems with clones from staging area. Alias for `clone -R -F`.

**Destroys existing destinations** and replaces them with space-efficient clones.

**Smart Root Handling**: When destination is a pool root (e.g., `tank`) and source is
in the same pool (e.g., `tank/j1/tank`), the tool automatically skips the root dataset
to preserve the staging area. Only children are cloned.

**Property Preservation**: After cloning, automatically sets `mountpoint` and `canmount`
properties from source to destination. This preserves:
- `mountpoint=legacy` for root filesystems (mounted by initramfs)
- `mountpoint=/path` for explicit mount paths
- `canmount=noauto` for datasets not auto-mounted by ZFS

```bash
# Takeover from same-pool staging (safe - root is skipped)
zrep-clone.sh takeover tank/j1/tank tank --strip 3

# Preview what would happen
zrep-clone.sh takeover tank/j1/tank tank --strip 3 --preview

# Takeover specific snapshot
zrep-clone.sh takeover tank/j1/tank tank --strip 3 -s zrep_000005

# Dry-run mode
zrep-clone.sh takeover tank/j1/tank tank --strip 3 -n
```

**Options:**
| Option | Long | Description |
|--------|------|-------------|
| `-S` | `--strip` | Strip N path components from source |
| `-s` | `--snapshot` | Snapshot to clone (default: auto-detect latest) |
| `-P` | `--preview` | Preview path mappings without executing |
| `-n` | `--dry-run` | Show commands without executing |
| `-v` | `--verbose` | Verbose output |

**Path Mapping (--strip 3, pool root destination):**
```
Source: tank/j1/tank with dest: tank

tank/j1/tank           -> tank (SKIPPED - preserves staging)
tank/j1/tank/ROOT      -> tank/ROOT (cloned)
tank/j1/tank/home      -> tank/home (cloned)
```

### Sync (Simple Pool-to-Pool)

Alias for `send --strip 1`. Convenient for simple pool-to-pool sync:

```bash
# Sync tank/data to backup (strips 'tank', result: backup/data)
zrep-clone.sh sync tank/data backup

# Sync specific snapshot
zrep-clone.sh sync tank/data backup -s autosnap_2024-01-06

# Dry-run to preview
zrep-clone.sh sync tank/data backup -n
```

**Path Mapping (--strip 1 implied):**
```
tank/data/docs -> backup/data/docs
tank/home      -> backup/home
```

### Clone (Snapshots to Live Filesystems)

Clone snapshots to create live filesystems. Supports both single snapshot cloning and recursive cloning:

**Single Snapshot Clone:**
```bash
# Clone to new dataset (creates pool/dataset-clone)
zrep-clone.sh clone tank/data@snap1

# Clone with custom name
zrep-clone.sh clone tank/data@snap1 -c tank/data-restored

# Clone and promote (replace original)
zrep-clone.sh clone tank/data@snap1 -p
```

**Recursive Clone (with path stripping):**
```bash
# Clone entire tree to live filesystems
zrep-clone.sh clone tank/j1/tank tank --strip 2 -R

# Force re-clone (destroys existing live FS)
zrep-clone.sh clone tank/j1/tank tank --strip 2 -R -F

# Preview mappings first
zrep-clone.sh clone tank/j1/tank tank --strip 2 -R --preview
```

**Options:**
| Option | Long | Description |
|--------|------|-------------|
| `-R` | `--recursive` | Recursive clone of dataset tree |
| `-S` | `--strip` | Strip N path components from source (for -R) |
| `-s` | `--snapshot` | Snapshot to clone (default: auto-detect latest) |
| `-F` | `--force` | Force clone (destroy existing destinations) |
| `-c` | `--clone-name` | Custom clone dataset name (single clone) |
| `-p` | `--promote` | Promote clone to replace original dataset |
| `-P` | `--preview` | Preview path mappings without executing |
| `-n` | `--dry-run` | Show commands without executing |
| `-v` | `--verbose` | Verbose output |

### Replicate (File-Based Replication)

Replicate snapshots from a file list to a destination pool:

```bash
# Full replication (all snapshots in file)
zrep-clone.sh replicate -f snapshots.txt -d backup

# Incremental replication (uses previous snapshot as base)
zrep-clone.sh replicate -f snapshots.txt -d backup -i

# Recursive replication (includes child datasets)
zrep-clone.sh replicate -f snapshots.txt -d backup -R

# Dry-run mode
zrep-clone.sh replicate -f snapshots.txt -d backup -n
```

### List Snapshots

```bash
# List all snapshots
zrep-clone.sh list

# List snapshots in specific pool
zrep-clone.sh list tank

# List snapshots matching pattern
zrep-clone.sh list tank/data
```

## Complete Laptop Clone Example

Source laptop has `zrep` creating recursive snapshots on USB SSD (`jBAK` pool):
```
jBAK/j1/tank/ROOT/gentoo@zrep_000001
jBAK/j1/tank/ROOT/gentoo@zrep_000002
jBAK/j1/tank/home@zrep_000001
jBAK/j1/tank/home@zrep_000002
jBAK/j1/data/backups@zrep_000001
...
```

### Two-Stage Workflow (Recommended)

**On target laptop:**

```bash
# 1. Import USB SSD pool
zpool import jBAK

# 2. Preview what will happen
zrep-clone.sh send jBAK/j1/tank tank/j1 --strip 2 --preview
zrep-clone.sh takeover tank/j1/tank tank --strip 3 --preview

# 3. Stage 1: Send to same-pool staging
zrep-clone.sh send jBAK/j1/tank tank/j1 --strip 2    # -> tank/j1/tank/*
zrep-clone.sh send jBAK/j1/data data/j1 --strip 2    # -> data/j1/data/*

# 4. Stage 2: Takeover (skips root, clones children only)
zrep-clone.sh takeover tank/j1/tank tank --strip 3   # -> tank/ROOT, tank/home
zrep-clone.sh takeover data/j1/data data --strip 3   # -> data/backups

# 5. Export USB SSD
zpool export jBAK

# 6. Boot from tank pool!
```

**Result:**
```
tank/j1/tank/*    (staging area with all snapshots - preserved!)
tank/ROOT/gentoo  (clone from tank/j1/tank/ROOT/gentoo@zrep_000002)
tank/home         (clone from tank/j1/tank/home@zrep_000002)
data/j1/data/*    (staging area with all snapshots - preserved!)
data/backups      (clone from data/j1/data/backups@zrep_000002)
```

### Direct Send (Simpler Alternative)

```bash
# 1. Import USB SSD pool
zpool import jBAK

# 2. Send directly to live location (no staging, no clones)
zrep-clone.sh send jBAK/j1/tank tank --strip 3
zrep-clone.sh send jBAK/j1/data data --strip 3

# 3. Export USB SSD and boot!
zpool export jBAK
```

**Future incremental updates:**
```bash
# Two-stage: Re-run both stages
zrep-clone.sh send jBAK/j1/tank tank/j1 --strip 2
zrep-clone.sh takeover tank/j1/tank tank --strip 3   # Destroys old clones, creates new

# Direct send: Just re-run send
zrep-clone.sh send jBAK/j1/tank tank --strip 3   # Auto-detects incremental
```

## Input File Format

The snapshot list file (for `replicate` command) should contain one snapshot per line:

```
# Example snapshots.txt
tank/data/documents@autosnap_2024-01-06_00:00
tank/data/documents@autosnap_2024-01-07_00:00
tank/data/photos@weekly-2024-01
data/backups/system@manual-backup
```

- Lines starting with `#` are treated as comments
- Empty lines are ignored
- Each line must be a valid ZFS snapshot identifier

## Requirements

- ZFS utilities (`zfs` command)
- Bash 4.3+ (required for `mapfile` and `local -n`)
- Root/sudo privileges for ZFS operations

## File Structure

```
zrep-clone/
├── README.md              # This file
├── zrep-clone.sh          # Main CLI script
├── lib/
│   ├── common.sh          # Shared utilities
│   ├── replicate.sh       # Replication functions
│   ├── recursive.sh       # Recursive sync functions
│   ├── send.sh            # Send with path remapping
│   └── clone.sh           # Clone functions (including recursive)
└── examples/
    └── snapshots.txt      # Example input file
```

## Exit Codes

| Code | Meaning |
|------|---------|
| 0 | Success |
| 1 | General error |
| 2 | Invalid arguments |
| 3 | Snapshot not found |
| 4 | ZFS command failed |
| 5 | Permission denied |

## Safety Features

This tool includes several safety mechanisms to prevent data loss:

### Recursive Send/Receive Safety
- **Snapshot validation**: Before recursive operations, verifies target snapshot exists on ALL datasets in the tree
- **Base snapshot validation**: For incremental sends, validates base snapshot exists on ALL source AND destination datasets
- **No destructive incremental**: Incremental receives use `-u` (unmount) instead of `-F` (force) to prevent accidental deletion of datasets not in the source

### Clone Safety
- **Smart root skipping**: When cloning to a pool root with same-pool staging (e.g., `takeover tank/j1/tank tank --strip 3`), the root dataset is automatically skipped to preserve the staging area
- **Property preservation**: Automatically sets `mountpoint` and `canmount` from source after cloning (critical for bootable systems)
- **Preview mode**: Use `--preview` to see path mappings before executing
- **Dry-run mode**: Use `-n` to see exact commands without executing

### General Safety
- **Dry-run support**: All destructive operations support `-n` flag
- **Clear logging**: All operations are logged with color-coded status
- **Exit on validation failure**: Operations abort early if validation fails, before any destructive action

## License

MIT License
