#!/usr/bin/env bash
# Woechentliche Meldung des Basis-Image-Checks (Hermes-Cron ohne Sprachmodell, Zustellung Slack).
# Aendert nichts an der Plattform; einzige Schreibwirkung ist die CF-Sitzung unter $CF_HOME (make cf-login).
# Ausgabe nur bei Handlungsbedarf oder Fehler; sonst still (leere Ausgabe = keine Meldung).
# Gueltige Ausnahmen, die nicht bald ablaufen, und OK-Zeilen erscheinen nicht in der Meldung.
# Endet immer mit 0 (sonst meldet Hermes zusaetzlich einen Skriptfehler).
#
# Einrichtung (separat freizugeben), wie der Buildpack-Check (dessen Gegenstueck liegt unter
# ~/.hermes/scripts/buildpack-check.sh, ausserhalb des Repos):
#   ~/.hermes/scripts/basis-check.sh:  exec bash "<repo>/ops/basis-check-meldung.sh"
#   hermes cron create '5 8 * * 1' --name 'CF Basis-Image-Check (cfk8s-platform)' \
#     --script basis-check.sh --no-agent --deliver slack --timezone Europe/Berlin
#
# BASIS_CHECK (nur fuer Tests): anderes Pruefskript als ops/basis-check.sh.
# BASIS_CHECK_DEBUG=1 bei make basis-check: Traceback statt einer Zeile bei unerwarteten Fehlern.
set -uo pipefail
home="${HOME:-}"
export CF_HOME="${CF_HOME:-$home/.local/state/cfk8s-platform}"
export KUBECONFIG="${KUBECONFIG:-$CF_HOME/kubeconfig}"
repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." 2>/dev/null && pwd)" \
  || { echo "Basis-Image-Check: Repo nicht gefunden"; exit 0; }
export PATH="$repo/cf/kind-deployment/bin:$CF_HOME/bin:${home:+$home/.local/bin:}$PATH"
cd "$repo" || { echo "Basis-Image-Check: $repo nicht lesbar"; exit 0; }

if ! make -s cf-login >/dev/null 2>&1; then
  echo "Basis-Image-Check: Anmeldung an der lokalen CF-Plattform fehlgeschlagen (laeuft die Plattform?)."
  exit 0
fi

out=$(bash "${BASIS_CHECK:-ops/basis-check.sh}" 2>&1); rc=$?
case "$rc" in
  0) exit 0 ;;
  3) befunde=$(printf '%s\n' "$out" | awk '$1=="OK"{next} $1=="AUSNAHME" && !/laeuft bald ab/{next} NF{print}')
     n=$(printf '%s\n' "$befunde" | grep -c .)
     echo "Basis-Image-Check cfk8s-platform: Handlungsbedarf (Regeln: docs/basis-images-entwurf.md)"
     if [ "$n" -eq 0 ]; then echo "- (keine einzelne Zeile erkannt - bitte make basis-check ausfuehren)"
     else printf '%s\n' "$befunde" | head -n 15 | sed 's/^/- /'; fi
     if [ "$n" -gt 15 ]; then echo "- … und $((n - 15)) weitere (make basis-check)"; fi
     echo "Ausnahme begruenden: .cfk8s/ausnahmen.yaml im Repo der App (docs/ausnahmen-format.md)." ;;
  *) echo "Basis-Image-Check cfk8s-platform: Pruefung nicht moeglich"
     printf '%s\n' "$out" | tail -n 4 | cut -c1-300 ;;
esac
exit 0
