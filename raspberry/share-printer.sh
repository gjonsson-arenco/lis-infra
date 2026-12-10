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
#     cualquier térmica de red;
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
  rm -f /etc/systemd/system/lis-printer-share.service /etc/systemd/system/lis-printer-firewall.service /etc/lis-printer.nft /usr/local/sbin/lis-printer-share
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
apt-get install -y -qq nftables python3 >/dev/null
# Versiones anteriores de este script usaban p910nd.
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
# Un pasamanos propio en vez de p910nd. El driver del kernel (usblp) devuelve
# el control apenas encola el último bloque, y al cerrar el dispositivo cancela
# lo que la impresora todavía no aceptó. p910nd cierra enseguida: cuando la
# térmica viene ocupada imprimiendo, el final del ticket se pierde, la
# impresora queda esperando el resto de la imagen y el ticket siguiente sale
# como caracteres sueltos. Éste espera a que el último bloque salga antes de
# cerrar.
cat > /usr/local/sbin/lis-printer-share <<'EOF'
#!/usr/bin/env python3
"""Pasa a la impresora USB lo que llega por TCP, un trabajo por vez."""
import os
import select
import socket
import sys
import time

DEVICE, PORT = sys.argv[1], int(sys.argv[2])
IDLE_SECONDS = 15      # sin datos del LIS: se da el trabajo por terminado
DRAIN_SECONDS = 60     # espera a que la impresora acepte el último bloque
# DLE DC4 8: comando de tiempo real de ESC/POS que vacía los buffers. La
# impresora lo atiende aunque esté en el medio de una imagen, y contesta
# 37 25 00 cuando terminó.
CLEAR_BUFFERS = bytes([0x10, 0x14, 0x08, 0x01, 0x03, 0x14, 0x01, 0x06, 0x02, 0x08])
CLEAR_DONE = bytes([0x37, 0x25, 0x00])
CLEAR_SECONDS = 3


def log(message):
    print(message, flush=True)


def write_all(fd, data):
    view = memoryview(data)
    while view:
        view = view[os.write(fd, view):]


def clear(fd):
    """Deja la impresora en limpio antes del trabajo.

    Si el trabajo anterior llegó dañado (un corte de red, una caída de tensión
    en el USB), la impresora queda esperando el resto de una imagen y se come
    el siguiente como si fueran datos: sale basura, o nada. Vaciarle el buffer
    antes de cada ticket hace que un trabajo malo no arruine los que siguen.
    """
    started = time.monotonic()
    answer = b""
    os.write(fd, CLEAR_BUFFERS)
    while CLEAR_DONE not in answer and time.monotonic() - started < CLEAR_SECONDS:
        if select.select([fd], [], [], 0.1)[0]:
            answer += os.read(fd, 64)
    return CLEAR_DONE in answer, time.monotonic() - started


def drain(fd):
    """Espera a que usblp termine de mandar lo último que se le escribió."""
    started = time.monotonic()
    poller = select.poll()
    poller.register(fd, select.POLLOUT)
    done = bool(poller.poll(DRAIN_SECONDS * 1000))
    # Un respiro más: POLLOUT también se prende si la impresora avisa sin papel.
    time.sleep(0.3)
    return done, time.monotonic() - started


def serve(conn, peer):
    conn.settimeout(IDLE_SECONDS)
    total = 0
    started = time.monotonic()
    fd = os.open(DEVICE, os.O_RDWR)
    try:
        cleared, clearing = clear(fd)
        while True:
            try:
                chunk = conn.recv(8192)
            except socket.timeout:
                log(f"{peer}: sin datos hace {IDLE_SECONDS}s, corto")
                break
            if not chunk:
                break
            write_all(fd, chunk)
            total += len(chunk)
        done, waited = drain(fd)
    finally:
        os.close(fd)
    state = "ok" if done else "la impresora no terminó de aceptar los datos"
    if not cleared:
        state += ", la impresora no confirmó la limpieza"
    log(
        f"{peer}: {total} bytes en {time.monotonic() - started:.1f} s "
        f"(limpieza {clearing * 1000:.0f} ms, espera final {waited * 1000:.0f} ms), {state}"
    )


def main():
    server = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    server.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    server.bind(("0.0.0.0", PORT))
    server.listen(8)
    log(f"escuchando en {PORT} para {DEVICE}")
    while True:
        conn, (peer, _) = server.accept()
        try:
            serve(conn, peer)
        except OSError as error:
            log(f"{peer}: no se pudo imprimir: {error}")
        finally:
            conn.close()


main()
EOF
chmod 755 /usr/local/sbin/lis-printer-share

cat > /etc/systemd/system/lis-printer-share.service <<EOF
[Unit]
Description=LIS: la térmica USB del tótem, compartida en el puerto $PORT
After=network-online.target lis-printer-firewall.service
Wants=network-online.target
Requires=lis-printer-firewall.service

[Service]
ExecStart=/usr/local/sbin/lis-printer-share $DEVICE $PORT
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF

# En las Raspberry hasta la 3, el controlador USB por defecto (dwc_otg) pierde
# de vez en cuando un pedazo de lo que se le manda a un dispositivo "lento"
# como la térmica, sobre todo con el equipo ocupado. La impresora queda
# desfasada y el resto del ticket sale como caracteres sueltos. Con dwc2, el
# controlador alternativo, no pasa (CEBAC, 2026-12-10: 2 de 18 tickets malos
# en cada arranque con dwc_otg, 0 de 38 con dwc2).
REBOOT_NEEDED=0
usb_driver="$(basename "$(readlink /sys/bus/usb/devices/usb1/../driver 2>/dev/null)" 2>/dev/null || true)"
if [ "$usb_driver" = "dwc_otg" ]; then
  echo "==> Controlador USB: dwc2 en lugar de dwc_otg"
  if ! grep -q '^dtoverlay=dwc2,dr_mode=host # lis' /boot/firmware/config.txt; then
    printf '\n[all]\ndtoverlay=dwc2,dr_mode=host # lis\n' >> /boot/firmware/config.txt
  fi
  REBOOT_NEEDED=1
fi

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

if [ "$REBOOT_NEEDED" -eq 1 ]; then
  echo
  echo "IMPORTANTE: reiniciá la Raspberry (sudo reboot) para que tome el controlador"
  echo "USB nuevo. Hasta entonces algún ticket puede salir con caracteres sueltos."
fi
