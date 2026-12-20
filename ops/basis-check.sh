#!/usr/bin/env bash
# basis-check: CF-Apps gegen die Basis-Image-Regeln (R1, R2, R4, R5) - nur lesend.
# Logik und Exit-Codes: ops/basis_check.py (0 ok, 3 Handlungsbedarf, 1 Pruefung nicht moeglich).
# Die Codes gelten fuer dieses Skript; `make basis-check` endet bei 3 und 1 mit 2 (GNU make).
# Braucht eine CF-Sitzung (make cf-login) und die angemeldete gh-CLI (nur fuer Ausnahmedateien).
#
# Python: das erste mit PyYAML aus BASIS_CHECK_PYTHON, python3 im PATH, /usr/bin/python3. Hintergrund: Hermes
# startet Skripte mit einem eigenen python3 ohne PyYAML (gemessen 2026-12-20 beim ersten Lauf des Wochenjobs).
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
for tool in cf gh; do
  command -v "$tool" >/dev/null || { echo "basis-check: $tool fehlt" >&2; exit 1; }
done
py=""
for cand in ${BASIS_CHECK_PYTHON:+"$BASIS_CHECK_PYTHON"} python3 /usr/bin/python3; do
  if command -v "$cand" >/dev/null 2>&1 && "$cand" -c 'import yaml' >/dev/null 2>&1; then
    py=$cand
    break
  fi
done
[ -n "$py" ] || { echo "basis-check: kein python3 mit PyYAML gefunden (python3, /usr/bin/python3)" >&2; exit 1; }
exec "$py" ops/basis_check.py "$@"
