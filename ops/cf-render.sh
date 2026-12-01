#!/usr/bin/env bash
set -euo pipefail
repo=$(cd -- "$(dirname -- "$0")/.." && pwd)
# One port table feeds both the kind host mappings and the Gateway Service.
ports=$(jq -ec '
  . as $p | $p.ports + [range($p.tcpRouteRange.start; $p.tcpRouteRange.end + 1) | {port:.,nodePort:.}]
  | select(length > 0 and all(.[]; (.port|type=="number" and floor==. and .>=1 and .<=65535) and (.nodePort|type=="number" and floor==. and .>=30000 and .<=32767)))
  | select((map(.port)|unique|length)==length and (map(.nodePort)|unique|length)==length)
' "$repo/cf/loopback-ports.json")
case "${1:-}" in
  kind)
    [[ $# == 2 ]]
    yq -o=json '.' "$2" | jq -e --argjson ports "$ports" '
      if .kind != "Cluster" or .apiVersion != "kind.x-k8s.io/v1alpha4" or [.nodes[].role] != ["control-plane","worker","worker"]
      then error("Unexpected upstream kind topology") else . end
      | del(.networking.kubeProxyMode, .networking.apiServerPort, .nodes[].extraPortMappings)
      | .networking.disableDefaultCNI = true
      | .networking.apiServerAddress = "127.0.0.1"
      | .nodes[1].extraPortMappings = ($ports | map({containerPort:.nodePort,hostPort:.port,listenAddress:"127.0.0.1",protocol:"TCP"}))
    ' | yq -P '.' ;;
  service)
    [[ $# == 1 ]]
    jq -n --argjson ports "$ports" '{apiVersion:"v1",kind:"Service",metadata:{name:"cf-loopback-ingress",namespace:"cf-system"},spec:{type:"NodePort",selector:{"gateway.networking.k8s.io/gateway-name":"istio-gateway"},ports:($ports | map({name:("p"+(.port|tostring)),port:.port,targetPort:.port,nodePort:.nodePort,protocol:"TCP"}))}}' | yq -P '.' ;;
  *) printf 'Usage: %s kind <upstream-kind.yaml> | service\n' "$0" >&2; exit 2 ;;
esac
