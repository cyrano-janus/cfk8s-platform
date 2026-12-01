#!/usr/bin/env bash
# Stratos entfernen, samt Volume: Admin, registrierte Endpunkte und Schluessel
# sind danach weg. Deshalb nur nach Bestaetigung.
set -euo pipefail
cd "$(dirname "$0")/.." && set -a && . versions.env && set +a

CTX="kind-${KIND_CLUSTER_NAME}"
K="kubectl --context ${CTX}"
NS="${STRATOS_NAMESPACE}"

[ -t 0 ] || { echo 'make stratos-down braucht eine interaktive Bestaetigung.' >&2; exit 1; }
printf 'Namespace %s samt Datenbank loeschen? Namen zur Bestaetigung eingeben: ' "${NS}"
read -r answer
[ "${answer}" = "${NS}" ] || { echo "   abgebrochen"; exit 1; }

# Die ClusterRoleBinding liegt ausserhalb des Namespace und ginge sonst nicht mit.
$K delete clusterrolebinding stratos-viewer --ignore-not-found >/dev/null
$K delete namespace "${NS}" --ignore-not-found --wait=true
echo "   Stratos entfernt"
