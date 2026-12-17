#!/usr/bin/env bash
# buildpack-check: installierte Buildpacks gegen die neueste veroeffentlichte
# Version - nur lesend, aendert nichts an der Plattform.
#
# Quelle der Versionen ist dieselbe, aus der die Plattform laedt: die Images
# unter $BUILDPACK_REGISTRY/<name>-buildpack (versions.env; dieselbe Registry
# wie in der versions.yaml des Upstreams). Die installierte Version steht
# im Dateinamen des Pakets, das CF meldet (z. B. go-buildpack-cflinuxfs4-v1.12.0.zip).
#
# Exit 0: alles aktuell und wie in versions.env.
# Exit 3: ein neueres Buildpack verfuegbar oder installiert != versions.env
#         (z. B. nach make cf-up ohne make cf-buildpacks).
# Exit 1: Pruefung nicht (vollstaendig) moeglich - keine CF-Sitzung oder die
#         Registry nennt fuer ein Buildpack keine Version. Hat Vorrang vor 3.
# Eine Zeile je Buildpack: "AKTUELL|NEUER|UNBEKANNT <name> <installiert> <neueste>",
# dazu "ABWEICHT <name> <installiert> <soll>" bei Abweichung von versions.env.
set -uo pipefail
cd "$(dirname "$0")/.." && set -a && . ./versions.env && set +a \
  || { echo "versions.env nicht lesbar" >&2; exit 1; }

command -v crane >/dev/null || { echo "crane fehlt (make cf-tools)" >&2; exit 1; }
json=$(cf curl "/v3/buildpacks?per_page=200" 2>/dev/null) \
  || { echo "keine CF-Sitzung - vorher: make cf-login" >&2; exit 1; }

# name<TAB>installierte Version, je Name die niedrigste ueber alle Stacks:
# laeuft ein Stack hinterher, soll das auffallen.
installiert=$(printf '%s' "$json" | python3 -c '
import json, re, sys
try:
    d = json.load(sys.stdin)
except Exception:
    sys.exit(1)
if "resources" not in d:
    sys.exit(1)
v = {}
for r in d["resources"]:
    m = re.search(r"-v(\d+(?:\.\d+)*)\.zip$", r.get("filename") or "")
    if not m:
        continue
    ver = tuple(int(x) for x in m.group(1).split("."))
    name = r["name"]
    if name not in v or ver < v[name]:
        v[name] = ver
for name in sorted(v):
    print(name + "\t" + ".".join(map(str, v[name])))
') || { echo "CF-Antwort unlesbar - vorher: make cf-login" >&2; exit 1; }

[ -n "$installiert" ] || { echo "keine Buildpacks gefunden" >&2; exit 1; }

neuer=0; unbekannt=0
while IFS=$'\t' read -r name ist; do
  image="$BUILDPACK_REGISTRY/${name//_/-}"
  neueste=$(crane ls "$image" 2>/dev/null | grep -E '^[0-9]+(\.[0-9]+)*$' | sort -V | tail -1)
  if [ -z "$neueste" ]; then
    echo "UNBEKANNT $name $ist -"
    unbekannt=1
  elif [ "$(printf '%s\n%s\n' "$ist" "$neueste" | sort -V | tail -1)" != "$ist" ]; then
    echo "NEUER     $name $ist $neueste"
    neuer=1
  else
    echo "AKTUELL   $name $ist $neueste"
  fi
  # Soll aus versions.env, z. B. GO_BUILDPACK_TAG fuer go_buildpack.
  var="$(printf '%s' "${name%_buildpack}" | tr '[:lower:]' '[:upper:]')_BUILDPACK_TAG"
  soll="${!var:-}"
  if [ -n "$soll" ] && [ "$soll" != "$ist" ]; then
    echo "ABWEICHT  $name $ist $soll"
    neuer=1
  fi
done <<< "$installiert"

[ "$unbekannt" = 0 ] || exit 1
[ "$neuer" = 0 ] || exit 3
