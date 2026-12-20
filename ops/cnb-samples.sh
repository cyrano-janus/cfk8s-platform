#!/usr/bin/env bash
# cnb-samples (Stufe B3 der Basis-Image-Regeln): die *-hello-Apps aus cfk8s-samples mit Cloud Native
# Buildpacks auf dem Standard-Stack pushen und pruefen. Aufruf: `make cnb-samples` (Minuten).
#
# WAS ES TUT
#
# Je App: `cf push --lifecycle cnb -b docker://<Paketo-Buildpack> -s <Standard-Stack>` in den Space
# $CNB_SAMPLES_SPACE (Standard basis-samples) der Org $CF_ORG; danach drei Pruefungen:
#   1. die App antwortet auf ihrer Route mit HTTP 200 und dem Text aus EXPECT_BODY (smoke.env der App),
#   2. CF fuehrt sie mit Lifecycle cnb, dem Standard-Stack und genau dem gepinnten Buildpack (R1, R2, R5),
#   3. Dauer des Push (Staging plus Start) wird ausgegeben.
# Die Apps bleiben stehen (Referenz; `make basis-check` prueft sie woechentlich mit). Ein erneuter Lauf
# pusht sie neu, z. B. nach dem Anheben eines Buildpacks.
#
# WOHER DIE WERTE KOMMEN
#
# - Buildpacks: CNB_*_BUILDPACK in versions.env (Registry, Tag und Digest). Der Wert kommt per `-b` aus
#   diesem Skript, nicht aus dem Manifest in cfk8s-samples: die Plattform pinnt, das App-Repo bleibt frei.
# - Stack: cloudController.default_stack aus cf/capi-overrides.yaml (dieselbe Quelle wie B1).
# - EXPECT_BODY: aus <app>/smoke.env, per grep gelesen, nicht per `source` - die Datei liegt in einem
#   anderen Repo und wird nicht ausgefuehrt.
#
# Exit 0: alle gewaehlten Apps gruen. Exit 1: mindestens eine App fehlgeschlagen oder Pruefung nicht moeglich.
# Auswahl: CNB_SAMPLES="go-hello nodejs-hello" (Standard: alle in der Tabelle unten).
# Space-Name: CNB_SAMPLES_SPACE, Test-Apps: SAMPLES_DIR (Standard ../cfk8s-samples).
set -uo pipefail
cd "$(dirname "$0")/.." && set -a && . ./versions.env && set +a && . verify/lib.sh || exit 1
SPACE="${CNB_SAMPLES_SPACE:-basis-samples}"
SAMPLES_DIR="${SAMPLES_DIR:-../cfk8s-samples}"

# app -> Variable in versions.env
bp_var() {
  case "$1" in
    go-hello)       echo CNB_GO_BUILDPACK ;;
    nodejs-hello)   echo CNB_NODEJS_BUILDPACK ;;
    python-hello)   echo CNB_PYTHON_BUILDPACK ;;
    java-hello)     echo CNB_JAVA_BUILDPACK ;;
    procfile-hello) echo CNB_PROCFILE_BUILDPACK ;;
    *) return 1 ;;
  esac
}
# Nicht dabei: static-hello (nginx), ruby-hello, php-hello und dotnet-hello. Paketo liefert nginx, Ruby, PHP
# und ICU (.NET) nur fuer die eigenen Stacks, nicht fuer cflinuxfs4/cflinuxfs5 (FINDINGS #39); offen als
# Entscheidung im Entwurf.
AUSWAHL="${CNB_SAMPLES:-procfile-hello go-hello nodejs-hello python-hello java-hello}"

echo "CNB-Beispiele (B3)"
for tool in cf yq python3; do
  command -v "$tool" >/dev/null || { fail "$tool fehlt" "make cf-tools"; finish; }
done
[ -d "$SAMPLES_DIR" ] || { fail "Test-Apps fehlen: $SAMPLES_DIR" \
  "git clone https://github.com/cyrano-janus/cfk8s-samples.git ../cfk8s-samples oder SAMPLES_DIR setzen"; finish; }
stand=$(git -C "$SAMPLES_DIR" rev-parse --short HEAD 2>/dev/null || echo "kein Git")
[ -z "$(git -C "$SAMPLES_DIR" status --porcelain 2>/dev/null)" ] || stand="$stand mit lokalen Aenderungen"
echo "Test-Apps: $SAMPLES_DIR @ $stand"
stack=$(yq -r '.cloudController.default_stack' cf/capi-overrides.yaml)
[ -n "$stack" ] && [ "$stack" != null ] || { fail "Standard-Stack fehlt in cf/capi-overrides.yaml"; finish; }

cf target >/dev/null 2>&1 || { fail "keine CF-Sitzung" "vorher: make cf-login"; finish; }
trap 'cf target -o "$CF_ORG" -s "$CF_SPACE" >/dev/null 2>&1' EXIT
cf create-space "$SPACE" -o "$CF_ORG" >/dev/null 2>&1
cf target -o "$CF_ORG" -s "$SPACE" >/dev/null || { fail "Space $SPACE nicht erreichbar"; finish; }

# Lifecycle, Stack, Buildpacks und erste Route einer App als eine Zeile: "<typ> <stack> <bps,> <url>"
# (Buildpacks gemessen 2026-12-20 in der Form docker://docker.io/paketobuildpacks/<name>:<tag>)
app_info() {
  local g; g=$(cf app "$1" --guid 2>/dev/null) || return 1
  python3 - "$g" <<'PY'
import json, subprocess, sys
g = sys.argv[1]
def get(p):
    return json.loads(subprocess.run(["cf", "curl", p], capture_output=True, text=True, timeout=60).stdout)
a = get(f"/v3/apps/{g}")
lc = a.get("lifecycle") or {}
d = lc.get("data") or {}
routes = get(f"/v3/apps/{g}/routes").get("resources") or []
url = routes[0].get("url", "-") if routes else "-"
print(lc.get("type", "?"), d.get("stack") or "-", ",".join(d.get("buildpacks") or []) or "-", url)
PY
}

for app in $AUSWAHL; do
  var=$(bp_var "$app") || { fail "$app: unbekannte App (Tabelle in ops/cnb-samples.sh)"; continue; }
  ref="${!var:-}"
  [ -n "$ref" ] || { fail "$app: $var fehlt in versions.env"; continue; }
  dir="$SAMPLES_DIR/$app"
  [ -f "$dir/manifest.yml" ] || { fail "$app: $dir/manifest.yml fehlt"; continue; }
  want=$(sed -n 's/^EXPECT_BODY="\(.*\)"$/\1/p' "$dir/smoke.env" 2>/dev/null | head -n 1)
  [ -n "$want" ] || { fail "$app: EXPECT_BODY fehlt in $dir/smoke.env"; continue; }

  start=$(date +%s)
  if ! timeout 1200 cf push "$app" -f "$dir/manifest.yml" -p "$dir" --lifecycle cnb -b "docker://$ref" -s "$stack" \
       >/dev/null 2>&1; then
    fail "$app: cf push ($(( $(date +%s) - start )) s)" "cf logs $app --recent (Space $SPACE)"
    continue
  fi
  dauer=$(( $(date +%s) - start ))
  read -r typ st bps url < <(app_info "$app") || { fail "$app: App-Daten nicht lesbar"; continue; }
  if [ "$typ $st $bps" != "cnb $stack docker://$ref" ]; then
    fail "$app: Lifecycle/Stack/Buildpack" "erwartet 'cnb $stack docker://$ref', erhalten '$typ $st $bps'"
    continue
  fi
  body=$(curl -s -m 15 -w '\n%{http_code}' "http://$url/" 2>/dev/null)
  code=${body##*$'\n'}
  if [ "$code" != 200 ] || ! printf '%s' "$body" | grep -qF -- "$want"; then
    fail "$app: Antwort von http://$url/" "erwartet HTTP 200 mit '$want', erhalten HTTP $code"
    continue
  fi
  pass "$app: cnb, $stack, ${ref#docker.io/} ($dauer s)"
done
finish
