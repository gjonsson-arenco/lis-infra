#!/usr/bin/env bash
#
# Deja un nomenclador en "paga todo el paciente": lo que necesita una cobertura
# que se comporta como un particular (p. ej. IPS Particular en CEBAC, LIS-774).
#
# Quién paga cada práctica lo decide la fila de precio del nomenclador
# (nomenclator_practice_prices), no el convenio:
#   - is_agreed = 1          -> el paciente paga 0
#   - patient_value cargado  -> el paciente paga ese importe fijo
#   - coverage cargado       -> el paciente paga la diferencia
#   - nada de eso            -> el paciente paga todo
# Este script pone todas las filas del nomenclador en el último caso
# (is_agreed = 0, coverage = NULL, patient_value = NULL) y les saca el
# "requiere autorización". Los precios (base_value y demás) no se tocan.
#
# El cambio vale para TODOS los convenios que usen ese nomenclador. Por eso,
# si lo usa algún convenio de otra cobertura, --apply se niega: en ese caso
# va --clone-as, que le da a la cobertura una copia propia del nomenclador
# (mismos precios, todo a cargo del paciente) y apunta sus convenios a la
# copia. El nomenclador original y las demás coberturas no se tocan.
#
# OJO con --clone-as: la copia es otro nomenclador. Cuando se actualicen los
# precios del original hay que actualizar también la copia (o volver a
# clonar), porque dejan de ir juntos.
#
# Antes de aplicar guarda las filas como estaban en una tabla de respaldo
# (zz_npp_backup_<nomenclador>_<fecha>), dentro de la misma base. Con
# --clone-as no hace falta: no modifica filas, sólo agrega.
#
# Uso (en el server, o por ssh):
#   ./scripts/nomenclator-patient-pays-all.sh "IPS - PART"
#       Sólo lectura. Busca las coberturas cuyo nombre o código contiene ese
#       texto y muestra sus convenios, el nomenclador de cada uno, quién más
#       lo usa y cómo están hoy sus filas.
#   ./scripts/nomenclator-patient-pays-all.sh "IPS - PART" --nomenclator-id 123
#       Lo mismo, y el detalle de ese nomenclador. Sigue sin cambiar nada.
#   ./scripts/nomenclator-patient-pays-all.sh "IPS - PART" --nomenclator-id 123 --apply
#       Aplica el cambio sobre ese nomenclador. Pide confirmación.
#   ./scripts/nomenclator-patient-pays-all.sh "IPS - PART" --nomenclator-id 123 --clone-as "394-IPSP"
#       Copia el nomenclador 123 con ese código nuevo (hasta 30 caracteres),
#       todo a cargo del paciente, y pasa a la copia los convenios de las
#       coberturas buscadas que usaban el 123. Pide confirmación.
#   ... --yes    sin confirmación (para scripts)
#
# Desde la PC:
#   ssh cebac-qa   '/opt/lis/lis-infra/scripts/nomenclator-patient-pays-all.sh "IPS - PART"'
#   ssh cebac-prod '/opt/lis/lis-infra/scripts/nomenclator-patient-pays-all.sh "IPS - PART"'

set -euo pipefail

INFRA_DIR="${INFRA_DIR:-/opt/lis/lis-infra}"

usage() { sed -n '2,47p' "$0" | sed 's/^# \{0,1\}//'; }

pattern=""
nomenclator_id=""
apply=false
clone_code=""
assume_yes=false
while [ $# -gt 0 ]; do
  case "$1" in
    --nomenclator-id) nomenclator_id="${2:-}"; shift ;;
    --apply) apply=true ;;
    --clone-as) clone_code="${2:-}"; shift ;;
    --yes|-y) assume_yes=true ;;
    -h|--help) usage; exit 0 ;;
    --*) echo "Argumento desconocido: $1" >&2; usage; exit 2 ;;
    *) if [ -z "$pattern" ]; then pattern="$1"; else echo "Sobra el argumento: $1" >&2; exit 2; fi ;;
  esac
  shift
done

if [ -z "$pattern" ]; then
  echo "Falta el texto con el que buscar la cobertura." >&2
  usage
  exit 2
fi
# El texto va dentro de un LIKE: sólo letras, números, espacios, punto y guiones.
if ! printf '%s' "$pattern" | grep -Eq '^[[:alnum:] ._-]+$'; then
  echo "El texto de búsqueda sólo admite letras, números, espacios, punto y guiones." >&2
  exit 2
fi
if [ -n "$nomenclator_id" ] && ! printf '%s' "$nomenclator_id" | grep -Eq '^[0-9]+$'; then
  echo "--nomenclator-id tiene que ser un número." >&2
  exit 2
fi
if { $apply || [ -n "$clone_code" ]; } && [ -z "$nomenclator_id" ]; then
  echo "--apply y --clone-as necesitan --nomenclator-id: corré primero sin ellos para ver cuál es." >&2
  exit 2
fi
if $apply && [ -n "$clone_code" ]; then
  echo "--apply y --clone-as no van juntos: uno cambia el nomenclador, el otro lo copia." >&2
  exit 2
fi
if [ -n "$clone_code" ] && ! printf '%s' "$clone_code" | grep -Eq '^[[:alnum:] ._-]{1,30}$'; then
  echo "El código de --clone-as admite hasta 30 letras, números, espacios, punto y guiones." >&2
  exit 2
fi

cd "$INFRA_DIR"

env_value() {
  grep -E "^$1=" .env 2>/dev/null | head -1 | cut -d= -f2- | tr -d '\r"' || true
}
root_pw=$(env_value MYSQL_ROOT_PASSWORD)
database=$(env_value MYSQL_DATABASE); database="${database:-lis_production}"
if [ -z "$root_pw" ]; then
  echo "ERROR: falta MYSQL_ROOT_PASSWORD en $INFRA_DIR/.env." >&2
  exit 1
fi

# El SQL va por archivo temporal: a `mysql` dentro del contenedor no se le
# puede pasar por un pipe que no se cierra (ver backups.md).
mysql_run() {
  local flags="$1" sql="$2" tmp
  tmp=$(mktemp)
  printf '%s\n' "$sql" > "$tmp"
  docker cp -q "$tmp" lis-mysql:/tmp/npp.sql
  rm -f "$tmp"
  docker exec lis-mysql sh -c "mysql -uroot -p'$root_pw' $flags '$database' < /tmp/npp.sql 2> /tmp/npp.err; rc=\$?; grep -v 'Using a password' /tmp/npp.err >&2; rm -f /tmp/npp.sql /tmp/npp.err; exit \$rc"
}
mysql_table() { mysql_run "--table" "$1"; }
mysql_value() { mysql_run "--batch --skip-column-names" "$1"; }

like="%${pattern}%"

echo "==> Base: $database ($(hostname))"
echo
echo "==> Coberturas que coinciden con \"$pattern\""
mysql_table "
SELECT it.id, it.code, it.name, it.is_active AS activa
FROM insurance_types it
WHERE it.deleted_at IS NULL AND (it.name LIKE '$like' OR it.code LIKE '$like')
ORDER BY it.name;"

echo
echo "==> Sus convenios y el nomenclador de cada uno"
mysql_table "
SELECT a.id AS convenio, it.name AS cobertura, COALESCE(p.name, '(todos los planes)') AS plan,
       a.description AS descripcion, a.is_active AS activo,
       a.nomenclator_id AS nomenclador_id, n.code AS nomenclador, n.type AS tipo,
       a.exception_nomenclator_id AS excepcion_id,
       (SELECT COUNT(DISTINCT o.insurance_type_id)
          FROM insurance_pricing_agreements o
         WHERE o.deleted_at IS NULL
           AND (o.nomenclator_id = a.nomenclator_id OR o.exception_nomenclator_id = a.nomenclator_id)
           AND o.insurance_type_id <> a.insurance_type_id) AS otras_coberturas_que_lo_usan
FROM insurance_pricing_agreements a
JOIN insurance_types it ON it.id = a.insurance_type_id
LEFT JOIN insurance_plans p ON p.id = a.insurance_plan_id
LEFT JOIN nomenclators n ON n.id = a.nomenclator_id
WHERE a.deleted_at IS NULL AND it.deleted_at IS NULL
  AND (it.name LIKE '$like' OR it.code LIKE '$like')
ORDER BY it.name, a.id;"

if [ -z "$nomenclator_id" ]; then
  echo
  echo "Nada se modificó. Para ver el detalle de un nomenclador, repetí con --nomenclator-id <nomenclador_id>."
  exit 0
fi

# El nomenclador tiene que ser el de un convenio de las coberturas buscadas:
# así no se aplica por error sobre uno que no tiene nada que ver.
belongs=$(mysql_value "
SELECT COUNT(*)
FROM insurance_pricing_agreements a
JOIN insurance_types it ON it.id = a.insurance_type_id
WHERE a.deleted_at IS NULL AND it.deleted_at IS NULL
  AND (it.name LIKE '$like' OR it.code LIKE '$like')
  AND (a.nomenclator_id = $nomenclator_id OR a.exception_nomenclator_id = $nomenclator_id);")
if [ "${belongs:-0}" = "0" ]; then
  echo
  echo "ERROR: el nomenclador $nomenclator_id no es el de ningún convenio de las coberturas listadas arriba." >&2
  exit 1
fi

echo
echo "==> Nomenclador $nomenclator_id"
mysql_table "SELECT id, code, name, type, is_active FROM nomenclators WHERE id = $nomenclator_id;"

echo
echo "==> Todos los convenios que usan el nomenclador $nomenclator_id"
mysql_table "
SELECT a.id AS convenio, it.id AS cobertura_id, it.name AS cobertura, a.description AS descripcion, a.is_active AS activo,
       IF(a.nomenclator_id = $nomenclator_id, 'principal', 'excepcion') AS uso,
       IF(it.name LIKE '$like' OR it.code LIKE '$like', 'si', 'NO') AS es_de_la_busqueda
FROM insurance_pricing_agreements a
JOIN insurance_types it ON it.id = a.insurance_type_id
WHERE a.deleted_at IS NULL
  AND (a.nomenclator_id = $nomenclator_id OR a.exception_nomenclator_id = $nomenclator_id)
ORDER BY it.name, a.id;"

summary_sql="
SELECT COUNT(*) AS practicas,
       COALESCE(SUM(is_agreed = 1), 0) AS convenidas,
       COALESCE(SUM(coverage IS NOT NULL), 0) AS con_porcentaje,
       COALESCE(SUM(patient_value IS NOT NULL), 0) AS con_valor_paciente,
       COALESCE(SUM(requires_authorization = 1), 0) AS requieren_autorizacion,
       COALESCE(SUM(is_agreed = 0 AND coverage IS NULL AND patient_value IS NULL), 0) AS paga_todo_el_paciente
FROM nomenclator_practice_prices
WHERE nomenclator_id = $nomenclator_id;"

echo
echo "==> Cómo están hoy sus prácticas"
mysql_table "$summary_sql"

shared=$(mysql_value "
SELECT COUNT(*)
FROM insurance_pricing_agreements a
JOIN insurance_types it ON it.id = a.insurance_type_id
WHERE a.deleted_at IS NULL
  AND (a.nomenclator_id = $nomenclator_id OR a.exception_nomenclator_id = $nomenclator_id)
  AND NOT (it.name LIKE '$like' OR it.code LIKE '$like');")

to_change=$(mysql_value "
SELECT COUNT(*) FROM nomenclator_practice_prices
WHERE nomenclator_id = $nomenclator_id
  AND (is_agreed = 1 OR coverage IS NOT NULL OR patient_value IS NOT NULL OR requires_authorization = 1);")

echo
if [ -n "$clone_code" ]; then
  taken=$(mysql_value "SELECT COUNT(*) FROM nomenclators WHERE code = '$clone_code';")
  if [ "${taken:-0}" != "0" ]; then
    echo "ERROR: ya existe un nomenclador con el código \"$clone_code\" (activo o dado de baja). Elegí otro." >&2
    exit 1
  fi

  moving=$(mysql_value "
SELECT COUNT(*)
FROM insurance_pricing_agreements a
JOIN insurance_types it ON it.id = a.insurance_type_id
WHERE a.deleted_at IS NULL AND it.deleted_at IS NULL
  AND (it.name LIKE '$like' OR it.code LIKE '$like')
  AND a.nomenclator_id = $nomenclator_id;")
  if [ "${moving:-0}" = "0" ]; then
    echo "ERROR: ningún convenio de las coberturas buscadas usa el nomenclador $nomenclator_id como principal." >&2
    exit 1
  fi

  if ! $assume_yes; then
    echo "Se va a copiar el nomenclador $nomenclator_id como \"$clone_code\" (todo a cargo del paciente)"
    echo "y pasar a la copia $moving convenio(s) de las coberturas marcadas \"si\" arriba, en $database."
    printf 'Escribí el código nuevo para confirmar: '
    read -r answer
    if [ "$answer" != "$clone_code" ]; then
      echo "No coincide. No se aplicó nada."
      exit 1
    fi
  fi

  echo
  echo "==> Copia del nomenclador y cambio de los convenios"
  mysql_table "
START TRANSACTION;
INSERT INTO nomenclators (code, name, type, is_active, created_at, updated_at)
SELECT '$clone_code', LEFT(CONCAT(name, ' (paga el paciente)'), 140), type, 1, NOW(), NOW()
  FROM nomenclators WHERE id = $nomenclator_id;
SET @copia = LAST_INSERT_ID();
INSERT INTO nomenclator_practice_prices
       (nomenclator_id, practice_type_id, base_value, fee_value, expense_value,
        requires_authorization, is_agreed, coverage, patient_value, created_at, updated_at)
SELECT @copia, practice_type_id, base_value, fee_value, expense_value, 0, 0, NULL, NULL, NOW(), NOW()
  FROM nomenclator_practice_prices WHERE nomenclator_id = $nomenclator_id;
SELECT @copia AS nomenclador_nuevo, ROW_COUNT() AS practicas_copiadas;
UPDATE insurance_pricing_agreements a
  JOIN insurance_types it ON it.id = a.insurance_type_id
   SET a.nomenclator_id = @copia, a.updated_at = NOW()
 WHERE a.deleted_at IS NULL AND it.deleted_at IS NULL
   AND (it.name LIKE '$like' OR it.code LIKE '$like')
   AND a.nomenclator_id = $nomenclator_id;
SELECT ROW_COUNT() AS convenios_cambiados;
COMMIT;"

  echo
  echo "==> Cómo quedaron los convenios"
  mysql_table "
SELECT a.id AS convenio, it.name AS cobertura, a.nomenclator_id AS nomenclador_id, n.code AS nomenclador
FROM insurance_pricing_agreements a
JOIN insurance_types it ON it.id = a.insurance_type_id
JOIN nomenclators n ON n.id = a.nomenclator_id
WHERE a.deleted_at IS NULL AND (it.name LIKE '$like' OR it.code LIKE '$like')
ORDER BY it.name, a.id;"

  echo
  echo "Listo. Las órdenes ya valorizadas no cambian: sólo lo que se cotice de acá en más."
  echo "Recordá: cuando cambien los precios del nomenclador $nomenclator_id, la copia \"$clone_code\" no se entera."
  echo "Para volver atrás: apuntar esos convenios otra vez al nomenclador $nomenclator_id y dar de baja la copia."
  exit 0
fi

if [ "${shared:-0}" != "0" ]; then
  echo "ATENCIÓN: el nomenclador $nomenclator_id lo usan $shared convenio(s) de OTRAS coberturas (marcados NO arriba)."
  echo "Cambiarlo les cambia el reparto a ellas también. Usá --clone-as <código nuevo> para darle a la"
  echo "cobertura una copia propia, todo a cargo del paciente, sin tocar a las demás."
  if $apply; then
    echo "No se aplicó nada." >&2
    exit 1
  fi
  exit 0
fi

if ! $apply; then
  echo "Nada se modificó. Con --apply cambiarían $to_change práctica(s) del nomenclador $nomenclator_id."
  exit 0
fi

if [ "${to_change:-0}" = "0" ]; then
  echo "No hay nada que cambiar: todas las prácticas ya las paga entero el paciente."
  exit 0
fi

if ! $assume_yes; then
  echo "Se van a cambiar $to_change práctica(s) del nomenclador $nomenclator_id en $database."
  printf 'Escribí el número del nomenclador para confirmar: '
  read -r answer
  if [ "$answer" != "$nomenclator_id" ]; then
    echo "No coincide. No se aplicó nada."
    exit 1
  fi
fi

backup="zz_npp_backup_${nomenclator_id}_$(date +%Y%m%d_%H%M%S)"

echo
echo "==> Respaldo de las filas en $backup y cambio"
mysql_table "
CREATE TABLE $backup AS
SELECT * FROM nomenclator_practice_prices WHERE nomenclator_id = $nomenclator_id;

START TRANSACTION;
UPDATE nomenclator_practice_prices
   SET is_agreed = 0,
       coverage = NULL,
       patient_value = NULL,
       requires_authorization = 0,
       updated_at = NOW()
 WHERE nomenclator_id = $nomenclator_id
   AND (is_agreed = 1 OR coverage IS NOT NULL OR patient_value IS NOT NULL OR requires_authorization = 1);
SELECT ROW_COUNT() AS filas_cambiadas;
COMMIT;"

echo
echo "==> Cómo quedaron"
mysql_table "$summary_sql"

echo
echo "Listo. Las órdenes ya valorizadas no cambian: sólo lo que se cotice de acá en más."
echo "Para volver atrás:"
echo "  UPDATE nomenclator_practice_prices p JOIN $backup b ON b.id = p.id"
echo "     SET p.is_agreed = b.is_agreed, p.coverage = b.coverage,"
echo "         p.patient_value = b.patient_value, p.requires_authorization = b.requires_authorization;"
