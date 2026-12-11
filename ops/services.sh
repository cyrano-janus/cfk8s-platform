#!/usr/bin/env bash
# Alle Backing-Service-Operatoren aus services/*/service.env installieren.
# Aufruf ueber `make services`.
#
# Zwei Wege, je nachdem, was der Operator ausliefert:
#   URL=...    ein Release-Manifest -> kubectl apply --server-side
#   CHART=...  nur ein Helm-Chart    -> helm upgrade --install mit --repo
# --repo statt `helm repo add`: die Helm-Konfiguration des Nutzers bleibt
# unberuehrt, Repo und Version stehen im Aufruf.
#
# Idempotent: apply und upgrade --install legen beim zweiten Lauf nichts
# doppelt an.
set -euo pipefail
cd "$(dirname "$0")/.." && set -a && . versions.env && set +a

CTX="kind-${KIND_CLUSTER_NAME}"
K="kubectl --context ${CTX}"
H="helm --kube-context ${CTX}"

for f in services/*/service.env; do
  [ -f "$f" ] || continue
  (
    unset URL CHART REPO RELEASE CRD_GROUP CRD_RESOURCES
    set -a; . "$f"; set +a
    echo ">> ${NAME} ${VERSION}"
    if [ -n "${CHART:-}" ]; then
      # Ein leerer VERSION liesse helm die neueste waehlen - dann aenderte
      # sich die Plattform unter uns.
      [ -n "${VERSION:-}" ] || { echo "   ${f}: VERSION leer - in versions.env pinnen" >&2; exit 1; }
      $H upgrade --install "${RELEASE}" "${CHART}" --repo "${REPO}" --version "${VERSION}" \
        --namespace "${WAIT_NS}" --create-namespace --wait --timeout 5m >/dev/null
    else
      $K apply --server-side -f "${URL}" >/dev/null
    fi
    $K -n "${WAIT_NS}" rollout status "deploy/${WAIT_DEPLOY}" --timeout=5m
    # Ein laufender Operator heisst noch nicht, dass sein CRD angenommen ist.
    # Der Broker legt die Instanz-CRs spaeter an; fehlt das CRD dann noch,
    # scheitert erst das Provision beim Anwender. CRD_GROUP und CRD_RESOURCES
    # stehen ohnehin in jeder service.env - hier werden sie geprueft.
    if [ -n "${CRD_GROUP:-}" ] && [ -n "${CRD_RESOURCES:-}" ]; then
      for r in ${CRD_RESOURCES}; do
        $K wait --for=condition=Established "crd/${r}.${CRD_GROUP}" --timeout=2m >/dev/null
        echo "   crd/${r}.${CRD_GROUP} etabliert"
      done
    else
      echo "   ${f}: CRD_GROUP/CRD_RESOURCES fehlen - CRD nicht geprueft" >&2
      exit 1
    fi
  )
done
