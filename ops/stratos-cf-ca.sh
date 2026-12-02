#!/usr/bin/env bash
# Traegt die CA des Upstreams am CF-Endpunkt in Stratos nach.
#
# Warum ueberhaupt: Stratos' CAPI-Client prueft das Zertifikat der CF-API
# ausschliesslich gegen die CA am Endpunkt (cnsiRecord.CACert) und ignoriert
# "Skip SSL validation". Ein Endpunkt ohne CA meldet sich verbunden - die
# Token-Erneuerung laeuft ueber einen anderen Client -, aber jede Seite, die
# CF liest (Marketplace, Orgs, Apps), endet mit "endpoint is unreachable" und
# im Log mit "x509: certificate signed by unknown authority".
#
# Die automatische Registrierung (AUTO_REG_CF_*) setzt die CA zwar, laeuft in
# Stratos 5.6.1 aber nur bei UAA-Anmeldung (authuaa.go ruft die Login-Hooks,
# authlocal.go nicht). Hier meldet sich der lokale Benutzer an; ein von Hand
# registrierter Endpunkt bleibt ohne CA. Deshalb dieses Skript.
#
# Idempotent: stimmt die CA schon und ist Skip-SSL aus, aendert es nichts.
set -euo pipefail
cd "$(dirname "$0")/.." && set -a && . versions.env && set +a

CTX="kind-${KIND_CLUSTER_NAME}"
K="kubectl --context ${CTX}"
NS="${STRATOS_NAMESPACE}"
. ops/stratos-api.sh

# Dieselbe Adresse wie AUTO_REG_CF_URL im Manifest, von dort gelesen, damit
# sie nur an einer Stelle steht.
CF_URL=$(sed -n '/name: AUTO_REG_CF_URL/{n;s/^[[:space:]]*value:[[:space:]]*//p}' stratos/stratos.yaml)
CF_HOST=${CF_URL#https://}
[ -n "$CF_HOST" ] || { echo "   AUTO_REG_CF_URL nicht in stratos/stratos.yaml gefunden"; exit 1; }

# Die CA kommt aus dem Secret, das ops/stratos.sh bei jedem Lauf aus dem
# laufenden CF-Aufbau kopiert - dieselbe Quelle wie die automatische
# Registrierung, also kein zweiter Weg zur Datei im Upstream.
$K -n "$NS" get secret stratos-cf-ca -o jsonpath='{.data.ca\.crt}' | base64 -d > "$TMP/cf-ca.crt"
[ -s "$TMP/cf-ca.crt" ] || { echo "   FEHLT: Secret stratos-cf-ca - zuerst make stratos"; exit 1; }

stratos_api_login

stratos_curl "$BASE/api/v1/endpoints" > "$TMP/endpoints.json"
GUID=$(jq -r --arg h "$CF_HOST" '[.[] | select(.cnsi_type=="cf" and .api_endpoint.Host==$h)][0].guid // empty' "$TMP/endpoints.json")
if [ -z "$GUID" ]; then
  echo "   Kein CF-Endpunkt fuer ${CF_URL} in Stratos registriert."
  echo "   Registrieren in der Oberflaeche, danach dieses Target erneut."
  exit 1
fi

WANT=$(cat "$TMP/cf-ca.crt")
HAVE=$(jq -r --arg g "$GUID" '.[] | select(.guid==$g) | .ca_cert' "$TMP/endpoints.json")
SKIP=$(jq -r --arg g "$GUID" '.[] | select(.guid==$g) | .skip_ssl_validation' "$TMP/endpoints.json")
# $(...) schneidet abschliessende Zeilenumbrueche bei beiden ab; so zaehlt ein
# fehlendes letztes \n in der gespeicherten PEM nicht als Unterschied.
if [ "$HAVE" = "$WANT" ] && [ "$SKIP" = "false" ]; then
  echo "   CF-Endpunkt ${GUID}: CA stimmt bereits"
  exit 0
fi

# skipSSL=false: Skip-SSL wirkt beim CAPI-Client ohnehin nicht, verdeckt bei
# anderen Clients aber Fehler, die man sehen will.
stratos_curl -o /dev/null -X POST "$BASE/api/v1/endpoints/${GUID}" \
  -H "X-Xsrf-Token: ${XSRF}" \
  --data-urlencode "id=${GUID}" \
  --data-urlencode "skipSSL=false" \
  --data-urlencode "ca_cert@$TMP/cf-ca.crt"
echo "   CF-Endpunkt ${GUID}: CA des Upstreams hinterlegt, Skip-SSL aus"
