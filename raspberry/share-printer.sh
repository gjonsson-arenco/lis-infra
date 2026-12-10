#!/usr/bin/env bash
#
# Comparte por la red la térmica de tickets conectada por USB a la Raspberry
# (la del tótem), para que el LIS le mande el ticket directo, sin pasar por el
# diálogo de impresión del navegador.
#
#   sudo ./share-printer.sh --allow 192.168.4.95
#   sudo ./share-printer.sh --disable
#
# Qué hace:
#   - publica la impresora USB (/dev/usb/lp0) en el puerto 9100, en crudo, como
#     cualquier térmica de red (p910nd);
#   - deja entrar a ese puerto sólo al servidor del LIS (--allow): cualquiera
#     que llegue al 9100 puede imprimir.
#
# Después, en el LIS (Configuración > Sistema > Dispositivos):
#   1. Nueva impresora: lenguaje ESC/POS, dirección = la IP de esta Raspberry,
#      puerto 9100. Probarla con "Imprimir prueba".
#   2. En el tótem, elegirla en "Impresora de tickets".
# La Raspberry necesita IP fija o reserva DHCP: el LIS guarda la IP.
#
# La cola de CUPS, si había una, queda como respaldo: es la que usa el
# navegador cuando el tótem no tiene impresora asignada en el LIS.
#
# Se puede volver a correr: pisa la configuración con la nueva.
#
# Opciones:
#   --allow IP[,IP]   Quién puede imprimir: el servidor del LIS. Obligatoria.
#   --device RUTA     La impresora. Default /dev/usb/lp0.
#   --port PUERTO     9100, 9101 o 9102. Default 9100.
#   --disable         Deja de compartirla.

set -euo pipefail

ALLOW=""
DEVICE="/dev/usb/lp0"
PORT=9100
DISABLE=0

usage() {
  sed -n '2,32p' "$0" | sed 's/^# \{0,1\}//'
  exit "${1:-0}"
}

while [ $# -gt 0 ]; do
  case "$1" in
    --allow) ALLOW="$2"; shift 2 ;;
    --device) DEVICE="$2"; shift 2 ;;
    --port) PORT="$2"; shift 2 ;;
    --disable) DISABLE=1; shift ;;
    -h|--help) usage 0 ;;
    *) echo "Opción desconocida: $1" >&2; usage 2 ;;
  esac
done

[ "$(id -u)" -eq 0 ] || { echo "Correlo con sudo." >&2; exit 1; }

if [ "$DISABLE" -eq 1 ]; then
  systemctl disable --now lis-printer-share.service lis-printer-firewall.service >/dev/null 2>&1 || true
  nft delete table inet lis_printer >/dev/null 2>&1 || true
  rm -f /etc/systemd/system/lis-printer-share.service /etc/systemd/system/lis-printer-firewall.service /etc/lis-printer.nft
  systemctl daemon-reload
  echo "La impresora dejó de compartirse por la red."
  exit 0
fi

[ -n "$ALLOW" ] || { echo "Falta --allow (la IP del servidor del LIS)." >&2; exit 2; }
case "$PORT" in 9100|9101|9102) ;; *) echo "--port: 9100, 9101 o 9102." >&2; exit 2 ;; esac
ipv4='^([0-9]{1,3}\.){3}[0-9]{1,3}$'
IFS=',' read -r -a allowed <<< "$ALLOW"
for ip in "${allowed[@]}"; do
  [[ "$ip" =~ $ipv4 ]] || { echo "--allow: '$ip' no es una IP." >&2; exit 2; }
done

echo "==> Paquetes"
export DEBIAN_FRONTEND=noninteractive
apt-get install -y -qq p910nd nftables >/dev/null
# El servicio que trae el paquete no se usa: lo maneja lis-printer-share.
systemctl disable --now p910nd.service >/dev/null 2>&1 || true

[ -e "$DEVICE" ] || echo "    ojo: $DEVICE no existe ahora (¿la impresora está prendida y enchufada?). Sigue igual." >&2

echo "==> Firewall: el $PORT sólo para $ALLOW"
cat > /etc/lis-printer.nft <<EOF
# Lo escribe raspberry/share-printer.sh. Sólo el servidor del LIS imprime.
table inet lis_printer
delete table inet lis_printer
table inet lis_printer {
  chain input {
    type filter hook input priority 0; policy accept;
    tcp dport $PORT ip saddr { $(IFS=,; echo "${allowed[*]}") } accept
    tcp dport $PORT drop
  }
}
EOF

cat > /etc/systemd/system/lis-printer-firewall.service <<'EOF'
[Unit]
Description=LIS: sólo el servidor del LIS llega a la impresora compartida
Before=lis-printer-share.service
After=network-pre.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/sbin/nft -f /etc/lis-printer.nft
ExecStop=/usr/sbin/nft delete table inet lis_printer

[Install]
WantedBy=multi-user.target
EOF

echo "==> Servicio (lis-printer-share.service)"
# -d: en primer plano, para systemd. -b: bidireccional. El último número es el
# puerto: 0 = 9100, 1 = 9101, 2 = 9102.
cat > /etc/systemd/system/lis-printer-share.service <<EOF
[Unit]
Description=LIS: la térmica USB del tótem, compartida en el puerto $PORT
After=network-online.target lis-printer-firewall.service
Wants=network-online.target
Requires=lis-printer-firewall.service

[Service]
ExecStart=/usr/sbin/p910nd -d -b -f $DEVICE $((PORT - 9100))
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
systemctl enable lis-printer-firewall.service lis-printer-share.service >/dev/null
systemctl restart lis-printer-firewall.service lis-printer-share.service

cat <<EOF

Listo: la impresora quedó compartida en $(hostname -I | awk '{print $1}'):$PORT, sólo para $ALLOW.
En el LIS, Dispositivos: darla de alta como impresora ESC/POS con esa
dirección y puerto, probarla, y elegirla en el tótem ("Impresora de tickets").
Para ver qué pasa:
  journalctl -u lis-printer-share -f
EOF
