#!/usr/bin/env bash
# Local deployment only. Do not execute the upstream make up/create-kind targets.
set -euo pipefail
umask 077
: "${CF_DIR:?via make cf-up}" "${CF_LINK:?}" "${CF_STATE_DIR:?}" "${CF_KIND_COMMIT:?}" "${KIND_CLUSTER_NAME:?}"
: "${CF_NODE_IMAGE:?}" "${CF_KUBERNETES_VERSION:?}" "${CF_API:?}" "${CNI:?}"
die() { printf 'cf-up: %s\n' "$*" >&2; exit 1; }

# Refuse before cloning, writing config, or talking to the Kubernetes API.
[[ ${KIND_EXPERIMENTAL_PROVIDER:-docker} == docker ]] || die 'nur Docker-Provider erlaubt'
existing=$(kind get clusters) || die 'kind get clusters fehlgeschlagen'
if grep -qxF -- "$KIND_CLUSTER_NAME" <<<"$existing"; then
  die "Cluster $KIND_CLUSTER_NAME existiert bereits; unverändert. Nutze make start bzw. make verify."
fi

for tool in docker kubectl helm helmfile curl git cf jq yq crane openssl; do
  command -v "$tool" >/dev/null || die "Tool fehlt: $tool"
done
[[ "$CNI" == calico ]] || die 'dieser Loopback-Deploy ist für Calico eingerichtet'
[[ "$CF_API" == https://api.cf.127-0-0-1.nip.io ]] || die 'erwartet die lokale CF-API'
[[ "$CF_LINK" == /* && "$CF_LINK" != *[[:space:]]* ]] || die 'Upstream-Link muss absolut und leerzeichenfrei sein'
docker_host=${DOCKER_HOST:-$(docker context inspect --format '{{.Endpoints.docker.Host}}' "$(docker context show)")}
[[ "$docker_host" == unix:///* ]] || die 'erwartet einen lokalen Docker-Unix-Socket'
[[ $(kind version | awk 'NR==1 {print $2}') == "$CF_KIND_VERSION" ]] || die "kind $CF_KIND_VERSION benötigt"
[[ $(kubectl version --client -o json | jq -r '.clientVersion.gitVersion') == "$CF_KUBERNETES_VERSION" ]] || die "kubectl $CF_KUBERNETES_VERSION benötigt"
[[ $(helm version --short) == "$CF_HELM_VERSION"+* ]] || die "Helm $CF_HELM_VERSION benötigt"
[[ $(helmfile version --output short) == "${CF_HELMFILE_VERSION#v}" ]] || die "Helmfile $CF_HELMFILE_VERSION benötigt"
[[ $(yq --version) == *"version $YQ_VERSION" ]] || die "yq $YQ_VERSION benötigt"
[[ $(crane version) == "${CF_CRANE_VERSION#v}" ]] || die "crane $CF_CRANE_VERSION benötigt"
[[ $(cf version) == "cf version $CF_CLI_VERSION"+* ]] || die "CF CLI $CF_CLI_VERSION benötigt"
docker image inspect "$CF_NODE_IMAGE" >/dev/null || die 'Node-Image fehlt: make cf-node-image'
inotify=$(</proc/sys/fs/inotify/max_user_instances)
(( inotify >= 512 )) || die "fs.inotify.max_user_instances=$inotify; mindestens 512 für UAA benötigt"
[[ $(getent ahostsv4 api.cf.127-0-0-1.nip.io | awk '{print $1}' | sort -u) == 127.0.0.1 ]] || die 'CF-Hostname löst nicht ausschließlich auf Loopback auf'

repo=$PWD
CF_STATE_DIR=$(realpath -m -- "$CF_STATE_DIR")
export KUBECONFIG="$CF_STATE_DIR/kubeconfig" CF_HOME="$CF_STATE_DIR"
export HELM_PLUGINS="$repo/cf/helm-plugins" CLUSTER_DOMAIN=127-0-0-1.nip.io
export LOCAL_DEPLOYMENT=true DISABLE_CACHE=true INSTALL_OPTIONAL_COMPONENTS=false
# Eigene Helmfile-Werte (Standard-Stack cflinuxfs5), absolut: das Skript wechselt
# vor helmfile nach $CF_LINK. Der Upstream mischt die Datei zuletzt und tief.
export ADDITIONAL_VALUES_FILES="$repo/cf/upstream-values.yaml"
[[ -f "$ADDITIONAL_VALUES_FILES" ]] || die 'cf/upstream-values.yaml fehlt'
ctx="kind-$KIND_CLUSTER_NAME"
k=(kubectl --context "$ctx")
hf=(helmfile --kubeconfig "$KUBECONFIG" --kube-context "$ctx")
[[ ! -L "$KUBECONFIG" ]] || die 'isolierte Kubeconfig darf kein Symlink sein'
if [[ -e "$KUBECONFIG" ]]; then
  contexts=$(kubectl config get-contexts -o name) || die 'isolierte Kubeconfig nicht lesbar'
  [[ -z "$contexts" ]] || die 'isolierte Kubeconfig enthält bereits Kontexte'
fi
mkdir -p -m 700 -- "$CF_STATE_DIR"
[[ -O "$CF_STATE_DIR" && $(stat -c %a "$CF_STATE_DIR") == 700 ]] || die 'CF_STATE_DIR muss ein eigener privater Ordner (700) sein'
make --no-print-directory cf-link
[[ $(git -C "$CF_LINK" rev-parse HEAD) == "$CF_KIND_COMMIT" ]] || die 'Upstream-Pin stimmt nicht'
kind_yaml="$CF_STATE_DIR/kind-loopback.yaml"
[[ ! -L "$kind_yaml" ]] || die 'generierte kind-Konfiguration darf kein Symlink sein'
bash "$repo/ops/cf-render.sh" kind "$CF_LINK/kind.yaml" > "$kind_yaml"

cd "$CF_LINK"
make --no-print-directory init
openssl verify -CAfile temp/certs/ca.crt -verify_hostname api.cf.127-0-0-1.nip.io temp/certs/all-in-one.crt >/dev/null
set +u
source temp/secrets.sh
set -u
# Keep the already checked crane on the upstream helper's prepend-to-PATH path.
mkdir -p bin
crane_bin=$(command -v crane)
if [[ $(realpath -m bin/crane) != "$(realpath -- "$crane_bin")" ]]; then
  ln -sfn -- "$crane_bin" bin/crane
fi

kind create cluster --name "$KIND_CLUSTER_NAME" --image "$CF_NODE_IMAGE" --config "$kind_yaml" --kubeconfig "$KUBECONFIG"
[[ $(kubectl config current-context) == "$ctx" ]] || die 'unerwarteter Kube-Kontext'
mapfile -t nodes < <(kind get nodes --name "$KIND_CLUSTER_NAME")
[[ ${#nodes[@]} == 3 ]] || die 'unerwartete Zahl von kind-Knoten'
docker inspect --format '{{json .NetworkSettings.Ports}}' "${nodes[@]}" | jq -s -e '[.[] | .[]? | .[]? | .HostIp] | length>0 and all(.=="127.0.0.1")' >/dev/null
"${k[@]}" get nodes -o json | jq -e --arg v "$CF_KUBERNETES_VERSION" '(.items|length)==3 and all(.items[]; .status.nodeInfo.kubeletVersion==$v)' >/dev/null
"${k[@]}" taint nodes -l cloudfoundry.org/cell=true cloudfoundry.org/cell=true:NoSchedule --overwrite

"${hf[@]}" --selector name=calico sync --post-renderer cf-loopback
"${k[@]}" wait --for=condition=Available apiservice/v3.projectcalico.org --timeout=300s
for attempt in {1..15}; do
  if "${k[@]}" --request-timeout=8s api-resources --cached=false --api-group=projectcalico.org -o name | grep -Fxq globalnetworkpolicies.projectcalico.org; then break; fi
  (( attempt < 15 )) || die 'Calico GlobalNetworkPolicy API nicht auffindbar'
  sleep 3
done
"${hf[@]}" sync --post-renderer cf-loopback
INSTALL_OPTIONAL_COMPONENTS=true "${hf[@]}" --selector name=credhub sync --post-renderer cf-loopback
"${k[@]}" -n cf-system rollout status deployment/credhub --timeout=150s
# Ohne policy-agent bleibt jede ASG ein Eintrag im Cloud Controller ohne
# Wirkung im Netz (Issue #1). Eigenes Skript, damit ein bestehender Cluster
# dasselbe ueber `make cf-networking` nachziehen kann.
bash "$repo/ops/cf-networking.sh"
"${k[@]}" -n cf-system get svc istio-gateway-istio -o json | jq -e '.spec.type=="ClusterIP"' >/dev/null
"${k[@]}" -n cf-system get endpointslices -l kubernetes.io/service-name=cf-loopback-ingress -o json | jq -e 'any(.items[].endpoints[]?; .conditions.ready==true)' >/dev/null
curl --noproxy '*' -fsS --cacert temp/certs/ca.crt --retry 20 --retry-all-errors --retry-delay 4 --max-time 8 "$CF_API/v3/info" | jq -e 'has("links")' >/dev/null
make --no-print-directory -C "$repo" CF_DIR="$CF_DIR" cf-login
make --no-print-directory bootstrap
make --no-print-directory -C "$repo" CF_DIR="$CF_DIR" cf-login
cf curl /v3/buildpacks | jq -e 'any(.resources[]; .name=="go_buildpack") and any(.resources[]; .name=="binary_buildpack")' >/dev/null
# capi-Werte aus cf/capi-overrides.yaml: Staging-Platte 8 GB fuer CNB (FINDINGS #36,
# kennt der Upstream nicht; frueher nach jedem Neuaufbau vergessen) und - doppelt zur
# Werte-Datei oben - Standard- und Docker-Staging-Stack, mit Gegenprobe.
make --no-print-directory -C "$repo" CF_DIR="$CF_DIR" cf-overrides
printf 'CF läuft auf Loopback. KUBECONFIG=%s und CF_HOME=%s für Folgekommandos verwenden.\n' "$KUBECONFIG" "$CF_HOME"
