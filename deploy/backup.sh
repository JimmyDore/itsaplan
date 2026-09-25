#!/usr/bin/env bash
# Sauvegarde nocturne d'itsaplan vers Cloudflare R2.
#
# Lancé par /etc/cron.d/itsaplan-backup (installé par la CI seulement si les secrets R2
# sont présents), à travers hub-run pour que hub.jimmydore.fr voie chaque run. Rien
# n'est installé sur l'hôte : pg_dump tourne dans itsaplan-postgres, rclone dans un
# conteneur éphémère.
#
#   1. base : `pg_dump -Fc` dans itsaplan-postgres (cohérent, jamais de copie brute du
#      volume), copié vers r2:$R2_BUCKET/$R2_PREFIX/<YYYYMMDD_HHMMSS>/itsaplan.dump ;
#   2. pièces jointes : le bucket RustFS lu par son API S3 (fichiers en clair, pas le
#      format interne du volume), copié vers .../<YYYYMMDD_HHMMSS>/attachments/ ;
#   3. purge des objets de plus de 365 jours sous le préfixe.
#
# Logs sur stdout/stderr (le cron les redirige). Slack seulement en cas d'échec.
set -euo pipefail

PG_CONTAINER="${PG_CONTAINER:-itsaplan-postgres}"
S3_NETWORK="${S3_NETWORK:-itsaplan_default}"
S3_ENDPOINT="${S3_ENDPOINT:-http://itsaplan-minio:9000}"
S3_BUCKET="${S3_BUCKET:-planner-attachments}"
APP_ENV_FILE="${APP_ENV_FILE:-/root/itsaplan/.env}"
BACKUP_ENV_FILE="${BACKUP_ENV_FILE:-/root/.itsaplan-backup.env}"
R2_BUCKET="${R2_BUCKET:-hetzner-backups}"
R2_PREFIX="${R2_PREFIX:-itsaplan}"
WORK_PARENT="${WORK_PARENT:-/root}"
RCLONE_IMAGE="rclone/rclone:1"
RETENTION="365d"

DATE="$(date +%Y%m%d_%H%M%S)"
STEP="initialisation"
SLACK_WEBHOOK_URL=""
WORK_DIR=""

log() {
  printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"
}

on_exit() {
  local status=$?
  [ -n "$WORK_DIR" ] && rm -rf "$WORK_DIR"
  if [ "$status" -ne 0 ]; then
    log "ÉCHEC de la sauvegarde (étape : $STEP, code $status)" >&2
    if [ -n "$SLACK_WEBHOOK_URL" ]; then
      local text="❌ Sauvegarde itsaplan échouée sur hetzner (étape : $STEP, code $status, $DATE)"
      curl -fsS -X POST -H 'Content-type: application/json' \
        --data "{\"text\":\"$text\"}" "$SLACK_WEBHOOK_URL" \
        || log "Notification Slack impossible" >&2
    else
      log "SLACK_WEBHOOK_URL absent : pas de notification" >&2
    fi
  fi
  exit "$status"
}
trap on_exit EXIT

fail() {
  log "$*" >&2
  exit 1
}

# Valeur de NAME dans un fichier env, lue littéralement (sans l'exécuter), apostrophes
# de la CI retirées.
env_value() {
  sed -n "s/^$1=//p" "$2" | tail -n 1 | sed "s/^'\(.*\)'\$/\1/"
}

STEP="lecture de la configuration"
[ -r "$BACKUP_ENV_FILE" ] || fail "Fichier $BACKUP_ENV_FILE illisible"
[ -r "$APP_ENV_FILE" ] || fail "Fichier $APP_ENV_FILE illisible"
SLACK_WEBHOOK_URL="$(env_value SLACK_WEBHOOK_URL "$BACKUP_ENV_FILE")"

STEP="vérifications"
case "$R2_BUCKET" in
  '' | */*) fail "R2_BUCKET invalide : '$R2_BUCKET'" ;;
esac
# Le préfixe ne doit jamais être vide : la purge viserait tout le bucket.
case "$R2_PREFIX" in
  '' | /* | */) fail "R2_PREFIX invalide : '$R2_PREFIX'" ;;
esac
[ "$(docker inspect -f '{{.State.Running}}' "$PG_CONTAINER" 2>/dev/null)" = "true" ] \
  || fail "Conteneur $PG_CONTAINER arrêté ou introuvable"

umask 077
WORK_DIR="$(mktemp -d "$WORK_PARENT/.itsaplan-backup.XXXXXX")"
REMOTE="r2:$R2_BUCKET/$R2_PREFIX"

STEP="dump de la base"
log "pg_dump dans $PG_CONTAINER"
docker exec "$PG_CONTAINER" pg_dump -U itsaplan -d itsaplan -Fc > "$WORK_DIR/itsaplan.dump"
[ -s "$WORK_DIR/itsaplan.dump" ] || fail "Dump vide"

STEP="copie de la base"
log "Copie du dump vers $REMOTE/$DATE/itsaplan.dump"
docker run --rm --env-file "$BACKUP_ENV_FILE" -v "$WORK_DIR:/work:ro" \
  "$RCLONE_IMAGE" copyto /work/itsaplan.dump "$REMOTE/$DATE/itsaplan.dump"

STEP="copie des pièces jointes"
# Remote `rustfs` pour rclone, avec les identifiants S3 de l'app (jamais sur la ligne
# de commande : fichier mode 600 lu par --env-file).
{
  echo 'RCLONE_CONFIG_RUSTFS_TYPE=s3'
  echo 'RCLONE_CONFIG_RUSTFS_PROVIDER=Other'
  printf 'RCLONE_CONFIG_RUSTFS_ENDPOINT=%s\n' "$S3_ENDPOINT"
  printf 'RCLONE_CONFIG_RUSTFS_ACCESS_KEY_ID=%s\n' "$(env_value S3_ACCESS_KEY_ID "$APP_ENV_FILE")"
  printf 'RCLONE_CONFIG_RUSTFS_SECRET_ACCESS_KEY=%s\n' "$(env_value S3_SECRET_ACCESS_KEY "$APP_ENV_FILE")"
  echo 'RCLONE_CONFIG_RUSTFS_FORCE_PATH_STYLE=true'
} > "$WORK_DIR/rustfs.env"
log "Copie de rustfs:$S3_BUCKET vers $REMOTE/$DATE/attachments/"
docker run --rm --network "$S3_NETWORK" \
  --env-file "$BACKUP_ENV_FILE" --env-file "$WORK_DIR/rustfs.env" \
  "$RCLONE_IMAGE" copy "rustfs:$S3_BUCKET" "$REMOTE/$DATE/attachments/"

STEP="purge"
# --use-server-modtime : l'âge est celui de l'upload, pas le mtime du fichier source.
log "Purge des objets de plus de $RETENTION sous $REMOTE"
docker run --rm --env-file "$BACKUP_ENV_FILE" \
  "$RCLONE_IMAGE" delete "$REMOTE" --min-age "$RETENTION" --use-server-modtime
docker run --rm --env-file "$BACKUP_ENV_FILE" \
  "$RCLONE_IMAGE" rmdirs "$REMOTE" --leave-root

STEP="terminé"
log "Sauvegarde OK : $REMOTE/$DATE/"
