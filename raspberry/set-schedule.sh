#!/usr/bin/env bash
#
# Horario de la Raspberry: se apaga sola a una hora y se prende sola a otra.
#
#   sudo ./set-schedule.sh --on 06:00 --off 20:00
#   sudo ./set-schedule.sh --disable
#
# Sólo Raspberry Pi 5: usa el reloj de la placa (RTC), que la despierta
# estando apagada. La fuente tiene que quedar enchufada. Requiere haber
# corrido install.sh antes.
#
# Qué hace:
#   - a la hora de --off programa la alarma del reloj para el próximo --on y
#     apaga la Raspberry (antes le pide al televisor que se apague, por
#     HDMI-CEC, si el televisor lo soporta);
#   - al prender, le pide al televisor que se prenda y cambie a esta entrada;
#   - deja el bootloader en apagado de bajo consumo (POWER_OFF_ON_HALT=1,
#     WAKE_ON_GPIO=0), que es lo que la documentación de la Pi 5 pide para
#     despertar por alarma.
#
# Si alguien la prende a mano fuera de horario (o vuelve la luz de noche),
# queda prendida hasta el próximo --off.
#
# Se puede volver a correr: pisa el horario con el nuevo.

set -euo pipefail

ON=""
OFF=""
DISABLE=0

usage() {
  sed -n '2,25p' "$0" | sed 's/^# \{0,1\}//'
  exit "${1:-0}"
}

while [ $# -gt 0 ]; do
  case "$1" in
    --on) ON="$2"; shift 2 ;;
    --off) OFF="$2"; shift 2 ;;
    --disable) DISABLE=1; shift ;;
    -h|--help) usage 0 ;;
    *) echo "Opción desconocida: $1" >&2; usage 2 ;;
  esac
done

[ "$(id -u)" -eq 0 ] || { echo "Correlo con sudo." >&2; exit 1; }

if [ "$DISABLE" -eq 1 ]; then
  systemctl disable --now lis-kiosk-poweroff.timer >/dev/null 2>&1 || true
  systemctl disable lis-kiosk-tv-on.service >/dev/null 2>&1 || true
  rm -f /etc/systemd/system/lis-kiosk-poweroff.timer /etc/systemd/system/lis-kiosk-poweroff.service \
        /etc/systemd/system/lis-kiosk-tv-on.service /usr/local/sbin/lis-kiosk-poweroff \
        /usr/local/sbin/lis-kiosk-tv /etc/lis-kiosk-schedule.conf
  [ -w /sys/class/rtc/rtc0/wakealarm ] && echo 0 > /sys/class/rtc/rtc0/wakealarm || true
  systemctl daemon-reload
  echo "Horario desactivado: la Raspberry queda prendida todo el día."
  exit 0
fi

hhmm='^([01][0-9]|2[0-3]):[0-5][0-9]$'
[[ "$ON" =~ $hhmm ]] || { echo "--on HH:MM (p. ej. 06:00)." >&2; exit 2; }
[[ "$OFF" =~ $hhmm ]] || { echo "--off HH:MM (p. ej. 20:00)." >&2; exit 2; }
[ "$ON" != "$OFF" ] || { echo "--on y --off no pueden ser la misma hora." >&2; exit 2; }
[ -e /sys/class/rtc/rtc0/wakealarm ] || {
  echo "Esta placa no tiene reloj con alarma (hace falta una Raspberry Pi 5)." >&2; exit 1; }

echo "==> Paquetes"
export DEBIAN_FRONTEND=noninteractive
apt-get install -y -qq v4l-utils >/dev/null 2>&1 || echo "    sin v4l-utils: no se le va a avisar al televisor." >&2

echo "==> Bootloader: apagado de bajo consumo"
if command -v rpi-eeprom-config >/dev/null; then
  current=$(rpi-eeprom-config)
  wanted=$(printf '%s\n' "$current" | grep -vE '^(POWER_OFF_ON_HALT|WAKE_ON_GPIO)=' ; printf 'POWER_OFF_ON_HALT=1\nWAKE_ON_GPIO=0\n')
  if [ "$(printf '%s\n' "$current" | grep -E '^(POWER_OFF_ON_HALT|WAKE_ON_GPIO)=' | sort | tr '\n' ' ')" != "POWER_OFF_ON_HALT=1 WAKE_ON_GPIO=0 " ]; then
    tmp=$(mktemp)
    printf '%s\n' "$wanted" > "$tmp"
    rpi-eeprom-config --apply "$tmp" >/dev/null
    rm -f "$tmp"
    echo "    actualizado: se aplica en el próximo reinicio."
  else
    echo "    ya estaba."
  fi
else
  echo "    no encontré rpi-eeprom-config; el bootloader queda como estaba." >&2
fi

echo "==> Horario (/etc/lis-kiosk-schedule.conf)"
cat > /etc/lis-kiosk-schedule.conf <<EOF
# Lo escribe raspberry/set-schedule.sh.
ON_AT="$ON"
OFF_AT="$OFF"
EOF

echo "==> Televisor (/usr/local/sbin/lis-kiosk-tv)"
cat > /usr/local/sbin/lis-kiosk-tv <<'EOF'
#!/usr/bin/env bash
# lis-kiosk-tv on|off: le pide al televisor que se prenda o se apague por
# HDMI-CEC. Si el televisor no lo soporta, no pasa nada.
command -v cec-ctl >/dev/null || exit 0
for dev in /dev/cec*; do
  [ -e "$dev" ] || continue
  cec-ctl -d "$dev" --playback >/dev/null 2>&1 || continue
  case "${1:-}" in
    on)  cec-ctl -d "$dev" --to 0 --image-view-on >/dev/null 2>&1
         cec-ctl -d "$dev" --to 15 --active-source "phys-addr=$(cec-ctl -d "$dev" 2>/dev/null | awk '/Physical Address/ {print $NF; exit}')" >/dev/null 2>&1 ;;
    off) cec-ctl -d "$dev" --to 0 --standby >/dev/null 2>&1 ;;
  esac
done
exit 0
EOF
chmod 755 /usr/local/sbin/lis-kiosk-tv

echo "==> Apagado (/usr/local/sbin/lis-kiosk-poweroff)"
cat > /usr/local/sbin/lis-kiosk-poweroff <<'EOF'
#!/usr/bin/env bash
# Programa la alarma del reloj para la próxima hora de encendido y apaga.
set -eu
source /etc/lis-kiosk-schedule.conf
now=$(date +%s)
wake=$(date -d "today $ON_AT" +%s)
[ "$wake" -gt $((now + 120)) ] || wake=$(date -d "tomorrow $ON_AT" +%s)
echo 0 > /sys/class/rtc/rtc0/wakealarm
echo "$wake" > /sys/class/rtc/rtc0/wakealarm
echo "lis-kiosk: apagando; vuelve a prender el $(date -d "@$wake" '+%d/%m %H:%M')"
/usr/local/sbin/lis-kiosk-tv off
systemctl poweroff
EOF
chmod 755 /usr/local/sbin/lis-kiosk-poweroff

cat > /etc/systemd/system/lis-kiosk-poweroff.service <<'EOF'
[Unit]
Description=LIS: apagado diario de la Raspberry (se prende sola por la alarma del reloj)

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/lis-kiosk-poweroff
EOF

cat > /etc/systemd/system/lis-kiosk-poweroff.timer <<EOF
[Unit]
Description=LIS: apagado diario de la Raspberry

[Timer]
OnCalendar=*-*-* $OFF:00
Persistent=false

[Install]
WantedBy=timers.target
EOF

cat > /etc/systemd/system/lis-kiosk-tv-on.service <<'EOF'
[Unit]
Description=LIS: prender el televisor al arrancar (HDMI-CEC)
After=lis-kiosk.service

[Service]
Type=oneshot
ExecStartPre=/bin/sleep 10
ExecStart=/usr/local/sbin/lis-kiosk-tv on

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
systemctl enable --now lis-kiosk-poweroff.timer >/dev/null
systemctl enable lis-kiosk-tv-on.service >/dev/null

cat <<EOF

Listo: se apaga todos los días a las $OFF y se prende sola a las $ON.
Para probarlo ya (apaga ahora y vuelve a prender a la próxima $ON):
  sudo systemctl start lis-kiosk-poweroff
Para sacarlo:
  sudo ./set-schedule.sh --disable
EOF
