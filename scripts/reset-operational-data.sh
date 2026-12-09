#!/usr/bin/env bash
#
# Deja la instancia lista para operar: borra lo transaccional y conserva la
# configuración. Es el paso final del pase a producción (después de restaurar
# la base armada en QA con db-restore.sh) y sirve para limpiar un ambiente de
# pruebas.
#
# Qué hace, en orden:
#   1. Para el worker, el scheduler y Reverb, para que nadie escriba en el medio.
#   2. `php artisan lis:reset-operational-data` en el backend: vacía órdenes,
#      turnos, pacientes, autorizaciones, comprobantes, documentos y logs de
#      lis_production, y borra los archivos de documentos del volumen. La
#      lista de tablas vive en app/Services/Maintenance/OperationalDataReset.php
#      y el comando se niega a correr si encuentra una tabla sin clasificar.
#   3. Vacía los mensajes del chat (lis_chat; las conversaciones y los canales
#      quedan) y todo lo enviado por la mensajería (lis_messaging).
#   4. Vuelve a levantar todo, limpia la cache y recarga el catálogo de reglas.
#
# ¡BORRA DATOS! Pide escribir el nombre de la base para confirmar. Hacer un
# respaldo antes (Administración > Respaldos, o `php artisan backups:run`).
#
# Uso (en el server):
#   ./scripts/reset-operational-data.sh                 # muestra el plan y pide confirmación
#   ./scripts/reset-operational-data.sh --keep-patients # conserva los pacientes y su ficha
#   ./scripts/reset-operational-data.sh --yes           # sin confirmación (para scripts)

set -euo pipefail

INFRA_DIR="${INFRA_DIR:-/opt/lis/lis-infra}"
COMPOSE="docker compose -f docker-compose.yml -f docker-compose.prod.yml"

assume_yes=false
keep_patients=""
for arg in "$@"; do
  case "$arg" in
    --yes|-y) assume_yes=true ;;
    --keep-patients) keep_patients="--keep-patients" ;;
    *) echo "Argumento desconocido: $arg" >&2; sed -n '2,25p' "$0" | sed 's/^# \{0,1\}//'; exit 2 ;;
  esac
done

cd "$INFRA_DIR"

env_value() {
  grep -E "^$1=" .env 2>/dev/null | head -1 | cut -d= -f2- | tr -d '\r"' || true
}
root_pw=$(env_value MYSQL_ROOT_PASSWORD)
database=$(env_value MYSQL_DATABASE); database="${database:-lis_production}"
chat_db=$(env_value MYSQL_CHAT_DATABASE); chat_db="${chat_db:-lis_chat}"
msg_db=$(env_value MYSQL_MESSAGING_DATABASE); msg_db="${msg_db:-lis_messaging}"
if [ -z "$root_pw" ]; then
  echo "ERROR: falta MYSQL_ROOT_PASSWORD en $INFRA_DIR/.env." >&2
  exit 1
fi

mysql_exec() {
  # El SQL va por archivo temporal: a `mysql` dentro del contenedor no se le
  # puede pasar por un pipe que no se cierra (ver backups.md).
  local sql="$1" tmp
  tmp=$(mktemp)
  printf '%s\n' "$sql" > "$tmp"
  docker cp -q "$tmp" lis-mysql:/tmp/reset.sql
  rm -f "$tmp"
  docker exec lis-mysql sh -c "mysql -uroot -p'$root_pw' < /tmp/reset.sql 2>&1 | grep -v 'Using a password'; rm -f /tmp/reset.sql" || true
}

echo "==> Plan del backend ($database)"
$COMPOSE exec -T backend php artisan lis:reset-operational-data $keep_patients

echo
echo "==> Además se vacían:"
echo "    $chat_db: messages, message_reactions, message_resources, thread_resource_links, conversation_reads"
echo "    $msg_db: messages, message_attachments, message_events, inbound_messages"
echo

if ! $assume_yes; then
  read -r -p "Esto borra los datos operativos de '$database'. Escribí el nombre de la base para confirmar: " answer
  if [ "$answer" != "$database" ]; then
    echo "Cancelado."
    exit 1
  fi
fi

echo "==> Parando worker, scheduler y reverb"
$COMPOSE stop worker scheduler reverb

echo "==> Backend"
$COMPOSE exec -T backend php artisan lis:reset-operational-data --yes $keep_patients

echo "==> Chat y mensajería"
mysql_exec "SET FOREIGN_KEY_CHECKS=0;
TRUNCATE TABLE \`$chat_db\`.message_reactions;
TRUNCATE TABLE \`$chat_db\`.message_resources;
TRUNCATE TABLE \`$chat_db\`.thread_resource_links;
TRUNCATE TABLE \`$chat_db\`.conversation_reads;
TRUNCATE TABLE \`$chat_db\`.messages;
TRUNCATE TABLE \`$msg_db\`.message_attachments;
TRUNCATE TABLE \`$msg_db\`.message_events;
TRUNCATE TABLE \`$msg_db\`.inbound_messages;
TRUNCATE TABLE \`$msg_db\`.messages;
SET FOREIGN_KEY_CHECKS=1;"

echo "==> Levantando worker, scheduler y reverb"
$COMPOSE up -d worker scheduler reverb

echo "==> Cache y catálogo de reglas"
$COMPOSE exec -T backend php artisan cache:clear
"$INFRA_DIR/scripts/reload-rules-cache.sh"

echo "==> Listo. La instancia quedó sin datos operativos; la configuración se conservó."
