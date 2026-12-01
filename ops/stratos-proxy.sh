#!/usr/bin/env bash
# Stratos von aussen: oauth2-proxy (Descope) und die Route am Istio-Gateway,
# dazu die nginx-Konfiguration fuer den Wirt.
#
# Idempotent - das Cookie-Secret entsteht nur beim ersten Lauf; ein neues bei
# jedem Lauf meldete alle Benutzer ab.
set -euo pipefail
cd "$(dirname "$0")/.." && set -a && . versions.env && set +a
: "${CF_STATE_DIR:?via make stratos-proxy}"

CTX="kind-${KIND_CLUSTER_NAME}"
K="kubectl --context ${CTX}"
NS="${STRATOS_NAMESPACE}"
CONF=stratos/proxy.local.yaml

[ -f "$CONF" ] || {
  echo "   FEHLT: $CONF"
  echo "   cp $CONF.example $CONF und die Werte eintragen."
  exit 1; }

# Liest einen flachen Schluessel aus $CONF; alles nach dem ersten ": ".
conf() { sed -n "s/^$1:[[:space:]]*//p" "$CONF" | head -n1; }
STRATOS_PUBLIC_HOST=$(conf public_host)
OIDC_ISSUER=$(conf oidc_issuer)
CLIENT_ID=$(conf client_id)
CLIENT_SECRET=$(conf client_secret)
for v in STRATOS_PUBLIC_HOST OIDC_ISSUER CLIENT_ID CLIENT_SECRET; do
  case "${!v}" in ''|*'<'*|*example.org) echo "   $CONF: Wert fuer ${v} fehlt oder ist noch der Platzhalter"; exit 1;; esac
done
export STRATOS_PUBLIC_HOST OIDC_ISSUER

# Stratos zuerst: es liest den oeffentlichen Namen fuer ALLOWED_ORIGINS aus
# derselben Datei, und der Proxy braucht dessen Zertifikat (ca.crt).
ops/stratos.sh

echo ">> oauth2-proxy ${OAUTH2_PROXY_VERSION} vor Stratos"
cookie=$($K -n "${NS}" get secret stratos-proxy -o jsonpath='{.data.OAUTH2_PROXY_COOKIE_SECRET}' 2>/dev/null | base64 -d || true)
# 32 Zeichen = 32 Byte: oauth2-proxy nimmt fuer AES nur 16, 24 oder 32.
[ -n "$cookie" ] || { cookie=$(openssl rand -hex 16); echo "   Cookie-Secret erzeugt"; }
# Client-ID und -Secret bei jedem Lauf aus der Datei: wer sie in Descope
# rotiert, traegt sie dort ein und ruft das Target erneut auf.
$K -n "${NS}" create secret generic stratos-proxy \
  --from-literal=OAUTH2_PROXY_CLIENT_ID="$CLIENT_ID" \
  --from-literal=OAUTH2_PROXY_CLIENT_SECRET="$CLIENT_SECRET" \
  --from-literal=OAUTH2_PROXY_COOKIE_SECRET="$cookie" \
  --dry-run=client -o yaml | $K apply -f - >/dev/null

# Nur diese Variablen ersetzen: ein nacktes envsubst naehme jedes $ mit.
envsubst '${OAUTH2_PROXY_IMAGE} ${STRATOS_GATEWAY_HOST} ${STRATOS_PUBLIC_HOST} ${OIDC_ISSUER}' \
  < stratos/proxy.yaml | $K apply -f - >/dev/null
# Ein geaendertes Secret aendert das Pod-Template nicht; ohne Neustart liefe
# der Proxy mit den alten Werten.
$K -n "${NS}" rollout restart deployment/oauth2-proxy >/dev/null
$K -n "${NS}" rollout status deployment/oauth2-proxy --timeout=2m

# Die Route muss vom Gateway angenommen sein, sonst landet der Name bei der
# Wildcard-Route des gorouters und Stratos bleibt unerreichbar.
$K -n "${NS}" wait httproute/stratos --timeout=1m \
  --for=jsonpath='{.status.parents[0].conditions[?(@.type=="Accepted")].status}'=True >/dev/null
echo "   Route ${STRATOS_GATEWAY_HOST} angenommen"

out="${CF_STATE_DIR}/nginx-stratos.conf"
envsubst '${STRATOS_PUBLIC_HOST} ${STRATOS_GATEWAY_HOST}' < host/nginx-stratos.conf.template > "$out"
echo "   nginx-Konfiguration: $out"
echo "   Installation auf dem Wirt (root): README, Abschnitt \"Von aussen\""
