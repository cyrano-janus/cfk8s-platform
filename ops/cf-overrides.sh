#!/usr/bin/env bash
# capi-Werte aus cf/capi-overrides.yaml einspielen und gegenpruefen (make cf-overrides).
#
# Der Upstream-Helmfile setzt die Werte des capi-Charts (Standard-Stack dort cflinuxfs4) und kennt keine
# Ueberschreibung der CC-Konfiguration. Deshalb ein helm upgrade mit --reuse-values auf dieselbe Chart-
# Version: nur das kommt dazu, was in cf/capi-overrides.yaml steht. Die CC-Deployments tragen eine
# checksum/config-Annotation und starten dadurch neu (eine Replik, Strategie Recreate: die CF-API ist
# fuer die Dauer kurz nicht erreichbar; laufende Apps sollten ueber Diego/Gorouter weiterlaufen -
# erwartet, auf dieser Plattform noch nicht gemessen).
#
# Gegenprobe an der Konfiguration, nicht an der Antwort von helm; bei Abweichung Exit 1.
set -euo pipefail
: "${CF_LINK:?}" "${CTX:?}" "${CF_SYSTEM_NAMESPACE:?}"
repo=$(cd "$(dirname "$0")/.." && pwd)
ov="$repo/cf/capi-overrides.yaml"
die() { printf 'cf-overrides: %s\n' "$*" >&2; exit 1; }

want_stack=$(yq e '.cloudController.default_stack' "$ov")
want_docker=$(yq e '.cloudController.docker_staging_stack' "$ov")
want_disk=$(yq e '.cloudController.configOverrides.staging.minimum_staging_disk_mb' "$ov")
for v in "$want_stack" "$want_docker" "$want_disk"; do
  [[ -n "$v" && "$v" != null ]] || die "Soll-Wert fehlt in $ov"
done

ver=$(cd "$CF_LINK" && yq e '.charts.capi.version' versions.yaml)
[[ -n "$ver" && "$ver" != null ]] || die "capi-Version in $CF_LINK/versions.yaml nicht gefunden"
echo ">> capi $ver: Werte aus cf/capi-overrides.yaml"
helm --kube-context "$CTX" -n "$CF_SYSTEM_NAMESPACE" upgrade capi \
  oci://ghcr.io/cloudfoundry/helm/capi --version "$ver" --reuse-values -f "$ov" >/dev/null
# Alle vier sind Pflicht: ein stummes Ueberspringen (API kurz weg) liesse die Gegenprobe
# zu frueh laufen, denn das Secret ist als pre-upgrade-Hook schon vor dem Rollout neu.
for d in cloud-controller cc-worker cc-worker-clock cc-deployment-updater; do
  kubectl --context "$CTX" -n "$CF_SYSTEM_NAMESPACE" rollout status "deploy/$d" --timeout=5m \
    || die "Rollout von $d nicht abgeschlossen"
done

cfg=$(kubectl --context "$CTX" -n "$CF_SYSTEM_NAMESPACE" get secret cloud-controller-config -o json)
got_stack=$(jq -r '.data["stacks.yaml"]' <<<"$cfg" | base64 -d | sed -n 's/^default: *//p')
conf=$(jq -r '.data["config.yaml"]' <<<"$cfg" | base64 -d)
got_docker=$(sed -n 's/^ *docker_staging_stack: *//p' <<<"$conf" | head -n1)
got_disk=$(sed -n 's/^ *minimum_staging_disk_mb: *//p' <<<"$conf" | head -n1)
printf '   Standard-Stack %s, Docker-Staging-Stack %s, Staging-Platte %s MB\n' "$got_stack" "$got_docker" "$got_disk"
[[ "$got_stack" == "$want_stack" ]] || die "stacks.yaml: erwartet $want_stack, gefunden '$got_stack'"
[[ "$got_docker" == "$want_docker" ]] || die "docker_staging_stack: erwartet $want_docker, gefunden '$got_docker'"
[[ "$got_disk" == "$want_disk" ]] || die "minimum_staging_disk_mb: erwartet $want_disk, gefunden '$got_disk'"
echo "   Gegenprobe ok. Danach: make verify (prueft auch /v3/stacks)."
