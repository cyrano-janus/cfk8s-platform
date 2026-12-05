#!/usr/bin/env bash
# cf-networking und policy-agent des Upstreams gezielt nachinstallieren.
#
# WARUM: cf-up faehrt den Upstream mit INSTALL_OPTIONAL_COMPONENTS=false, und
# der Upstream fuehrt beide als optional. Ohne sie legt `make security-groups`
# eine ASG im Cloud Controller an, die niemand in eine Calico-NetworkPolicy
# uebersetzt: CF meldet die Gruppe als gebunden, die App erreicht ihren Dienst
# trotzdem nicht (Issue #1, FINDINGS #32). Wir aktivieren genau diese zwei
# Releases statt aller optionalen Komponenten, weil tcp-routing, loggregator
# und nfs-volume fuer den Protokollvertrag nichts beitragen und den
# Loopback-Aufbau nur schwerer machen.
#
# Idempotent: ein zweiter sync erzeugt nur eine neue Helm-Revision mit
# identischem Manifest; kein Pod startet neu, CoreDNS wird nicht erneut
# gepatcht (gemessen 2026-12-05, FINDINGS #38). Wird von
# ops/cf-up.sh aufgerufen und ist als `make cf-networking` einzeln aufrufbar,
# damit ein bestehender Cluster ohne Neuaufbau nachgezogen werden kann.
set -euo pipefail
umask 077
: "${CF_LINK:?via make cf-networking}" "${CF_STATE_DIR:?}" "${KIND_CLUSTER_NAME:?}" "${CNI:?}" "${CF_SYSTEM_NAMESPACE:?}"
die() { printf 'cf-networking: %s\n' "$*" >&2; exit 1; }

for tool in kubectl helm helmfile; do
  command -v "$tool" >/dev/null || die "Tool fehlt: $tool"
done

repo=$(cd -- "$(dirname -- "$0")/.." && pwd)
CF_STATE_DIR=$(realpath -m -- "$CF_STATE_DIR")
# Dieselbe isolierte Kubeconfig wie cf-up: der postsync-Hook des policy-agent
# ruft kubectl OHNE --context auf und traefe sonst den current-context des
# Benutzers, womoeglich den Cluster observability (CLAUDE.md, Regel 1).
export KUBECONFIG="$CF_STATE_DIR/kubeconfig"
[[ -f "$KUBECONFIG" && ! -L "$KUBECONFIG" ]] || die "isolierte Kubeconfig fehlt: $KUBECONFIG"
ctx="kind-$KIND_CLUSTER_NAME"
[[ $(kubectl config current-context) == "$ctx" ]] || die "isolierte Kubeconfig zeigt nicht auf $ctx"
k=(kubectl --context "$ctx")
hf=(helmfile --kubeconfig "$KUBECONFIG" --kube-context "$ctx")

# Dieselbe Umgebung wie beim Aufbau, sonst rendert der Upstream andere Werte
# (Domain, CNI) als die, mit denen der Cluster steht.
export HELM_PLUGINS="$repo/cf/helm-plugins" CLUSTER_DOMAIN=127-0-0-1.nip.io
export LOCAL_DEPLOYMENT=true DISABLE_CACHE=true CNI

cd "$CF_LINK"
[[ -f temp/secrets.sh ]] || die 'temp/secrets.sh fehlt: der Upstream-Checkout ist nicht der des Clusters'
# Das Passwort der Datenbank network_policy muss das sein, mit dem postgresql
# beim Aufbau angelegt wurde; es steht nur hier.
set +u
source temp/secrets.sh
set -u

# Zwei Selektoren sind ein ODER. Nur die zwei Releases werden angefasst; alle
# anderen bleiben, wie cf-up sie hinterlassen hat. Der postsync-Hook des
# policy-agent leitet apps.internal in CoreDNS an bosh-dns weiter - das ist
# Verhalten des Upstreams und gehoert zu dieser Komponente.
INSTALL_OPTIONAL_COMPONENTS=true "${hf[@]}" \
  --selector name=cf-networking --selector name=policy-agent \
  sync --post-renderer cf-loopback

for d in policy-server service-discovery-controller bosh-dns policy-agent; do
  "${k[@]}" -n "$CF_SYSTEM_NAMESPACE" rollout status "deployment/$d" --timeout=300s
done
printf 'cf-networking und policy-agent laufen. ASGs werden jetzt in Calico-Policies uebersetzt.\n'
