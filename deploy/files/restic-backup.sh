#!/usr/bin/env bash
# ─────────────────────────────────────────────────────────────────────
# Homelab Backup Job  —  restic snapshot of the homelab data onto the
# CIFS share on `gin`  (//gin/Public/koriander15-backup).
#
#   • PostgreSQL dumps FIRST: the clusters' data directories are part of the
#     file backup as well, but a hot copy of a running cluster is not a backup
#     you can rely on — the dumps are. They are staged locally, included in the
#     snapshot, and removed afterwards.
#   • The CIFS mount is re-checked on every run. If the share is not mounted,
#     the mount point is just an empty directory on the local disk and restic
#     would cheerfully fill it up: fail loudly instead.
#   • Retention matches the other restic jobs in this environment
#     (30 daily / 8 weekly / 12 monthly, pruned).
#   • Notifications via Uptime Kuma push monitor (optional: UPTIME_KUMA_URL).
#
# Configuration lives in /opt/homelab-backup/.restic-env, rendered by Ansible
# from deploy/group_vars/all.yml. Every value has a default here, so the script
# can also be run by hand:
#     /opt/homelab-backup/restic-backup.sh
# ─────────────────────────────────────────────────────────────────────
set -euo pipefail

# ── Load restic environment (repository, password, paths, retention) ──
ENV_FILE="${ENV_FILE:-/opt/homelab-backup/.restic-env}"
if [[ -f "${ENV_FILE}" ]]; then
    # shellcheck source=/dev/null
    source "${ENV_FILE}"
fi

# ── Configuration (override via environment) ─────────────────────────
BACKUP_PATHS="${BACKUP_PATHS:-/opt/homelab}"
BACKUP_EXCLUDES="${BACKUP_EXCLUDES:-}"
BACKUP_TAG="${BACKUP_TAG:-homelab}"
# MOUNT_POINT uses `-` (not `:-`): unset falls back to /mnt/gin, an explicitly
# empty value disables the mount check (for a local repository, e.g. in tests).
MOUNT_POINT="${MOUNT_POINT-/mnt/gin}"
DB_DUMP="${DB_DUMP:-true}"
DB_DUMP_DIR="${DB_DUMP_DIR:-/var/tmp/homelab-db-dumps}"
RETENTION_DAILY="${RETENTION_DAILY:-30}"
RETENTION_WEEKLY="${RETENTION_WEEKLY:-8}"
RETENTION_MONTHLY="${RETENTION_MONTHLY:-12}"
LOG_FILE="${LOG_FILE:-/var/log/homelab-backup.log}"

# restic's cache is churn, not backup: keep it on the local disk, never on the
# share (a cache on CIFS is slow and would fight with the repository).
export RESTIC_CACHE_DIR="${RESTIC_CACHE_DIR:-/var/cache/restic}"

# ── Notification helpers (Uptime Kuma push monitor) ──────────────────
notify_uptime_kuma() {
    local status="$1"
    local message="$2"
    if [[ -n "${UPTIME_KUMA_URL:-}" ]]; then
        curl -sf --max-time 10 --connect-timeout 5 --get "${UPTIME_KUMA_URL}" \
            --data-urlencode "status=${status}" \
            --data-urlencode "msg=${message}" || true
    fi
}

notify_error() {
    local message="$1"
    echo "[backup] ERROR: ${message}"
    notify_uptime_kuma "down" "${message}"
}

notify_success() {
    echo "[backup] Done – $(date)"
    notify_uptime_kuma "up" "OK"
}

# ── Error trap ───────────────────────────────────────────────────────
cleanup_on_error() {
    local exit_code=$?
    rm -rf "${DB_DUMP_DIR:-}" 2>/dev/null || true
    notify_error "Backup failed at $(date) with exit code ${exit_code}. Check ${LOG_FILE} for details."
    exit "${exit_code}"
}
trap cleanup_on_error ERR

# ── Sanity checks ────────────────────────────────────────────────────
command -v restic >/dev/null 2>&1 || {
    echo "[backup] restic is not installed – install the 'restic' package." >&2
    exit 1
}
: "${RESTIC_REPOSITORY:?RESTIC_REPOSITORY is not set (see ${ENV_FILE})}"
: "${RESTIC_PASSWORD:?RESTIC_PASSWORD is not set (see ${ENV_FILE})}"

# ── The backup target must be the mounted share, not a local directory ─
ensure_mount() {
    [[ -n "${MOUNT_POINT}" ]] || return 0
    if ! mountpoint -q "${MOUNT_POINT}"; then
        echo "[backup] ${MOUNT_POINT} is not mounted – mounting it"
        mount "${MOUNT_POINT}" || true
    fi
    if ! mountpoint -q "${MOUNT_POINT}"; then
        notify_error "${MOUNT_POINT} is not mounted: refusing to write into a local directory that just looks like the backup share. Check 'mount ${MOUNT_POINT}'."
        exit 1
    fi
}

# ── PostgreSQL: dump every running postgres container ────────────────
dump_databases() {
    [[ "${DB_DUMP}" == "true" ]] || {
        echo "[backup] database dumps disabled (DB_DUMP=${DB_DUMP})"
        return 0
    }
    command -v docker >/dev/null 2>&1 || {
        echo "[backup] docker not available – skipping database dumps"
        return 0
    }

    rm -rf "${DB_DUMP_DIR}"
    mkdir -p "${DB_DUMP_DIR}"

    local container image user
    while read -r container; do
        [[ -n "${container}" ]] || continue
        image=$(docker inspect --format '{{.Config.Image}}' "${container}" 2>/dev/null || echo "")
        case "${image}" in
            postgres*) ;;
            *) continue ;;
        esac
        # The postgres image keeps POSTGRES_USER in the container environment.
        user=$(docker exec "${container}" printenv POSTGRES_USER 2>/dev/null || echo "postgres")
        echo "[backup] pg_dumpall from ${container} (user ${user})"
        docker exec "${container}" pg_dumpall -U "${user}" | gzip > "${DB_DUMP_DIR}/${container}.sql.gz"
        if [[ ! -s "${DB_DUMP_DIR}/${container}.sql.gz" ]]; then
            notify_error "Empty database dump from ${container} – aborting."
            exit 1
        fi
    done < <(docker ps --filter "status=running" --format '{{.Names}}')

    if [[ -z "$(ls -A "${DB_DUMP_DIR}" 2>/dev/null)" ]]; then
        echo "[backup] no running postgres containers found – no dumps written"
        rmdir "${DB_DUMP_DIR}" 2>/dev/null || true
    fi
}

# ── Assemble the path list (missing paths are skipped) ───────────────
collect_paths() {
    local path
    for path in ${BACKUP_PATHS}; do
        if [[ -e "${path}" ]]; then
            printf '%s\n' "${path}"
        else
            echo "[backup] skipping missing path ${path}" >&2
        fi
    done
    if [[ "${DB_DUMP}" == "true" && -d "${DB_DUMP_DIR}" ]]; then
        printf '%s\n' "${DB_DUMP_DIR}"
    fi
}

echo "[backup] $(date) – repository ${RESTIC_REPOSITORY}"
ensure_mount

# ── 1. Clear stale locks from crashed runs / initialise the repo ─────
restic unlock 2>/dev/null || true
if ! restic snapshots >/dev/null 2>&1; then
    echo "[backup] initialising restic repository at ${RESTIC_REPOSITORY}"
    restic init
fi

# ── 2. Database dumps ────────────────────────────────────────────────
dump_databases

# ── 3. File backup ───────────────────────────────────────────────────
mapfile -t PATHS < <(collect_paths)
if [[ "${#PATHS[@]}" -eq 0 ]]; then
    notify_error "No paths to back up (BACKUP_PATHS=${BACKUP_PATHS})."
    exit 1
fi

backup_args=(backup "${PATHS[@]}" --tag "${BACKUP_TAG}")
for pattern in ${BACKUP_EXCLUDES}; do
    backup_args+=(--exclude "${pattern}")
done

echo "[backup] running restic backup: ${PATHS[*]}"
restic "${backup_args[@]}"

# ── 4. Drop the local dump copies again ──────────────────────────────
rm -rf "${DB_DUMP_DIR}"

# ── 5. Retention policy (same numbers as the other restic jobs) ──────
echo "[backup] applying retention policy (daily ${RETENTION_DAILY} / weekly ${RETENTION_WEEKLY} / monthly ${RETENTION_MONTHLY})"
restic forget --group-by '' \
    --keep-daily "${RETENTION_DAILY}" \
    --keep-weekly "${RETENTION_WEEKLY}" \
    --keep-monthly "${RETENTION_MONTHLY}" \
    --prune

# ── 6. Success notification ──────────────────────────────────────────
restic snapshots --latest 1
notify_success
