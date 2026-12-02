#!/usr/bin/env bash
# Registriert den Cluster cfk8s als Kubernetes-Endpunkt in Stratos und
# verbindet ihn mit dem Token des ServiceAccounts stratos-viewer.
#
# Ueber die API statt ueber die Oberflaeche: das Token ist ein JWT von rund
# tausend Zeichen, das im Browser hier weder eingefuegt noch abgetippt werden
# kann.
#
# Nur Lesen: stratos-viewer hat "view" und stratos-cluster-reader
# (stratos/stratos.yaml) - lesen auch Secrets, aendern geht nicht.
#
# Idempotent: ein vorhandener Endpunkt wird nicht doppelt registriert; das
# Verbinden ersetzt das gespeicherte Token durch dasselbe.
set -euo pipefail
cd "$(dirname "$0")/.." && set -a && . versions.env && set +a

CTX="kind-${KIND_CLUSTER_NAME}"
K="kubectl --context ${CTX}"
NS="${STRATOS_NAMESPACE}"
. ops/stratos-api.sh

# Die Adresse, unter der Stratos den API-Server aus dem Pod erreicht - nicht
# die des Rechners (127.0.0.1:<port> waere im Pod der Pod selbst).
K8S_URL="https://kubernetes.default.svc"
K8S_NAME="${KIND_CLUSTER_NAME}"

# Die CA des Clusters liegt in jedem Namespace als ConfigMap. Mit ihr statt
# "Skip SSL" prueft die Registrierung das Zertifikat wirklich.
$K -n "$NS" get configmap kube-root-ca.crt -o jsonpath='{.data.ca\.crt}' > "$TMP/k8s-ca.crt"
# Das langlebige Token aus stratos/stratos.yaml; ein projiziertes liefe nach
# einer Stunde ab und der Endpunkt waere still getrennt.
$K -n "$NS" get secret stratos-viewer-token -o jsonpath='{.data.token}' | base64 -d > "$TMP/k8s-token"
chmod 600 "$TMP/k8s-token"
[ -s "$TMP/k8s-token" ] || { echo "   FEHLT: Token stratos-viewer-token - zuerst make stratos"; exit 1; }

stratos_api_login

stratos_curl "$BASE/api/v1/endpoints" > "$TMP/endpoints.json"
GUID=$(jq -r '[.[] | select(.cnsi_type=="k8s" and .api_endpoint.Host=="kubernetes.default.svc")][0].guid // empty' "$TMP/endpoints.json")
if [ -z "$GUID" ]; then
  stratos_curl -X POST "$BASE/api/v1/endpoints" \
    -H "X-Xsrf-Token: ${XSRF}" \
    --data-urlencode "endpoint_type=k8s" \
    --data-urlencode "cnsi_name=${K8S_NAME}" \
    --data-urlencode "api_endpoint=${K8S_URL}" \
    --data-urlencode "skip_ssl_validation=false" \
    --data-urlencode "ca_cert@$TMP/k8s-ca.crt" > "$TMP/register.json"
  GUID=$(jq -r '.guid // empty' "$TMP/register.json")
  [ -n "$GUID" ] || { echo "   Registrierung ohne GUID:"; cat "$TMP/register.json"; exit 1; }
  echo "   Kubernetes-Endpunkt ${K8S_NAME} registriert (${GUID})"
else
  echo "   Kubernetes-Endpunkt vorhanden (${GUID})"
fi

# connect_type k8s-token: Stratos' Kubernetes-Plugin (auth/token.go) liest
# das Token aus dem Formularfeld "token". Stratos prueft die Verbindung
# danach selbst mit GET api/v1/pods und verwirft das Token bei Fehler.
stratos_curl -o /dev/null -X POST "$BASE/api/v1/tokens" \
  -H "X-Xsrf-Token: ${XSRF}" \
  --data-urlencode "cnsi_guid=${GUID}" \
  --data-urlencode "connect_type=k8s-token" \
  --data-urlencode "token@$TMP/k8s-token"
echo "   Kubernetes-Endpunkt verbunden (ServiceAccount stratos-viewer, nur Lesen)"
