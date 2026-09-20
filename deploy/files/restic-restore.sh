#!/usr/bin/env bash
# ─────────────────────────────────────────────────────────────────────
# Homelab Restore Job  —  restore a snapshot from the restic repository
# on the CIFS share  (//gin/Public/koriander15-backup).
#
#   ./restic-restore.sh                 # snapshot 'latest' into /var/tmp (safe:
#                                       #   nothing live is touched)
#   ./restic-restore.sh <snapshot-id>   # a specific snapshot, same behaviour
#   ./restic-restore.sh --list          # show the available snapshots
#   ./restic-restore.sh --in-place --yes
#                                       # DESTRUCTIVE: stops the stack, restores
#                                       #   over /opt/homelab (+ /etc/netplan,
#                                       #   Arcane's volume) and starts it again
#
# The staging mode is the normal way back: restore, look at the result, copy
# what you need. --in-place additionally needs --yes, stops the stack first and
# prints the commands for replaying the PostgreSQL dumps afterwards.
# ─────────────────────────────────────────────────────────────────────
set -euo pipefail

# ── Load restic environment (repository, password, tag) ──────────────
ENV_FILE="${ENV_FILE:-/opt/homelab-backup/.restic-env}"
if [[ -f "${ENV_FILE}" ]]; then
    # shellcheck source=/dev/null
    source "${ENV_FILE}"
fi

# ── Configuration ────────────────────────────────────────────────────
BACKUP_TAG="${BACKUP_TAG:-homelab}"
# `-` instead of `:-`: unset -> /mnt/gin, explicitly empty -> skip the check.
MOUNT_POINT="${MOUNT_POINT-/mnt/gin}"
BACKUP_PATHS="${BACKUP_PATHS:-/opt/homelab}"
RESTORE_DIR="${RESTORE_DIR:-/var/tmp/homelab-restore}"
COMPOSE_DIR="${COMPOSE_DIR:-/opt/homelab/compose}"
COMPOSE_PROJECT="${COMPOSE_PROJECT:-homelab}"
DB_DUMP_DIR="${DB_DUMP_DIR:-/var/tmp/homelab-db-dumps}"

export RESTIC_CACHE_DIR="${RESTIC_CACHE_DIR:-/var/cache/restic}"

usage() {
    cat <<EOF
Usage: $0 [OPTIONS] [snapshot-id]

  snapshot-id       restic snapshot to restore (default: latest)
  --list, -l        list the snapshots in the repository and exit
  --in-place        restore over the live paths (stops the stack first!)
                    requires --yes
  --yes, -y         confirmation for --in-place
  --help, -h        this text

Everything is restored into the staging directory ${RESTORE_DIR}
unless --in-place is given.
EOF
    exit "${1:-1}"
}

MODE="staging"
SNAPSHOT="latest"
CONFIRMED="no"

while [[ $# -gt 0 ]]; do
    case "$1" in
        --list|-l)   MODE="list" ;;
        --in-place)  MODE="in-place" ;;
        --yes|-y)    CONFIRMED="yes" ;;
        --help|-h)   usage 0 ;;
        -*)          echo "Unknown option: $1" >&2; usage ;;
        *)           SNAPSHOT="$1" ;;
    esac
    shift
done

command -v restic >/dev/null 2>&1 || {
    echo "[restore] restic is not installed – install the 'restic' package." >&2
    exit 1
}
: "${RESTIC_REPOSITORY:?RESTIC_REPOSITORY is not set (see ${ENV_FILE})}"
: "${RESTIC_PASSWORD:?RESTIC_PASSWORD is not set (see ${ENV_FILE})}"

# ── The repository must be the mounted share ─────────────────────────
if [[ -n "${MOUNT_POINT}" ]]; then
    if ! mountpoint -q "${MOUNT_POINT}"; then
        echo "[restore] ${MOUNT_POINT} is not mounted – mounting it"
        mount "${MOUNT_POINT}" || true
    fi
    if ! mountpoint -q "${MOUNT_POINT}"; then
        echo "[restore] ERROR: ${MOUNT_POINT} is not mounted, ${RESTIC_REPOSITORY} is not the backup share." >&2
        exit 1
    fi
fi

# ── List mode ────────────────────────────────────────────────────────
if [[ "${MODE}" == "list" ]]; then
    restic unlock 2>/dev/null || true
    exec restic snapshots --tag "${BACKUP_TAG}"
fi

echo "[restore] repository ${RESTIC_REPOSITORY}"
restic unlock 2>/dev/null || true

# ── Staging restore (default): nothing live is touched ───────────────
if [[ "${MODE}" == "staging" ]]; then
    echo "[restore] restoring snapshot '${SNAPSHOT}' into ${RESTORE_DIR} …"
    rm -rf "${RESTORE_DIR}"
    mkdir -p "${RESTORE_DIR}"
    restic restore "${SNAPSHOT}" --tag "${BACKUP_TAG}" --target "${RESTORE_DIR}"

    echo
    echo "═══════════════════════════════════════════════════════════════"
    echo "  Restored to ${RESTORE_DIR}"
    echo
    echo "  Top level:"
    find "${RESTORE_DIR}" -maxdepth 2 -mindepth 1 -type d | sort | sed 's/^/    /'
    echo
    echo "  Size: $(du -sh "${RESTORE_DIR}" | cut -f1)"
    echo
    echo "  Copy back what you need, e.g. (first configured path):"
    echo "    rsync -a ${RESTORE_DIR}${BACKUP_PATHS%% *}/ ${BACKUP_PATHS%% *}/"
    echo "  or restore everything in place (stops the stack):"
    echo "    $0 --in-place --yes ${SNAPSHOT}"
    echo "═══════════════════════════════════════════════════════════════"
    exit 0
fi

# ── In-place restore: destructive, needs --yes ───────────────────────
if [[ "${CONFIRMED}" != "yes" ]]; then
    cat >&2 <<EOF
[restore] Refusing to restore in place without confirmation.

  This stops the whole stack (docker compose down) and writes the snapshot
  over the live paths:
$(printf '    %s\n' ${BACKUP_PATHS})

  Re-run with:  $0 --in-place --yes ${SNAPSHOT}
EOF
    exit 1
fi

echo "[restore] IN-PLACE restore of snapshot '${SNAPSHOT}' – stopping the stack"
if [[ -f "${COMPOSE_DIR}/docker-compose.yml" ]]; then
    ( cd "${COMPOSE_DIR}" && COMPOSE_PROJECT_NAME="${COMPOSE_PROJECT}" docker compose down )
else
    echo "[restore] WARNING: ${COMPOSE_DIR}/docker-compose.yml not found – bring the stack down yourself!" >&2
fi

include_args=()
for path in ${BACKUP_PATHS}; do
    include_args+=(--include "${path}")
done

echo "[restore] restoring $(printf '%s ' "${include_args[@]}")"
restic restore "${SNAPSHOT}" --tag "${BACKUP_TAG}" --target / "${include_args[@]}"

echo "[restore] starting the stack again"
if [[ -f "${COMPOSE_DIR}/docker-compose.yml" ]]; then
    ( cd "${COMPOSE_DIR}" && COMPOSE_PROJECT_NAME="${COMPOSE_PROJECT}" docker compose up -d )
fi

echo
echo "═══════════════════════════════════════════════════════════════"
echo "  In-place restore of '${SNAPSHOT}' complete – $(date)"
echo
echo "  The PostgreSQL dumps of that snapshot are now in ${DB_DUMP_DIR}:"
echo "    ls -l ${DB_DUMP_DIR}"
echo "  Replay one with (per container, user = POSTGRES_USER of that container):"
echo "    zcat ${DB_DUMP_DIR}/homelab-paperless-db.sql.gz | docker exec -i homelab-paperless-db psql -U paperless -d postgres"
echo "  (docker exec on the running container; the DBs are otherwise empty/stale"
echo "   after the file restore, because a hot copy of a cluster is not a dump.)"
echo "═══════════════════════════════════════════════════════════════"
