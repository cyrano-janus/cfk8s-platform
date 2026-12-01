#!/usr/bin/env bash
set -euo pipefail
umask 077
: "${CF_STATE_DIR:?via make cf-node-image}" "${CF_NODE_IMAGE:?}" "${CF_KUBERNETES_VERSION:?}" "${CF_KIND_VERSION:?}"
[[ $(uname -s) == Linux && $(uname -m) == x86_64 ]] || { echo 'cf-node-image benötigt Linux/amd64.' >&2; exit 1; }
[[ $(kind version | awk 'NR==1 {print $2}') == "$CF_KIND_VERSION" ]]
docker_host=${DOCKER_HOST:-$(docker context inspect --format '{{.Endpoints.docker.Host}}' "$(docker context show)")}
[[ "$docker_host" == unix:///* ]] || { echo 'cf-node-image benötigt einen lokalen Docker-Unix-Socket.' >&2; exit 1; }
docker info >/dev/null
verify_image() {
  docker run --rm --network none --entrypoint /usr/bin/kubelet "$CF_NODE_IMAGE" --version | grep -Fx "Kubernetes $CF_KUBERNETES_VERSION"
}
if docker image inspect "$CF_NODE_IMAGE" >/dev/null 2>&1; then
  verify_image
  exit
fi
mkdir -p -m 700 -- "$CF_STATE_DIR"
archive=$(mktemp "$CF_STATE_DIR/kubernetes-server.XXXXXX.tar.gz")
trap 'rm -f -- "$archive"' EXIT
url="https://dl.k8s.io/release/$CF_KUBERNETES_VERSION/kubernetes-server-linux-amd64.tar.gz"
sha=$(curl --proto '=https' -fsSL --retry 2 --max-time 25 "$url.sha256")
[[ "$sha" =~ ^[0-9a-f]{64}$ ]]
curl --proto '=https' -fsSL --retry 2 --max-time 300 -o "$archive" "$url"
printf '%s  %s\n' "$sha" "$archive" | sha256sum --check --strict
kind build node-image --type file --image "$CF_NODE_IMAGE" "$archive"
verify_image
