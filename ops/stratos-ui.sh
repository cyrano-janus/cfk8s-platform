#!/usr/bin/env bash
# Stratos im Browser: port-forward auf localhost, davor die Angaben, die man
# beim ersten Registrieren der Endpunkte braucht.
set -euo pipefail
cd "$(dirname "$0")/.." && set -a && . versions.env && set +a

CTX="kind-${KIND_CLUSTER_NAME}"
K="kubectl --context ${CTX}"
NS="${STRATOS_NAMESPACE}"

$K -n "${NS}" get deploy stratos >/dev/null 2>&1 || {
  echo "   Stratos ist nicht ausgerollt - zuerst make stratos"; exit 1; }

cat <<INFO
Stratos: https://localhost:${STRATOS_LOCAL_PORT}   (Benutzer admin, Passwort aus stratos/admin.local.yaml)

Endpunkte einmalig registrieren (bleiben auf dem Volume):

  Cloud Foundry
    URL:  https://api.cf.127-0-0-1.nip.io
          Dieselbe Adresse wie vom Rechner aus: CoreDNS im Cluster lenkt
          *.127-0-0-1.nip.io auf das Istio-Gateway um.
    "Skip SSL validation" NICHT ankreuzen - Stratos' CAPI-Client ignoriert
    es und prueft nur gegen eine CA am Endpunkt. Die CF-Zertifikate stammen
    aus dem Upstream, nicht von der Plattform-CA (vgl. FINDINGS #31); nach
    dem Registrieren traegt make stratos-cf-ca deren CA nach, ohne
    Einfuegen im Browser.
    Verbinden mit dem CF-Admin (dieselben Daten wie bei make cf-login).

  Kubernetes (Cluster ${KIND_CLUSTER_NAME})
    URL:  https://kubernetes.default.svc
    "Skip SSL validation" ankreuzen, Verbinden mit "Service Account Token":
INFO
# Das Token gehoert dem ServiceAccount stratos-viewer (nur ClusterRole view).
# Es wird hier ausgegeben, nicht in eine Datei geschrieben.
printf '    %s\n\n' "$($K -n "${NS}" get secret stratos-viewer-token -o jsonpath='{.data.token}' | base64 -d)"

echo "port-forward laeuft, Abbruch mit Strg-C"
exec $K -n "${NS}" port-forward svc/stratos "${STRATOS_LOCAL_PORT}:443"
