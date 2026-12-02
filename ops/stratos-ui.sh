#!/usr/bin/env bash
# Stratos im Browser: port-forward auf localhost.
#
# Die Endpunkte richtet niemand mehr in der Oberflaeche ein - make stratos-cf
# und make stratos-k8s tun das ueber die API. Von Hand registriert fehlte dem
# CF-Endpunkt die CA (Stratos' CAPI-Client ignoriert "Skip SSL validation"),
# und das Token des Clusters laesst sich hier im Browser nicht einfuegen.
set -euo pipefail
cd "$(dirname "$0")/.." && set -a && . versions.env && set +a

CTX="kind-${KIND_CLUSTER_NAME}"
K="kubectl --context ${CTX}"
NS="${STRATOS_NAMESPACE}"

$K -n "${NS}" get deploy stratos >/dev/null 2>&1 || {
  echo "   Stratos ist nicht ausgerollt - zuerst make stratos"; exit 1; }

cat <<INFO
Stratos: https://localhost:${STRATOS_LOCAL_PORT}   (Benutzer admin, Passwort aus stratos/admin.local.yaml)
Endpunkte fehlen? make stratos-cf stratos-k8s

port-forward laeuft, Abbruch mit Strg-C
INFO
exec $K -n "${NS}" port-forward svc/stratos "${STRATOS_LOCAL_PORT}:443"
