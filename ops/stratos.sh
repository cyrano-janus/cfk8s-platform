#!/usr/bin/env bash
# Stratos ausrollen: Namespace, Schluessel, Admin, Zertifikat, Volume, Pod.
#
# Idempotent - ein zweiter Lauf erzeugt keine neuen Schluessel und setzt den
# Admin nicht zurueck.
set -euo pipefail
cd "$(dirname "$0")/.." && set -a && . versions.env && set +a

CTX="kind-${KIND_CLUSTER_NAME}"
K="kubectl --context ${CTX}"
NS="${STRATOS_NAMESPACE}"

# Zuerst pruefen, nicht zuletzt: ein halber Rollout, der am fehlenden
# Passwort haengt, laesst einen Pod in CreateContainerConfigError zurueck.
if [ ! -f stratos/admin.local.yaml ]; then
  echo "   FEHLT: stratos/admin.local.yaml"
  echo "   cp stratos/admin.local.yaml.example stratos/admin.local.yaml"
  echo "   und ein Passwort setzen."
  exit 1
fi

# Das Zertifikat kommt von der Plattform-CA; ohne `make pki` bliebe es
# unausgestellt und der Pod ohne Volume haengen.
$K get clusterissuer osb-ca-issuer >/dev/null 2>&1 || {
  echo "   FEHLT: ClusterIssuer osb-ca-issuer - zuerst make deps pki"; exit 1; }

echo ">> Stratos ${STRATOS_VERSION} in ${NS}"
$K create namespace "${NS}" --dry-run=client -o yaml | $K apply -f - >/dev/null

# Die Schluessel nur beim ersten Mal erzeugen. ENCRYPTION_KEY verschluesselt
# die gespeicherten Tokens der Endpunkte in der Datenbank auf dem Volume; ein
# neuer Schluessel bei jedem Lauf machte sie unlesbar.
if ! $K -n "${NS}" get secret stratos-keys >/dev/null 2>&1; then
  $K -n "${NS}" create secret generic stratos-keys \
    --from-literal=ENCRYPTION_KEY="$(openssl rand -hex 32)" \
    --from-literal=SESSION_STORE_SECRET="$(openssl rand -hex 32)" >/dev/null
  echo "   Schluessel erzeugt"
else
  echo "   Schluessel vorhanden"
fi

$K apply -f stratos/admin.local.yaml >/dev/null

# Der Browser kommt ueber den port-forward (localhost) und, wenn make
# stratos-proxy eingerichtet ist, ueber den oeffentlichen Namen. Beide muessen
# in ALLOWED_ORIGINS stehen, sonst lehnt Stratos die Websockets ab.
STRATOS_ALLOWED_ORIGINS="https://localhost:${STRATOS_LOCAL_PORT}"
if [ -f stratos/proxy.local.yaml ]; then
  public=$(sed -n 's/^public_host:[[:space:]]*//p' stratos/proxy.local.yaml | head -n1)
  if [ -n "$public" ]; then STRATOS_ALLOWED_ORIGINS="${STRATOS_ALLOWED_ORIGINS},https://${public}"; fi
fi
export STRATOS_ALLOWED_ORIGINS

# Die CA des Upstreams fuer die automatische CF-Registrierung. Bei jedem Lauf
# neu kopiert: ein Neuaufbau von CF erzeugt eine neue, und eine alte Kopie
# liesse jeden Zugriff auf CF mit x509 scheitern.
CF_CA="${CF_DIR:-}/temp/certs/ca.crt"
if [ -n "${CF_DIR:-}" ] && [ -f "$CF_CA" ]; then
  $K -n "${NS}" create secret generic stratos-cf-ca --from-file=ca.crt="$CF_CA" \
    --dry-run=client -o yaml | $K apply -f - >/dev/null
  echo "   CA des Upstreams fuer CF hinterlegt"
else
  echo "   WARNUNG: keine CF-CA gefunden (CF_DIR=${CF_DIR:-leer}) - CF wird nicht automatisch registriert"
fi

# Nur diese Variablen ersetzen: ein nacktes envsubst nimmt jedes $ im
# Manifest mit, auch solche, die keine Variablen sein sollen.
envsubst '${STRATOS_IMAGE} ${STRATOS_LOCAL_PORT} ${STRATOS_ALLOWED_ORIGINS}' < stratos/stratos.yaml | $K apply -f - >/dev/null

$K -n "${NS}" wait --for=condition=Ready certificate/stratos-tls --timeout=2m >/dev/null
# Ein geaendertes Admin-Secret oder Zertifikat aendert das Pod-Template nicht;
# der Pod liest beides nur beim Start. Ohne Neustart liefe er mit dem alten.
$K -n "${NS}" rollout restart deployment/stratos >/dev/null
$K -n "${NS}" rollout status deployment/stratos --timeout=3m
echo "   Oberflaeche: make stratos-ui"
