#!/usr/bin/env bash
# Cloud Foundry in Stratos: registrieren, CA hinterlegen, verbinden - ohne
# Browser.
#
# Warum nicht die automatische Registrierung (AUTO_REG_CF_* im Manifest):
# Stratos (geprueft 5.6.1 und 5.7.0) fuehrt sie nur bei UAA-Anmeldung aus (authuaa.go ruft die
# Login-Hooks, authlocal.go nicht). Hier meldet sich der lokale Benutzer an;
# ohne dieses Skript bliebe ein Handgriff in der Oberflaeche.
#
# Warum die CA so wichtig ist: Stratos' CAPI-Client prueft das Zertifikat der
# CF-API ausschliesslich gegen die CA am Endpunkt (cnsiRecord.CACert) und
# ignoriert "Skip SSL validation". Ein Endpunkt ohne CA meldet sich verbunden
# - die Token-Erneuerung laeuft ueber einen anderen Client -, aber jede Seite,
# die CF liest (Marketplace, Orgs, Apps), endet mit "endpoint is unreachable"
# und im Log mit "x509: certificate signed by unknown authority".
#
# Idempotent:
#   - registriert nur, wenn es keinen CF-Endpunkt fuer die Adresse gibt;
#   - setzt die CA nur, wenn sie abweicht;
#   - verbindet nur, wenn der Admin noch nicht verbunden ist. Eine bestehende
#     Verbindung, auch mit anderem CF-Benutzer, bleibt unangetastet.
set -euo pipefail
cd "$(dirname "$0")/.." && set -a && . versions.env && set +a

CTX="kind-${KIND_CLUSTER_NAME}"
K="kubectl --context ${CTX}"
NS="${STRATOS_NAMESPACE}"
. ops/stratos-api.sh

# Adresse und Name aus dem Manifest (AUTO_REG_CF_*), damit sie nur an einer
# Stelle stehen.
CF_URL=$(sed -n '/name: AUTO_REG_CF_URL/{n;s/^[[:space:]]*value:[[:space:]]*//p}' stratos/stratos.yaml)
CF_NAME=$(sed -n '/name: AUTO_REG_CF_NAME/{n;s/^[[:space:]]*value:[[:space:]]*//p}' stratos/stratos.yaml)
CF_HOST=${CF_URL#https://}
[ -n "$CF_HOST" ] && [ -n "$CF_NAME" ] || { echo "   AUTO_REG_CF_URL/_NAME nicht in stratos/stratos.yaml gefunden"; exit 1; }

# Die CA kommt aus dem Secret, das ops/stratos.sh bei jedem Lauf aus dem
# laufenden CF-Aufbau kopiert - dieselbe Quelle wie die automatische
# Registrierung, also kein zweiter Weg zur Datei im Upstream.
$K -n "$NS" get secret stratos-cf-ca -o jsonpath='{.data.ca\.crt}' | base64 -d > "$TMP/cf-ca.crt"
[ -s "$TMP/cf-ca.crt" ] || { echo "   FEHLT: Secret stratos-cf-ca - zuerst make stratos"; exit 1; }

# Derselbe Benutzer wie bei make cf-login. Das Passwort steht im Upstream und
# wird bei jedem Neuaufbau neu erzeugt - deshalb von dort, nicht kopiert.
# Unterschale: secrets.sh setzt viele Variablen, gebraucht wird eine.
SECRETS="${CF_DIR:-}/temp/secrets.sh"
[ -f "$SECRETS" ] || { echo "   FEHLT: ${SECRETS} (CF_DIR=${CF_DIR:-leer})"; exit 1; }
( . "$SECRETS" && printf '%s' "$CC_ADMIN_PASSWORD" ) > "$TMP/cf-pw"
chmod 600 "$TMP/cf-pw"
[ -s "$TMP/cf-pw" ] || { echo "   CC_ADMIN_PASSWORD leer in ${SECRETS}"; exit 1; }

stratos_api_login

stratos_curl "$BASE/api/v1/endpoints" > "$TMP/endpoints.json"
GUID=$(jq -r --arg h "$CF_HOST" '[.[] | select(.cnsi_type=="cf" and .api_endpoint.Host==$h)][0].guid // empty' "$TMP/endpoints.json")

if [ -z "$GUID" ]; then
  # Ohne cnsi_client_id nimmt Stratos seinen Standard-Client "cf" - derselbe,
  # den die cf-CLI benutzt.
  stratos_curl -X POST "$BASE/api/v1/endpoints" \
    -H "X-Xsrf-Token: ${XSRF}" \
    --data-urlencode "endpoint_type=cf" \
    --data-urlencode "cnsi_name=${CF_NAME}" \
    --data-urlencode "api_endpoint=${CF_URL}" \
    --data-urlencode "skip_ssl_validation=false" \
    --data-urlencode "ca_cert@$TMP/cf-ca.crt" > "$TMP/register.json"
  GUID=$(jq -r '.guid // empty' "$TMP/register.json")
  [ -n "$GUID" ] || { echo "   Registrierung ohne GUID:"; cat "$TMP/register.json"; exit 1; }
  echo "   CF-Endpunkt ${CF_NAME} registriert (${GUID})"
else
  WANT=$(cat "$TMP/cf-ca.crt")
  HAVE=$(jq -r --arg g "$GUID" '.[] | select(.guid==$g) | .ca_cert' "$TMP/endpoints.json")
  SKIP=$(jq -r --arg g "$GUID" '.[] | select(.guid==$g) | .skip_ssl_validation' "$TMP/endpoints.json")
  # $(...) schneidet abschliessende Zeilenumbrueche bei beiden ab; so zaehlt
  # ein fehlendes letztes \n in der gespeicherten PEM nicht als Unterschied.
  if [ "$HAVE" = "$WANT" ] && [ "$SKIP" = "false" ]; then
    echo "   CF-Endpunkt vorhanden (${GUID}), CA stimmt"
  else
    # skipSSL=false: Skip-SSL wirkt beim CAPI-Client ohnehin nicht, verdeckt
    # bei anderen Clients aber Fehler, die man sehen will.
    stratos_curl -o /dev/null -X POST "$BASE/api/v1/endpoints/${GUID}" \
      -H "X-Xsrf-Token: ${XSRF}" \
      --data-urlencode "id=${GUID}" \
      --data-urlencode "skipSSL=false" \
      --data-urlencode "ca_cert@$TMP/cf-ca.crt"
    echo "   CF-Endpunkt vorhanden (${GUID}), CA des Upstreams hinterlegt, Skip-SSL aus"
  fi
fi

# Verbunden ist der Endpunkt, wenn /pp/v1/info fuer ihn einen Benutzer
# nennt. Die Endpunktliste sagt das nicht.
CONNECTED=$(stratos_curl "$BASE/pp/v1/info" | jq -r --arg g "$GUID" '.endpoints.cf[$g].user.name // empty')
if [ -n "$CONNECTED" ]; then
  echo "   CF-Endpunkt verbunden als ${CONNECTED}"
  exit 0
fi

# connect_type creds: das CF-Plugin nimmt nur Benutzer und Passwort an.
# Stratos holt damit selbst ein Token bei der UAA und speichert nur das.
stratos_curl -o /dev/null -X POST "$BASE/api/v1/tokens" \
  -H "X-Xsrf-Token: ${XSRF}" \
  --data-urlencode "cnsi_guid=${GUID}" \
  --data-urlencode "connect_type=creds" \
  --data-urlencode "username=ccadmin" \
  --data-urlencode "password@$TMP/cf-pw"
echo "   CF-Endpunkt verbunden als ccadmin"
