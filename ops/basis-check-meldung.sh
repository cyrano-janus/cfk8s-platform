#!/usr/bin/env bash
# Woechentliche Meldung des Basis-Image-Checks (Hermes-Cron ohne Sprachmodell, Zustellung Slack).
# Nur lesend. Ausgabe nur bei Handlungsbedarf oder Fehler; sonst still (leere Ausgabe = keine Meldung).
# Endet immer mit 0 (sonst meldet Hermes zusaetzlich einen Skriptfehler).
#
# Einrichtung (separat freizugeben), analog zum Buildpack-Check:
#   ~/.hermes/scripts/basis-check.sh:  exec bash "<repo>/ops/basis-check-meldung.sh"
#   hermes cron create '5 8 * * 1' --name 'CF Basis-Image-Check (cfk8s-platform)' \
#     --script basis-check.sh --no-agent --deliver slack --timezone Europe/Berlin
set -uo pipefail
export CF_HOME="${CF_HOME:-$HOME/.local/state/cfk8s-platform}"
export KUBECONFIG="${KUBECONFIG:-$CF_HOME/kubeconfig}"
repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." 2>/dev/null && pwd)" \
  || { echo "Basis-Image-Check: Repo nicht gefunden"; exit 0; }
export PATH="$repo/cf/kind-deployment/bin:$CF_HOME/bin:${HOME:+$HOME/.local/bin:}$PATH"
cd "$repo" || { echo "Basis-Image-Check: $repo nicht lesbar"; exit 0; }

if ! make -s cf-login >/dev/null 2>&1; then
  echo "Basis-Image-Check: Anmeldung an der lokalen CF-Plattform fehlgeschlagen (laeuft die Plattform?)."
  exit 0
fi

out=$(bash ops/basis-check.sh 2>&1); rc=$?
case "$rc" in
  0) exit 0 ;;
  3) echo "Basis-Image-Check cfk8s-platform: Handlungsbedarf (Regeln: docs/basis-images-entwurf.md)"
     printf '%s\n' "$out" | grep -v '^OK ' | head -n 15 | sed 's/^/- /'
     n=$(printf '%s\n' "$out" | grep -vc '^OK ')
     [ "$n" -gt 15 ] && echo "- … und $((n - 15)) weitere (make basis-check)"
     echo "Ausnahme begruenden: .cfk8s/ausnahmen.yaml im Repo der App (docs/ausnahmen-format.md)." ;;
  *) echo "Basis-Image-Check cfk8s-platform: Pruefung nicht moeglich"
     printf '%s\n' "$out" | tail -n 4 ;;
esac
exit 0
