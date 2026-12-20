#!/usr/bin/env bash
# basis-check: CF-Apps gegen die Basis-Image-Regeln (R1, R2, R4, R5) - nur lesend.
# Logik und Exit-Codes: ops/basis_check.py (0 ok, 3 Handlungsbedarf, 1 Pruefung nicht moeglich).
# Braucht eine CF-Sitzung (make cf-login) und die angemeldete gh-CLI (nur fuer Ausnahmedateien).
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
for tool in cf gh python3; do
  command -v "$tool" >/dev/null || { echo "basis-check: $tool fehlt" >&2; exit 1; }
done
exec python3 ops/basis_check.py "$@"
