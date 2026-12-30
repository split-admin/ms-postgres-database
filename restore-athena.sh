#!/usr/bin/env bash
# ==============================================================================
# Restauración de athena_db en el servidor de producción (PostgreSQL 17)
#
# ¿Por qué "no restauran todas las tablas / faltan columnas / no se registran datos"?
#   pg_restore sobre una BD que ya contiene las tablas NO modifica tablas
#   existentes: emite "relation ... already exists" y omite el CREATE TABLE
#   (y por tanto las columnas nuevas/legado). Además, si el esquema actual no
#   tiene todas las columnas del COPY del dump, ese COPY falla (error ignorado)
#   y la tabla queda VACÍA mientras la secuencia sí se actualiza.
#   Por eso hay que restaurar sobre una BD VACÍA (--replace) o alinear antes
#   el esquema y restaurar solo datos (--data-only).
#
# Uso (en el servidor Linux, con root):
#   sudo ./restore-athena.sh /ruta/al/dump-athena_db-202609191209
#       -> restaura esquema + datos en BD de verificación athena_db_restore_check
#   sudo ./restore-athena.sh /ruta/al/dump --replace
#       -> backup, recrea athena_db vacía y restaura esquema + datos completos
#          (después arranca los apps: Hibernate/Metabase recrean las tablas nuevas)
#   sudo ./restore-athena.sh /ruta/al/dump --data-only
#       -> backup, aplica align-sept-schema.sql y carga SOLO los datos del dump
#          sobre la BD actual conservando las 292 tablas y el estado de Metabase
# ==============================================================================

set -euo pipefail

DUMP="${1:-}"
MODE="check"
for arg in "${@:2}"; do
  case "$arg" in
    --replace)   MODE="replace" ;;
    --data-only) MODE="data-only" ;;
    *) echo "Modo desconocido: $arg (usa --replace o --data-only)" >&2; exit 2 ;;
  esac
done
[[ -n "$DUMP" && -f "$DUMP" ]] || { echo "Uso: $0 <archivo-de-dump> [--replace|--data-only]" >&2; exit 2; }

CONTAINER="postgres_db"
USER="postgres"
TARGET_DB="athena_db"
CHECK_DB="athena_db_restore_check"
BACKUP_DIR="/opt/edenahealth/backups"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

log()  { echo "[restore] $*"; }
die()  { echo "[error] $*" >&2; exit 1; }
ok()   { echo "[ok] $*"; }
warn() { echo "[aviso] $*"; }

docker exec "$CONTAINER" pg_isready -U "$USER" -d "$TARGET_DB" >/dev/null \
  || die "postgres_db no está respondiendo"

# Cliente PG17 dentro del contenedor: lee archivos 1.16 generados por pg_dump 17/18/19.
log "Verificando dump con pg_restore --list (cliente PG17 del contenedor)..."
TOC="$(docker exec -i "$CONTAINER" pg_restore --list < "$DUMP")" \
  || die "El archive no es válido o la versión de pg_restore no es compatible"
TABLE_COUNT="$(printf '%s\n' "$TOC" | grep -cE ' TABLE public ' || true)"
log "Tablas en el dump: ${TABLE_COUNT}"
[[ "$TABLE_COUNT" -gt 0 ]] || die "No se encontraron tablas en el dump"

if [[ "$MODE" == "data-only" ]]; then
  mkdir -p "$BACKUP_DIR"
  BACKUP="${BACKUP_DIR}/athena_db-pre-data-only-$(date +%Y%m%d-%H%M%S).dump"
  log "Haciendo backup de ${TARGET_DB} en ${BACKUP}..."
  docker exec "$CONTAINER" pg_dump -U "$USER" -Fc -d "$TARGET_DB" > "$BACKUP"

  ALIGN="${SCRIPT_DIR}/align-sept-schema.sql"
  if [[ -f "$ALIGN" ]]; then
    log "Alineando columnas legado del esquema 19/09 con ${ALIGN}..."
    docker exec -i "$CONTAINER" psql -U "$USER" -d "$TARGET_DB" -v ON_ERROR_STOP=1 < "$ALIGN"
  else
    warn "No se encontró ${ALIGN}; los COPY de tablas con columnas legado fallarán."
  fi

  log "Cargando SOLO datos del dump en '${TARGET_DB}'..."
  docker exec -i "$CONTAINER" pg_restore \
    -U "$USER" -d "$TARGET_DB" \
    --data-only --no-owner --no-privileges --exit-on-error \
    < "$DUMP"

  PRODUCTO_ROWS="$(docker exec "$CONTAINER" psql -U "$USER" -d "$TARGET_DB" -At -c 'SELECT count(*) FROM public.producto;')"
  log "Filas en public.producto: ${PRODUCTO_ROWS}"
  [[ "$PRODUCTO_ROWS" -gt 0 ]] || die "public.producto sigue vacía; revisa el restore"
  ok "Datos cargados en '${TARGET_DB}' conservando el esquema actual."
  exit 0
fi

if [[ "$MODE" == "check" ]]; then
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
  log "Deteniendo microservicios para evitar escrituras durante el restore..."
  ( cd /opt/edenahealth && docker compose --env-file .deploy.env -f docker-compose.deploy.yml stop ) \
    || warn() { echo "[aviso] No se pudo detener la pila de apps"; }
  log "Recreando ${TARGET_DB} vacía (se cortan las conexiones activas)..."
  docker exec "$CONTAINER" psql -U "$USER" -d postgres -v ON_ERROR_STOP=1 \
    -c "DROP DATABASE IF EXISTS \"${TARGET_DB}\" WITH (FORCE);" \
    -c "CREATE DATABASE \"${TARGET_DB}\" OWNER \"${USER}\";"
fi

log "Restaurando dump completo en '${DB}'..."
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

ok "Restauración completa y verificada en '${DB}'."
if [[ "$MODE" == "check" ]]; then
  log "Para comparar: docker exec ${CONTAINER} psql -U ${USER} -d ${CHECK_DB} -c '\\dt'"
  log "Cuando estés seguro: sudo $0 '$DUMP' --replace  (o --data-only para conservar el esquema actual)"
elif [[ "$MODE" == "replace" ]]; then
  log "Arranca los microservicios: Hibernate (ddl-auto=update) y Metabase crearán las tablas nuevas:"
  log "  cd /opt/edenahealth && docker compose --env-file .deploy.env -f docker-compose.deploy.yml start"
fi
