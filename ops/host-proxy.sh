#!/usr/bin/env bash
# nginx und Let's Encrypt auf dem Wirt: der Weg von aussen zu Stratos.
# Laeuft als root (make host-proxy ruft es mit sudo auf).
#
# Idempotent: Pakete, Konfiguration und Zertifikat werden nur angelegt, wenn
# sie fehlen oder abweichen; ein vorhandenes Zertifikat wird nicht neu geholt
# (Let's Encrypt begrenzt neue Zertifikate je Name und Woche).
#
# Die Firewall gehoert NICHT hierher: die im ZapX-Panel kann nur der Mensch
# setzen, und ufw neben Docker veraendert die FORWARD-Kette, durch die kind
# seinen Verkehr schickt - das verdient eine eigene, bewusste Entscheidung.
set -euo pipefail
cd "$(dirname "$0")/.." && set -a && . versions.env && set +a
[ "$(id -u)" = 0 ] || { echo "   als root aufrufen: make host-proxy"; exit 1; }

CONF=stratos/proxy.local.yaml
[ -f "$CONF" ] || { echo "   FEHLT: $CONF - zuerst make stratos-proxy"; exit 1; }
conf() { sed -n "s/^$1:[[:space:]]*//p" "$CONF" | head -n1; }
STRATOS_PUBLIC_HOST=$(conf public_host)
STRATOS_LISTEN_IP=$(conf listen_ip)
[ -n "$STRATOS_PUBLIC_HOST" ] && [ -n "$STRATOS_LISTEN_IP" ] || {
  echo "   $CONF: public_host und listen_ip muessen gesetzt sein"; exit 1; }
export STRATOS_PUBLIC_HOST STRATOS_LISTEN_IP STRATOS_GATEWAY_HOST

# Vorher pruefen statt certbot scheitern lassen: ein fehlgeschlagener Versuch
# zaehlt bei Let's Encrypt gegen das Limit fuer Fehlversuche.
ip -4 -o addr show | awk '{print $4}' | cut -d/ -f1 | grep -qx "$STRATOS_LISTEN_IP" || {
  echo "   listen_ip ${STRATOS_LISTEN_IP} liegt an keiner Schnittstelle dieses Rechners"; exit 1; }
getent ahostsv4 "$STRATOS_PUBLIC_HOST" | awk '{print $1}' | sort -u | grep -qx "$STRATOS_LISTEN_IP" || {
  echo "   ${STRATOS_PUBLIC_HOST} loest nicht auf ${STRATOS_LISTEN_IP} auf - A-Eintrag pruefen"; exit 1; }

echo ">> Pakete"
need=()
command -v nginx >/dev/null || need+=(nginx)
command -v certbot >/dev/null || need+=(certbot)
if [ ${#need[@]} -gt 0 ]; then
  DEBIAN_FRONTEND=noninteractive apt-get install -y -q "${need[@]}" >/dev/null
  echo "   installiert: ${need[*]}"
else
  echo "   vorhanden"
fi

# Schreibt eine gerenderte Vorlage nach sites-available und verlinkt sie.
site() {
  local name=$1 tpl=$2 vars=$3
  envsubst "$vars" < "$tpl" > "/etc/nginx/sites-available/$name"
  ln -sf "/etc/nginx/sites-available/$name" "/etc/nginx/sites-enabled/$name"
}

echo ">> nginx: Port 80"
# Die Standardseite des Pakets lauscht auf allen Adressen und kollidiert mit
# kind auf 127.0.0.1:80; ihre Aufgabe (Default-Server) uebernimmt Teil 1.
rm -f /etc/nginx/sites-enabled/default
site stratos-http host/nginx-stratos-http.conf.template '${STRATOS_PUBLIC_HOST} ${STRATOS_LISTEN_IP}'
LIVE="/etc/letsencrypt/live/${STRATOS_PUBLIC_HOST}"
# Ohne Zertifikat darf Teil 2 nicht aktiv sein, sonst startet nginx nicht.
[ -f "$LIVE/fullchain.pem" ] || rm -f /etc/nginx/sites-enabled/stratos-https
nginx -t -q
# restart statt reload: nach der Installation laeuft nginx nicht (die
# Standardseite scheiterte am belegten Port), und reload braucht einen
# laufenden Prozess.
systemctl restart nginx

echo ">> Zertifikat ${STRATOS_PUBLIC_HOST}"
if [ -f "$LIVE/fullchain.pem" ]; then
  echo "   vorhanden, gueltig bis $(openssl x509 -in "$LIVE/fullchain.pem" -noout -enddate | cut -d= -f2)"
else
  # Ohne E-Mail: Let's Encrypt verschickt keine Ablauf-Erinnerungen mehr, und
  # eine Adresse waere ein personenbezogenes Datum ohne Nutzen. Die Erneuerung
  # laeuft ueber certbot.timer.
  certbot certonly --webroot -w /var/www/html -d "$STRATOS_PUBLIC_HOST" \
    --non-interactive --agree-tos --register-unsafely-without-email
fi

# Nach einer Erneuerung liest nginx das neue Zertifikat erst nach reload.
install -D -m 755 /dev/stdin /etc/letsencrypt/renewal-hooks/deploy/reload-nginx <<'HOOK'
#!/bin/sh
systemctl reload nginx
HOOK

echo ">> nginx: Stratos auf 443"
site stratos-https host/nginx-stratos-https.conf.template '${STRATOS_PUBLIC_HOST} ${STRATOS_GATEWAY_HOST} ${STRATOS_LISTEN_IP}'
nginx -t -q
systemctl reload nginx
systemctl is-active --quiet certbot.timer || echo "   WARNUNG: certbot.timer laeuft nicht - keine automatische Erneuerung"
echo "   https://${STRATOS_PUBLIC_HOST}"
