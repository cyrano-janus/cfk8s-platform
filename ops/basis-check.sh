#!/usr/bin/env bash
# basis-check: CF-Apps gegen die Basis-Image-Regeln (R1, R2, R4, R5) - nur lesend.
# Logik und Exit-Codes: ops/basis_check.py (0 ok, 3 Handlungsbedarf, 1 Pruefung nicht moeglich).
# Die Codes gelten fuer dieses Skript; `make basis-check` endet bei 3 und 1 mit 2 (GNU make).
# Braucht eine CF-Sitzung (make cf-login) und die angemeldete gh-CLI (nur fuer Ausnahmedateien).
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
for tool in cf gh python3; do
  command -v "$tool" >/dev/null || { echo "basis-check: $tool fehlt" >&2; exit 1; }
done
python3 -c 'import yaml' 2>/dev/null || { echo "basis-check: Python-Modul yaml (PyYAML) fehlt" >&2; exit 1; }
exec python3 ops/basis_check.py "$@"
