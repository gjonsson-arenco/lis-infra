#!/usr/bin/env bash
#
# Sube al server el certificado y la clave privada de ARCA, a
# /opt/lis/secrets/arca/{arca_cert.pem,arca_key.pem}: el directorio que
# docker-compose.prod.yml monta read-only en lis-arca-gateway como
# /run/secrets (ARCA_CERT_PATH y ARCA_PRIVATE_KEY_PATH apuntan ahí adentro).
#
# Los nombres del destino NO son negociables: están hardcodeados en el compose.
# Los de origen sí — por defecto salen del .env de tu clone de
# lis-arca-gateway, que es donde ya los tenés configurados para correr local.
#
# ESTE SCRIPT SE CORRE DESDE TU MÁQUINA. Los dos archivos viajan por stdin del
# ssh en base64: no pasan por la línea de comando, así que no quedan en `ps`
# ni en el history del server. Si ya había certificados en el server, se
# guarda una copia fechada al lado antes de pisarlos.
#
# El certificado y el CUIT van juntos: ARCA firma el login de WSAA con el
# certificado y después chequea que el CUIT del request sea el del
# certificado. Si ARCA_CUIT del .env de lis-infra no es el del certificado que
# subís, WSAA devuelve "Computador no autorizado" y no se emite nada. Lo mismo
# el ambiente: un certificado de homologación no sirve contra los WSDL
# productivos. El script imprime el CUIT del certificado para que lo compares.
#
# Uso:
#   ./scripts/push-arca-certs.sh usuario@ip-del-server
#
#   # certificados que no son los del clone local:
#   ARCA_CERT_FILE=/ruta/cebac.cert ARCA_KEY_FILE=/ruta/cebac.key \
#     ./scripts/push-arca-certs.sh usuario@ip-del-server
#
#   # sólo validar lo local, sin tocar el server:
#   ./scripts/push-arca-certs.sh --check
#
# Después hay que recrear el contenedor del gateway (el script imprime el
# comando): el TA de WSAA queda cacheado en Redis ~12h, así que mientras siga
# vivo el gateway no vuelve a leer el certificado y parece que no pasó nada.

set -euo pipefail

# Ojo con MSYS_NO_PATHCONV: los otros scripts que hablan con el server lo
# exportan para que Git Bash no reescriba las rutas /opt/lis/... que van a ssh
# (guía de deploy §8). Acá NO se exporta global, porque este script además le
# pasa rutas LOCALES al openssl de Git Bash, que es un binario nativo y las
# necesita convertidas (/c/Projects/... -> C:/Projects/...): con la variable
# puesta, openssl no encuentra ningún archivo. Va sólo en la línea del ssh.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
GATEWAY_DIR="${GATEWAY_DIR:-$SCRIPT_DIR/../../lis-arca-gateway}"

REMOTE_DIR="/opt/lis/secrets/arca"
REMOTE_CERT="$REMOTE_DIR/arca_cert.pem"
REMOTE_KEY="$REMOTE_DIR/arca_key.pem"

CHECK_ONLY=false
SERVER=""
for arg in "$@"; do
  case "$arg" in
    --check|--check-only) CHECK_ONLY=true ;;
    -*) echo "Uso: $0 [--check] usuario@ip-del-server" >&2; exit 2 ;;
    *) SERVER="$arg" ;;
  esac
done
SERVER="${SERVER:-${LIS_SERVER:-}}"

if [ "$CHECK_ONLY" = false ] && [ -z "$SERVER" ]; then
  echo "Uso: $0 [--check] usuario@ip-del-server" >&2
  exit 2
fi

# Último valor de KEY en un .env local, sin CR ni comillas. Vacío si no está.
read_local() {
  local file="$1" key="$2"
  [ -f "$file" ] || return 0
  grep -E "^${key}=" "$file" | tail -1 | cut -d= -f2- | tr -d '\r' | sed -e 's/^"//' -e 's/"$//'
}

# Las rutas del .env del gateway son relativas a la raíz de ESE repo (así las
# lee uvicorn cuando lo corrés parado ahí), no a donde estés parado vos.
resolve() {
  case "$1" in
    /*|[A-Za-z]:[/\\]*) printf '%s' "$1" ;;
    *) printf '%s/%s' "$GATEWAY_DIR" "$1" ;;
  esac
}

CERT_FILE="${ARCA_CERT_FILE:-}"
KEY_FILE="${ARCA_KEY_FILE:-}"
if [ -z "$CERT_FILE" ]; then
  CERT_FILE=$(resolve "$(read_local "$GATEWAY_DIR/.env" ARCA_CERT_PATH)")
fi
if [ -z "$KEY_FILE" ]; then
  KEY_FILE=$(resolve "$(read_local "$GATEWAY_DIR/.env" ARCA_PRIVATE_KEY_PATH)")
fi

for f in "$CERT_FILE" "$KEY_FILE"; do
  if [ -z "$f" ] || [ ! -f "$f" ]; then
    echo "ERROR: no encuentro el certificado o la clave privada." >&2
    echo "       Certificado: ${CERT_FILE:-<vacío>}" >&2
    echo "       Clave:       ${KEY_FILE:-<vacío>}" >&2
    echo "       Salen de ARCA_CERT_PATH / ARCA_PRIVATE_KEY_PATH en $GATEWAY_DIR/.env," >&2
    echo "       o de ARCA_CERT_FILE / ARCA_KEY_FILE en el entorno." >&2
    exit 1
  fi
  if [ ! -s "$f" ]; then
    echo "ERROR: $f está vacío." >&2
    exit 1
  fi
done

# PEM y no DER/PKCS#12: el gateway los lee tal cual y se los pasa a openssl
# para firmar el CMS del login. Un .p12 exportado del navegador no sirve así
# (hay que convertirlo antes con `openssl pkcs12 -in x.p12 -out x.pem`).
if ! grep -q 'BEGIN CERTIFICATE' "$CERT_FILE"; then
  echo "ERROR: $CERT_FILE no parece un certificado PEM (no tiene BEGIN CERTIFICATE)." >&2
  exit 1
fi
if ! grep -qE 'BEGIN ([A-Z]+ )?PRIVATE KEY' "$KEY_FILE"; then
  echo "ERROR: $KEY_FILE no parece una clave privada PEM." >&2
  exit 1
fi
if grep -q 'ENCRYPTED' "$KEY_FILE"; then
  echo "ERROR: la clave privada está protegida por passphrase; el gateway no la puede usar." >&2
  echo "       Desprotegela con: openssl rsa -in \"$KEY_FILE\" -out clave.key" >&2
  exit 1
fi
# La CSR no va al server: sirvió una sola vez para pedirle el certificado a
# ARCA. Si se coló acá, casi seguro es que se confundió con el .cert.
if grep -q 'CERTIFICATE REQUEST' "$CERT_FILE"; then
  echo "ERROR: $CERT_FILE es una SOLICITUD (CSR), no el certificado que devolvió ARCA." >&2
  exit 1
fi

cert_cuit=""
cert_subject=""
cert_expiry=""
# Todo lo de openssl es best-effort y va con `|| true`: con `pipefail` puesto,
# un openssl que no puede leer el archivo cortaría el script sin decir por qué
# (su stderr está silenciado). Si no pudo leer, se avisa y se sube igual — la
# validación es una ayuda, no el objetivo del script.
if command -v openssl >/dev/null 2>&1; then
  # Que el par no coincida es el error que más caro sale: el gateway arranca
  # igual, levanta sano, y recién falla al firmar el primer login de WSAA.
  cert_mod=$(openssl x509 -noout -modulus -in "$CERT_FILE" 2>/dev/null || true)
  key_mod=$(openssl rsa -noout -modulus -in "$KEY_FILE" 2>/dev/null || true)

  if [ -z "$cert_mod" ] || [ -z "$key_mod" ]; then
    echo "AVISO: openssl no pudo leer el certificado o la clave; no valido que sean un par." >&2
  elif [ "$cert_mod" != "$key_mod" ]; then
    echo "ERROR: la clave privada no es la de este certificado (no coinciden los módulos)." >&2
    echo "       Cert: $CERT_FILE" >&2
    echo "       Key:  $KEY_FILE" >&2
    exit 1
  else
    cert_subject=$(openssl x509 -noout -subject -in "$CERT_FILE" 2>/dev/null | sed 's/^subject= *//' || true)
    cert_expiry=$(openssl x509 -noout -enddate -in "$CERT_FILE" 2>/dev/null | cut -d= -f2- || true)
    # ARCA pone el CUIT en el serialNumber del subject (CUIT 20304630176).
    cert_cuit=$(printf '%s' "$cert_subject" | grep -oE 'CUIT *[0-9]{11}' | grep -oE '[0-9]{11}' || true)

    if ! openssl x509 -checkend 0 -noout -in "$CERT_FILE" >/dev/null 2>&1; then
      echo "ERROR: el certificado está VENCIDO (venció el $cert_expiry). Renovalo en ARCA." >&2
      exit 1
    fi
    # 30 días: un certificado de ARCA se renueva con trámite, no en el momento.
    if ! openssl x509 -checkend 2592000 -noout -in "$CERT_FILE" >/dev/null 2>&1; then
      echo "AVISO: el certificado vence el $cert_expiry (menos de 30 días)." >&2
    fi
  fi
else
  echo "AVISO: no hay openssl acá, no puedo validar que el par cert/clave coincida." >&2
fi

sha() { # sha256 del archivo, para comparar contra lo que quedó en el server
  if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1
  else openssl dgst -sha256 "$1" 2>/dev/null | awk '{print $NF}'; fi
}
cert_sha=$(sha "$CERT_FILE")
key_sha=$(sha "$KEY_FILE")

echo "Certificado: $CERT_FILE"
[ -n "$cert_subject" ] && echo "             $cert_subject"
[ -n "$cert_expiry" ]  && echo "             vence: $cert_expiry"
echo "             sha256: ${cert_sha:0:16}…"
echo "Clave:       $KEY_FILE"
echo "             sha256: ${key_sha:0:16}…"
if [ -n "$cert_cuit" ]; then
  echo
  echo "CUIT del certificado: $cert_cuit"
  echo "  ARCA_CUIT en el .env de lis-infra tiene que ser EXACTAMENTE ese, y"
  echo "  ARCA_ENVIRONMENT/los WSDL, los del ambiente para el que se emitió"
  echo "  (un certificado de homologación no sirve contra los WSDL productivos)."
fi

if [ "$CHECK_ONLY" = true ]; then
  echo
  echo "Sólo validación (--check): no toqué el server."
  exit 0
fi

echo
echo "Destino:     $SERVER:$REMOTE_DIR/"
echo "             arca_cert.pem + arca_key.pem (chmod 600)"
echo
read -r -p "¿Subirlos? [s/N] " answer
case "$answer" in
  s|S|si|SI|sí) ;;
  *) echo "Cancelado."; exit 0 ;;
esac

CERT_B64=$(base64 < "$CERT_FILE" | tr -d '\n')
KEY_B64=$(base64 < "$KEY_FILE" | tr -d '\n')

echo
echo "==> Subiendo"
{
  printf "CERT_B64='%s'\n" "$CERT_B64"
  printf "KEY_B64='%s'\n" "$KEY_B64"
  printf "REMOTE_DIR='%s'\n" "$REMOTE_DIR"
  cat <<'REMOTE'
set -euo pipefail

stamp=$(date +%Y%m%d-%H%M%S)

# 700 en el directorio: adentro del contenedor el proceso corre como root, que
# lee igual, así que no hace falta abrirlo para nadie más. Si el directorio no
# existía y el contenedor ya estaba levantado, Docker lo creó root:root vacío
# — por eso el mkdir puede necesitar sudo y por eso conviene recrear el
# contenedor después (el compose lo dice también).
if [ ! -d "$REMOTE_DIR" ]; then
  mkdir -p "$REMOTE_DIR" 2>/dev/null || sudo mkdir -p "$REMOTE_DIR"
fi
chmod 700 "$REMOTE_DIR" 2>/dev/null || sudo chmod 700 "$REMOTE_DIR"

write_secret() {
  local dest="$1" payload="$2"

  if [ -f "$dest" ]; then
    cp -p "$dest" "$dest.bak.$stamp"
    echo "    backup: $dest.bak.$stamp"
  fi

  # umask antes de crear: así el archivo nunca existe, ni por un instante, con
  # permisos de lectura para todo el mundo.
  ( umask 077 && printf '%s' "$payload" | base64 -d > "$dest" )
  chmod 600 "$dest"
}

write_secret "$REMOTE_DIR/arca_cert.pem" "$CERT_B64"
write_secret "$REMOTE_DIR/arca_key.pem" "$KEY_B64"

echo
echo "--- $REMOTE_DIR"
ls -l "$REMOTE_DIR"
echo
if command -v sha256sum >/dev/null 2>&1; then
  sha256sum "$REMOTE_DIR/arca_cert.pem" "$REMOTE_DIR/arca_key.pem"
fi
if command -v openssl >/dev/null 2>&1; then
  echo
  openssl x509 -noout -subject -enddate -in "$REMOTE_DIR/arca_cert.pem"
fi
REMOTE
# MSYS_NO_PATHCONV sólo acá: las rutas /opt/lis/... viajan adentro del heredoc
# (stdin), pero si alguna vez alguien las pasa como argumento del ssh, Git Bash
# se las convertiría en C:/Program Files/Git/opt/lis/... (guía §8).
} | MSYS_NO_PATHCONV=1 ssh "$SERVER" bash -s

echo
echo "Comparar con lo local:"
echo "  cert  $cert_sha"
echo "  key   $key_sha"
echo
echo "Ahora en el server, para que el gateway tome el certificado:"
echo "  cd /opt/lis/lis-infra"
echo "  docker compose -f docker-compose.yml -f docker-compose.prod.yml up -d --force-recreate arca-gateway"
echo "  docker compose -f docker-compose.yml -f docker-compose.prod.yml logs --tail=30 arca-gateway"
echo
echo "El TA de WSAA queda cacheado en Redis ~12h: si el gateway ya había"
echo "logueado con el certificado viejo, sigue usando ese ticket hasta que venza."
echo "Para forzarlo: docker compose ... exec redis redis-cli --scan --pattern 'arca:*' | xargs -r redis-cli del"
