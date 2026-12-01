#!/bin/bash
set -euo pipefail

STORAGE_DIR="/mnt/data/storage"
STORAGE_SNAP_DIR="/mnt/data/.snapshots/storage"
STORAGE_KEEP_DAYS=7

DOCKER_DIR="/mnt/data/docker"
DOCKER_SNAP_DIR="/mnt/data/.snapshots/docker"
DOCKER_KEEP_DAYS=3

MODE="${1:-all}"
TIMESTAMP=$(date +%Y-%m-%d_%H-%M-%S)

cleanup_old_snapshots() {
    local snap_dir="$1"
    local prefix="$2"
    local keep_days="$3"
    local cutoff_date
    cutoff_date=$(date -d "-${keep_days} days" +%Y-%m-%d)

    for snap in "$snap_dir/${prefix}-"*; do
        [ -e "$snap" ] || continue
        local base snap_date
        base=$(basename "$snap")
        # Erwartet Format: <prefix>-YYYY-MM-DD_HH-MM-SS
        snap_date="${base#${prefix}-}"
        snap_date="${snap_date%%_*}"

        if [[ "$snap_date" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] && [[ "$snap_date" < "$cutoff_date" ]]; then
            btrfs subvolume delete "$snap"
        fi
    done
}

run_storage() {
    mkdir -p "$STORAGE_SNAP_DIR"
    btrfs subvolume snapshot -r "$STORAGE_DIR" "$STORAGE_SNAP_DIR/storage-$TIMESTAMP"
    cleanup_old_snapshots "$STORAGE_SNAP_DIR" "storage" "$STORAGE_KEEP_DAYS"
}

run_docker() {
    mkdir -p "$DOCKER_SNAP_DIR"
    btrfs subvolume snapshot -r "$DOCKER_DIR" "$DOCKER_SNAP_DIR/docker-$TIMESTAMP"
    cleanup_old_snapshots "$DOCKER_SNAP_DIR" "docker" "$DOCKER_KEEP_DAYS"
}

case "$MODE" in
    storage)
        run_storage
        ;;
    docker)
        run_docker
        ;;
    all)
        run_storage
        run_docker
        ;;
    *)
        echo "Usage: $0 {storage|docker|all}" >&2
        exit 1
        ;;
esac