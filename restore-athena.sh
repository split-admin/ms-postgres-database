#!/usr/bin/env bash
# ==============================================================================
# Restauración limpia de athena_db en el servidor de producción
#
# ¿Por qué "no restauran todas las tablas / faltan columnas"?
#   pg_restore sobre una BD que ya contiene las tablas NO modifica tablas
#   existentes: emite "relation ... already exists" y omite el CREATE TABLE
#   (y por tanto las columnas nuevas). El dump no contiene ALTER TABLE ADD COLUMN.
#   Para recuperar el esquema completo hay que restaurar sobre una BD VACÍA.
#
# Uso (en el servidor Linux, con root):
#   sudo ./restore-athena.sh /ruta/al/dump-athena_db-202609191209
#   sudo ./restore-athena.sh /ruta/al/dump --replace   # reemplaza athena_db
#
# Por defecto restaura en "athena_db_restore_check" para poder comparar sin
# tocar la BD en producción. Con --replace hace backup de athena_db, corta
# conexiones, la recrea vacía y restaura el dump completo.
# ==============================================================================

set -euo pipefail

DUMP="${1:-}"
REPLACE=0
[[ "${2:-}" == "--replace" ]] && REPLACE=1
[[ -n "$DUMP" && -f "$DUMP" ]] || { echo "Uso: $0 <archivo-de-dump> [--replace]" >&2; exit 2; }

CONTAINER="postgres_db"
USER="postgres"
TARGET_DB="athena_db"
CHECK_DB="athena_db_restore_check"
BACKUP_DIR="/opt/edenahealth/backups"

log() { echo "[restore] $*"; }
die() { echo "[error] $*" >&2; exit 1; }

docker exec "$CONTAINER" pg_isready -U "$USER" -d "$TARGET_DB" >/dev/null \
  || die "postgres_db no está respondiendo"

# Usar SIEMPRE el cliente pg_restore de la misma versión que el servidor (PG17),
# ejecutándolo dentro del contenedor. Evita incompatibilidades de pg_restore 19.
log "Verificando dump con pg_restore --list (versión del contenedor)..."
TOC="$(docker exec -i "$CONTAINER" pg_restore --list < "$DUMP")" \
  || die "El archive no es válido o la versión de pg_restore no es compatible"
TABLE_COUNT="$(printf '%s\n' "$TOC" | grep -cE ' TABLE public ' || true)"
log "Tablas en el dump: ${TABLE_COUNT}"
[[ "$TABLE_COUNT" -gt 0 ]] || die "No se encontraron tablas en el dump"

if [[ "$REPLACE" -eq 0 ]]; then
  DB="$CHECK_DB"
  log "Restaurando en BD de verificación '${DB}' (producción intacta)..."
  docker exec "$CONTAINER" psql -U "$USER" -d postgres -v ON_ERROR_STOP=1 \
    -c "DROP DATABASE IF EXISTS \"${DB}\" WITH (FORCE);" \
    -c "CREATE DATABASE \"${DB}\" OWNER \"${USER}\";"
else
  DB="$TARGET_DB"
  mkdir -p "$BACKUP_DIR"
  BACKUP="${BACKUP_DIR}/athena_db-pre-restore-$(date +%Y%m%d-%H%M%S).dump"
  log "Haciendo backup de ${TARGET_DB} en ${BACKUP}..."
  docker exec "$CONTAINER" pg_dump -U "$USER" -Fc -d "$TARGET_DB" > "$BACKUP"
  log "Recreando ${TARGET_DB} vacía (se cortan las conexiones activas)..."
  docker exec "$CONTAINER" psql -U "$USER" -d postgres -v ON_ERROR_STOP=1 \
    -c "DROP DATABASE IF EXISTS \"${TARGET_DB}\" WITH (FORCE);" \
    -c "CREATE DATABASE \"${TARGET_DB}\" OWNER \"${USER}\";"
fi

log "Restaurando dump en '${DB}'..."
# --exit-on-error: si algo falla, aborta en lugar de ignorar errores (1702).
docker exec -i "$CONTAINER" pg_restore \
  -U "$USER" -d "$DB" \
  --no-owner --no-privileges --exit-on-error \
  < "$DUMP"

RESTORED_TABLES="$(docker exec "$CONTAINER" psql -U "$USER" -d "$DB" -At \
  -c "SELECT count(*) FROM information_schema.tables WHERE table_schema='public' AND table_type='BASE TABLE';")"
log "Tablas restauradas en '${DB}': ${RESTORED_TABLES} (esperadas: ${TABLE_COUNT})"
[[ "$RESTORED_TABLES" -eq "$TABLE_COUNT" ]] \
  || die "El número de tablas no coincide; revisa los logs antes de continuar"

ok() { echo "[ok] $*"; }
ok "Restauración completa y verificada en '${DB}'."
if [[ "$REPLACE" -eq 0 ]]; then
  log "Para comparar: docker exec ${CONTAINER} psql -U ${USER} -d ${CHECK_DB} -c '\\dt'"
  log "Cuando estés seguro: sudo $0 '$DUMP' --replace"
fi
