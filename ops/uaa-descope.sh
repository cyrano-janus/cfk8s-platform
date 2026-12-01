#!/usr/bin/env bash
# Descope als Anmeldung fuer Cloud Foundry und Stratos.
#
# Traegt in der UAA ein:
#   - den Identitaetsanbieter "descope" (OIDC), damit sich Benutzer aus dem
#     Descope-Projekt an der UAA anmelden koennen;
#   - die Gruppe stratos.admin und den OAuth-Client "stratos", mit dem Stratos
#     seine Benutzer ueber die UAA anmeldet;
# und im Cluster das Secret stratos-uaa mit dem Client-Secret fuer Stratos.
#
# Warum ueber die UAA und nicht Descope direkt in Stratos: Stratos kennt nur
# einen lokalen Benutzer oder die UAA (AUTH_ENDPOINT_TYPE local|remote). Ueber
# die UAA gilt dieselbe Anmeldung auch fuer die cf-CLI.
#
# Warum ueber die UAA-API und nicht ueber Chart-Values: das UAA-Chart des
# Upstreams bietet keinen Value fuer externe Anbieter, und der Upstream bleibt
# unveraendert (CLAUDE.md, Regel 5). Die API ist derselbe Weg, den ein
# Zielsystem fuer Anbieter nach der Installation nimmt.
#
# Idempotent: Anbieter, Gruppe und Client werden angelegt oder auf den Stand
# hier gebracht. Das Stratos-Client-Secret entsteht nur beim ersten Lauf; die
# Quelle ist danach das Secret im Cluster, die UAA wird jedes Mal darauf gesetzt.
set -euo pipefail
cd "$(dirname "$0")/.." && set -a && . versions.env && set +a
: "${CF_DIR:?via make uaa-descope}"

CTX="kind-${KIND_CLUSTER_NAME}"
K="kubectl --context ${CTX}"
NS="${STRATOS_NAMESPACE}"
CONF=uaa/descope.local.yaml
UAA=https://uaa.cf.127-0-0-1.nip.io
# Der Origin-Schluessel ist Teil der Redirect-URL, die in Descope fuer die App
# cf-uaa eingetragen ist (https://login.../login/callback/descope). Wer ihn
# aendert, muss die URL dort mitaendern.
ORIGIN=descope
CLIENT=stratos
# Stratos baut seine Rueckkehradresse aus der Adresse, unter der der Browser es
# sieht - hier der port-forward aus make stratos-ui. Das Sternchen deckt den
# angehaengten ?state=... ab.
STRATOS_REDIRECT="https://localhost:${STRATOS_LOCAL_PORT}/pp/v1/auth/sso_login_callback*"

[ -f "$CONF" ] || {
  echo "   FEHLT: $CONF"
  echo "   cp $CONF.example $CONF und die Werte aus der Descope-Konsole eintragen."
  exit 1; }

# Liest einen flachen Schluessel aus $CONF; alles nach dem ersten ": ".
conf() { sed -n "s/^$1:[[:space:]]*//p" "$CONF" | head -n1; }
DISCOVERY=$(conf discovery_url)
DESCOPE_ID=$(conf client_id)
DESCOPE_SECRET=$(conf client_secret)
ADMINS=$(conf stratos_admins)
for v in DISCOVERY DESCOPE_ID DESCOPE_SECRET; do
  case "${!v}" in ''|*'<'*) echo "   $CONF: Wert fuer ${v} fehlt oder ist noch der Platzhalter"; exit 1;; esac
done

# Die Zertifikate der UAA stammen von der CA des Upstreams. Gegen sie pruefen
# statt -k: ein Skript, das ein Client-Secret sendet, soll wissen, wohin.
CA="${CF_DIR}/temp/certs/ca.crt"
[ -f "$CA" ] || { echo "   FEHLT: $CA - laeuft CF? (make cf-up)"; exit 1; }
# shellcheck disable=SC1091
. "${CF_DIR}/temp/secrets.sh"

TOKEN=$(curl -sf --cacert "$CA" -u "admin:${UAA_ADMIN_SECRET}" \
  -d grant_type=client_credentials "$UAA/oauth/token" | jq -r .access_token)
[ -n "$TOKEN" ] && [ "$TOKEN" != null ] || { echo "   kein Admin-Token von der UAA"; exit 1; }

# Ein Aufruf gegen die UAA-API. Antwortet sie mit einem Fehler, steht dessen
# Text in der Ausgabe - ein stilles -f liesse nur einen Exit-Code zurueck.
uaa() {
  local method=$1 path=$2; shift 2
  local out code
  out=$(curl -s --cacert "$CA" -X "$method" -w '\n%{http_code}' \
    -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' \
    -H 'Accept: application/json' "$UAA$path" "$@")
  code=${out##*$'\n'}; out=${out%$'\n'*}
  case "$code" in
    2??) printf '%s' "$out" ;;
    *) echo "   UAA $method $path -> HTTP $code: $out" >&2; return 1 ;;
  esac
}

echo ">> UAA: Identitaetsanbieter ${ORIGIN}"
# rawConfig=true: config als Objekt statt als JSON-String im JSON.
IDP=$(jq -n --arg o "$ORIGIN" --arg d "$DISCOVERY" --arg id "$DESCOPE_ID" --arg s "$DESCOPE_SECRET" '{
  type: "oidc1.0", originKey: $o, name: "Descope", active: true,
  config: {
    discoveryUrl: $d,
    relyingPartyId: $id, relyingPartySecret: $s,
    responseType: "code",
    scopes: ["openid", "email", "profile"],
    # Der Benutzer entsteht in der UAA bei der ersten Anmeldung. Ohne das
    # muesste jeder Descope-Benutzer vorher von Hand in der UAA angelegt werden.
    addShadowUserOnLogin: true,
    # Der UAA-Benutzername ist die E-Mail aus Descope: lesbar in cf-Rollen
    # (cf set-space-role) und eindeutig im Descope-Projekt.
    attributeMappings: {user_name: "email", email: "email", given_name: "given_name", family_name: "family_name"},
    showLinkText: true, linkText: "Mit Descope anmelden"
  }}')
idp_id=$(uaa GET "/identity-providers" | jq -r --arg o "$ORIGIN" '.[] | select(.originKey==$o) | .id')
if [ -z "$idp_id" ]; then
  uaa POST "/identity-providers?rawConfig=true" -d "$IDP" >/dev/null
  echo "   angelegt"
else
  uaa PUT "/identity-providers/${idp_id}?rawConfig=true" -d "$IDP" >/dev/null
  echo "   aktualisiert"
fi

echo ">> UAA: Gruppe stratos.admin"
# Stratos macht zum Admin, wer diesen Scope im Token traegt
# (CONSOLE_ADMIN_SCOPE in stratos/stratos.yaml). Den Scope gibt es nur, wenn
# die Gruppe existiert.
gid=$(uaa GET "/Groups?filter=displayName+eq+%22stratos.admin%22" | jq -r '.resources[0].id // empty')
if [ -z "$gid" ]; then
  gid=$(uaa POST /Groups -d '{"displayName":"stratos.admin"}' | jq -r .id)
  echo "   angelegt"
else
  echo "   vorhanden"
fi

IFS=',' read -r -a admin_list <<<"$ADMINS"
for a in "${admin_list[@]}"; do
  a=$(echo "$a" | xargs); [ -n "$a" ] || continue
  uid=$(uaa GET "/Users?filter=userName+eq+%22${a}%22+and+origin+eq+%22${ORIGIN}%22" | jq -r '.resources[0].id // empty')
  if [ -z "$uid" ]; then
    echo "   ${a}: noch nie angemeldet - nach der ersten Anmeldung erneut make uaa-descope"
    continue
  fi
  if uaa GET "/Groups/${gid}/members/${uid}" >/dev/null 2>&1; then
    echo "   ${a}: schon Admin"
  else
    uaa POST "/Groups/${gid}/members" -d "$(jq -n --arg u "$uid" --arg o "$ORIGIN" '{origin:$o, type:"USER", value:$u}')" >/dev/null
    echo "   ${a}: Admin"
  fi
done

echo ">> Cluster: Secret stratos-uaa"
$K create namespace "${NS}" --dry-run=client -o yaml | $K apply -f - >/dev/null
if ! $K -n "${NS}" get secret stratos-uaa >/dev/null 2>&1; then
  $K -n "${NS}" create secret generic stratos-uaa \
    --from-literal=CONSOLE_CLIENT_SECRET="$(openssl rand -hex 32)" >/dev/null
  echo "   erzeugt"
else
  echo "   vorhanden"
fi
STRATOS_SECRET=$($K -n "${NS}" get secret stratos-uaa -o jsonpath='{.data.CONSOLE_CLIENT_SECRET}' | base64 -d)

echo ">> UAA: Client ${CLIENT}"
CLIENT_JSON=$(jq -n --arg c "$CLIENT" --arg r "$STRATOS_REDIRECT" --arg o "$ORIGIN" '{
  client_id: $c, name: "Stratos",
  authorized_grant_types: ["authorization_code", "refresh_token"],
  scope: ["openid", "stratos.admin", "cloud_controller.read", "cloud_controller.write", "cloud_controller.admin"],
  redirect_uri: [$r],
  # Keine Zustimmungsseite: Stratos ist Teil der Plattform, kein Drittanbieter.
  autoapprove: true,
  # Nur Descope, nicht das UAA-eigene Passwortformular: die Anmeldung an
  # Stratos soll genau ueber den Weg laufen, den diese Datei einrichtet.
  allowedproviders: [$o]
}')
if uaa GET "/oauth/clients/${CLIENT}" >/dev/null 2>&1; then
  uaa PUT "/oauth/clients/${CLIENT}" -d "$CLIENT_JSON" >/dev/null
  # Ein PUT auf den Client aendert das Secret nicht; der eigene Aufruf setzt es
  # auf den Wert im Cluster, damit beide nach jedem Lauf uebereinstimmen.
  uaa PUT "/oauth/clients/${CLIENT}/secret" -d "$(jq -n --arg s "$STRATOS_SECRET" '{secret:$s}')" >/dev/null
  echo "   aktualisiert"
else
  uaa POST /oauth/clients -d "$(jq --arg s "$STRATOS_SECRET" '. + {client_secret:$s}' <<<"$CLIENT_JSON")" >/dev/null
  echo "   angelegt"
fi

echo "   Stratos danach neu ausrollen: make stratos"
