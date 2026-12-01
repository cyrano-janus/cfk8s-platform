#!/usr/bin/env bash
# Stratos ist ein Zusatz, keine Voraussetzung der Plattform. Ist es nicht
# ausgerollt, sagt dieser Check nichts - weder gruen noch rot.
cd "$(dirname "$0")/.." && set -a && . versions.env && set +a && . verify/lib.sh
echo "Stratos"
if ! $K get namespace "$STRATOS_NAMESPACE" >/dev/null 2>&1; then
  skip "Stratos nicht ausgerollt" "make stratos"
  finish; exit 0
fi
check "Stratos-Pod verfuegbar" "1" \
  "\$K -n $STRATOS_NAMESPACE get deploy stratos -o jsonpath='{.status.readyReplicas}'"
# Das Image, das laeuft, muss das aus versions.env sein - sonst zeigt die
# Oberflaeche eine andere Version, als das Repo behauptet.
check "Stratos-Image wie in versions.env" "$STRATOS_IMAGE" \
  "\$K -n $STRATOS_NAMESPACE get deploy stratos -o jsonpath='{.spec.template.spec.containers[0].image}'"
# Die Anmeldung soll ueber die UAA (und dort Descope) laufen. Ein Pod aus
# einem alten Manifest fiele sonst still auf den lokalen Benutzer zurueck.
check "Anmeldung ueber die UAA" "remote" \
  "\$K -n $STRATOS_NAMESPACE get deploy stratos -o jsonpath='{.spec.template.spec.containers[0].env[?(@.name==\"AUTH_ENDPOINT_TYPE\")].value}'"
check "Zertifikat der Plattform-CA ausgestellt" "True" \
  "\$K -n $STRATOS_NAMESPACE get certificate stratos-tls -o jsonpath='{.status.conditions[?(@.type==\"Ready\")].status}'"
finish
