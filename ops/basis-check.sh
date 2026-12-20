#!/usr/bin/env bash
# basis-check: CF-Apps gegen die Basis-Image-Regeln (R1, R2, R4, R5) - nur lesend.
# Logik und Exit-Codes: ops/basis_check.py (0 ok, 3 Handlungsbedarf, 1 Pruefung nicht moeglich).
# Die Codes gelten fuer dieses Skript; `make basis-check` endet bei 3 und 1 mit 2 (GNU make).
# Braucht eine CF-Sitzung (make cf-login) und die angemeldete gh-CLI (nur fuer Ausnahmedateien).
#
# Python: das erste Python 3 mit PyYAML aus BASIS_CHECK_PYTHON (absoluter Pfad oder Name im PATH;
# relativ gilt ab dem Repo-Stamm), python3 im PATH, /usr/bin/python3. Hintergrund: Hermes startet Skripte
# mit einem eigenen python3 ohne PyYAML (gemessen 2026-12-20 beim ersten Lauf des Wochenjobs).
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
for tool in cf gh; do
  command -v "$tool" >/dev/null || { echo "basis-check: $tool fehlt" >&2; exit 1; }
done
# Probe mit erwarteter Ausgabe: Shell-Builtins wie `true` oder `echo` bestehen sie nicht.
probe='import sys, yaml; print("basis-check-py3-yaml" if sys.version_info[0] == 3 else "")'
py=""
for cand in ${BASIS_CHECK_PYTHON:+"$BASIS_CHECK_PYTHON"} python3 /usr/bin/python3; do
  if [ "$(command -v "$cand" 2>/dev/null)" ] && [ "$("$cand" -c "$probe" 2>/dev/null)" = "basis-check-py3-yaml" ]; then
    py=$cand
    break
  fi
  if [ -n "${BASIS_CHECK_PYTHON:-}" ] && [ "$cand" = "$BASIS_CHECK_PYTHON" ] && [ -z "${gewarnt:-}" ]; then
    gewarnt=1
    echo "basis-check: BASIS_CHECK_PYTHON=$cand ist kein Python 3 mit PyYAML - nehme den naechsten Kandidaten" >&2
  fi
done
[ -n "$py" ] || {
  echo "basis-check: kein Python 3 mit PyYAML gefunden (geprueft: ${BASIS_CHECK_PYTHON:+BASIS_CHECK_PYTHON=$BASIS_CHECK_PYTHON, }python3, /usr/bin/python3)" >&2
  exit 1
}
exec "$py" ops/basis_check.py "$@"
