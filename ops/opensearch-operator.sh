#!/usr/bin/env bash
# OpenSearch-Operator fuer den isolierten Piloten installieren - Opt-in.
#
# Nicht Teil von `make services`: der Operator ist ein Kandidat, und was der
# Broker damit anbieten koennte, ist nicht belegt
# (osb-broker-go/docs/de/opensearch-pilot.md). Dieses Skript installiert NUR
# den Operator. Es legt keine Instanz an, registriert nichts bei Cloud Foundry
# und rotiert nichts.
#
# Reihenfolge: erst alles pruefen, was ohne Cluster geht, dann die
# Vorbedingungen im Cluster, dann genau ein helm-Aufruf. Ein Abbruch vor helm
# hinterlaesst nichts.
set -euo pipefail
cd "$(dirname "$0")/.."

# Der Pilot nutzt einen separaten kind-Cluster
KIND_CLUSTER_NAME="osb-opensearch-pilot"
KUBECONFIG="/tmp/osb-opensearch-pilot.kubeconfig"
CTX="kind-${KIND_CLUSTER_NAME}"
K="kubectl --kubeconfig ${KUBECONFIG} --context ${CTX}"
H="helm --kubeconfig ${KUBECONFIG} --kube-context ${CTX}"

export PATH="/home/nelly/.local/state/cfk8s-platform/bin:$PATH"
export PATH="/home/nelly/workspace/cfk8s-platform/cf/kind-deployment/bin:$PATH"

# 1. Ausdrueckliche Zustimmung. Genau "1": ein Tippfehler oder ein
#    vererbtes "true" soll nicht reichen.
if [ "${OPENSEARCH_PILOT:-}" != "1" ]; then
  echo "   OpenSearch ist opt-in und ein Pilot. Bewusst einschalten mit:" >&2
  echo "     OPENSEARCH_PILOT=1 make opensearch-operator" >&2
  exit 1
fi

# 2. Gepinnt, exakt. Ein leerer Wert liesse helm die neueste Version waehlen,
#    ein Bereich ebenso - dann aenderte sich der Pilot unter uns.
set -a; . services/opensearch/operator.env; set +a
if ! [[ "${OPENSEARCH_OPERATOR_VERSION:-}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  echo "   OPENSEARCH_OPERATOR_VERSION muss exakt gepinnt sein (x.y.z)," >&2
  echo "   ist: '${OPENSEARCH_OPERATOR_VERSION:-}' - Stelle: services/opensearch/operator.env" >&2
  exit 1
fi
if ! [[ "${OPENSEARCH_OPERATOR_REPO:-}" =~ ^https:// ]]; then
  echo "   OPENSEARCH_OPERATOR_REPO muss eine https-Adresse sein - Stelle: services/opensearch/operator.env" >&2
  exit 1
fi

for tool in kubectl helm; do
  command -v "$tool" >/dev/null || { echo "   FEHLT: $tool" >&2; exit 1; }
done

CTX="kind-${KIND_CLUSTER_NAME}"
K="kubectl --kubeconfig ${KUBECONFIG} --context ${CTX}"
H="helm --kubeconfig ${KUBECONFIG} --kube-context ${CTX}"

# 3. Vorbedingungen im Cluster, nur lesend.
echo ">> Vorbedingungen: cert-manager"
# Warten auf cert-manager CRDs (einzeln, da kubectl wait keine mehreren Resources akzeptiert)
for crd in ${PREREQ_CRDS}; do
  $K wait --for=condition=Established "crd/${crd}" --timeout=60s >/dev/null || {
    echo "   cert-manager-CRDs fehlen oder sind nicht etabliert - zuerst make deps" >&2; exit 1; }
done
$K -n "${PREREQ_NS}" rollout status "deploy/${PREREQ_DEPLOY}" --timeout=2m >/dev/null || {
  echo "   ${PREREQ_DEPLOY} ist nicht bereit - zuerst make deps" >&2; exit 1; }

# 4. Genau ein helm-Aufruf. --repo statt `helm repo add`: die Helm-Konfiguration
#    des Nutzers bleibt unberuehrt, und Repo und Version stehen im Aufruf.
echo ">> ${NAME}: Chart ${CHART} ${OPENSEARCH_OPERATOR_CHART_VERSION} in ${NAMESPACE}"
$H upgrade --install "${RELEASE}" "${CHART}" \
  --repo "${OPENSEARCH_OPERATOR_REPO}" \
  --version "${OPENSEARCH_OPERATOR_CHART_VERSION}" \
  --namespace "${NAMESPACE}" --create-namespace \
  --wait --timeout 5m >/dev/null

# 5. Das Kandidaten-CRD. Fehlt es, war der Hinweis falsch - das ist ein Befund,
#    kein Fehler, den man wegwartet.
if ! $K wait --for=condition=Established "crd/${CANDIDATE_CRD}" --timeout=2m >/dev/null; then
  echo "   ${CANDIDATE_CRD}: nicht bestaetigt - das Chart legt dieses CRD nicht" >&2
  echo "   (oder nicht unter diesem Namen) an. Befund festhalten, Kandidat anpassen." >&2
  exit 1
fi

echo "   Operator installiert, ${CANDIDATE_CRD} etabliert."
echo "   NICHT belegt: Readiness eines OpenSearchCluster, das Admin-Secret,"
echo "   Service/Port, TLS-CA/SAN und der Weg aus Cloud Foundry."
echo "   Der Broker bietet OpenSearch weiterhin nicht an."
