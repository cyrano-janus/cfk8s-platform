#!/usr/bin/env bash
# Stratos ausrollen: Namespace, Schluessel, Zertifikat, Volume, Pod. Die
# Anmeldung laeuft ueber die UAA (make uaa-descope), nicht ueber einen lokalen
# Benutzer.
#
# Idempotent - ein zweiter Lauf erzeugt keine neuen Schluessel.
set -euo pipefail
cd "$(dirname "$0")/.." && set -a && . versions.env && set +a

CTX="kind-${KIND_CLUSTER_NAME}"
K="kubectl --context ${CTX}"
NS="${STRATOS_NAMESPACE}"

# Zuerst pruefen, nicht zuletzt: ein halber Rollout, der am fehlenden
# Client-Secret haengt, laesst einen Pod in CreateContainerConfigError zurueck.
# Das Secret legt make uaa-descope an, zusammen mit dem Client in der UAA.
$K -n "${NS}" get secret stratos-uaa >/dev/null 2>&1 || {
  echo "   FEHLT: Secret stratos-uaa - zuerst make uaa-descope"; exit 1; }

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

# Der lokale Admin von frueher (AUTH_ENDPOINT_TYPE=local) wird nicht mehr
# gelesen; ein liegengebliebenes Passwort-Secret soll nicht den Eindruck
# erwecken, es gelte noch.
$K -n "${NS}" delete secret stratos-admin --ignore-not-found >/dev/null

# Nur diese beiden Variablen ersetzen: ein nacktes envsubst nimmt jedes $ im
# Manifest mit, auch solche, die keine Variablen sein sollen.
envsubst '${STRATOS_IMAGE} ${STRATOS_LOCAL_PORT}' < stratos/stratos.yaml | $K apply -f - >/dev/null

$K -n "${NS}" wait --for=condition=Ready certificate/stratos-tls --timeout=2m >/dev/null
# Ein geaendertes Client-Secret oder Zertifikat aendert das Pod-Template nicht;
# der Pod liest beides nur beim Start. Ohne Neustart liefe er mit dem alten.
$K -n "${NS}" rollout restart deployment/stratos >/dev/null
$K -n "${NS}" rollout status deployment/stratos --timeout=3m
echo "   Oberflaeche: make stratos-ui"
