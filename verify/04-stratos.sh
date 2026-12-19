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
check "Zertifikat der Plattform-CA ausgestellt" "True" \
  "\$K -n $STRATOS_NAMESPACE get certificate stratos-tls -o jsonpath='{.status.conditions[?(@.type==\"Ready\")].status}'"

# Der Proxy ist optional wie Stratos selbst. Ist er da, zaehlt nicht, dass
# sein Pod laeuft, sondern dass er ohne Anmeldung NICHTS durchlaesst: ein
# Aufruf ohne Cookie muss bei Descope enden, nicht bei Stratos.
if ! $K -n "$STRATOS_NAMESPACE" get deploy oauth2-proxy >/dev/null 2>&1; then
  skip "oauth2-proxy nicht ausgerollt" "make stratos-proxy"
  finish; exit 0
fi
check "oauth2-proxy verfuegbar" "1" \
  "\$K -n $STRATOS_NAMESPACE get deploy oauth2-proxy -o jsonpath='{.status.readyReplicas}'"
check "Route am Gateway angenommen" "True" \
  "\$K -n $STRATOS_NAMESPACE get httproute stratos -o jsonpath='{.status.parents[0].conditions[?(@.type==\"Accepted\")].status}'"
# -k: die Strecke endet auf Loopback beim Gateway, dessen CA jeder Neuaufbau
# von CF neu erzeugt - geprueft wird die Weiterleitung, nicht das Zertifikat.
contains "Ohne Anmeldung Weiterleitung zu Descope" "api.descope.com" \
  "curl -sk -o /dev/null -w '%{redirect_url}' https://$STRATOS_GATEWAY_HOST/"
# Das CVE-Dashboard haengt am selben Proxy und darf ohne Anmeldung ebenso
# nichts zeigen.
contains "CVE-Dashboard /cve/ ohne Anmeldung zu Descope" "api.descope.com" \
  "curl -sk -o /dev/null -w '%{redirect_url}' https://$STRATOS_GATEWAY_HOST/cve/"
finish
