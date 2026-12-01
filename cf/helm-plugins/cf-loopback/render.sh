#!/usr/bin/env bash
set -euo pipefail
repo=$(cd -- "$(dirname -- "$0")/../../.." && pwd)
# Istio 1.29 reads the annotation from Gateway metadata, not spec.infrastructure.
selector='select(.kind == "Gateway" and .metadata.name == "istio-gateway" and .metadata.namespace == "cf-system")'
manifest=$(</dev/stdin)
names=$(printf '%s\n' "$manifest" | yq eval "$selector | .metadata.name" -)
case "$names" in
  '') printf '%s\n' "$manifest" ;;
  istio-gateway)
    printf '%s\n' "$manifest" | yq eval "with($selector; .metadata.annotations[\"networking.istio.io/service-type\"] = \"ClusterIP\")" -
    printf '\n---\n'
    bash "$repo/ops/cf-render.sh" service ;;
  *) printf 'Mehrdeutiger CF-Gateway im Helm-Renderinput.\n' >&2; exit 1 ;;
esac
