# Gemeinsamer Teil fuer Skripte, die Stratos ueber seine API einrichten
# (ops/stratos-cf-ca.sh, ops/stratos-k8s.sh). Wird mit `.` eingebunden, nicht
# ausgefuehrt.
#
# Warum ueber die API und nicht ueber die Oberflaeche: CA-Zertifikate und
# Tokens lassen sich im Browser hier nicht einfuegen, und Abtippen ist bei
# einer PEM oder einem JWT keine Option.
#
# Nach stratos_api_login stehen bereit:
#   $TMP        Arbeitsverzeichnis, wird beim Beenden entfernt
#   $BASE       https://localhost:<port> (eigener port-forward)
#   $XSRF       Token fuer schreibende Aufrufe (Header X-Xsrf-Token)
#   stratos_curl  curl mit Sitzungs-Cookie und Pruefung gegen die Plattform-CA
#
# Erwartet $K (kubectl mit Kontext) und $NS.

TMP=$(mktemp -d)
PF_PID=""
_stratos_api_cleanup() { [ -n "$PF_PID" ] && kill "$PF_PID" 2>/dev/null; rm -rf "$TMP"; }
trap _stratos_api_cleanup EXIT

stratos_curl() {
  curl -sS --fail-with-body --max-time 90 --cacert "$TMP/stratos-ca.crt" \
    -b "$TMP/jar" -c "$TMP/jar" "$@"
}

stratos_api_login() {
  # Stratos' eigenes Zertifikat stammt von der Plattform-CA (Certificate
  # stratos-tls); gegen sie pruefen statt curl -k.
  $K -n "$NS" get secret stratos-tls -o jsonpath='{.data.ca\.crt}' | base64 -d > "$TMP/stratos-ca.crt"
  # Das Passwort aus dem Cluster, nicht aus der lokalen Datei: gueltig ist,
  # was Stratos beim ersten Start gespeichert hat, und das kam aus diesem
  # Secret.
  $K -n "$NS" get secret stratos-admin -o jsonpath='{.data.LOCAL_USER_PASSWORD}' | base64 -d > "$TMP/pw"
  chmod 600 "$TMP/pw"

  # Eigener Port statt STRATOS_LOCAL_PORT: ein laufendes make stratos-ui
  # haelt den schon. Ohne lokale Portangabe waehlt kubectl einen freien.
  $K -n "$NS" port-forward svc/stratos :443 > "$TMP/pf.log" 2>&1 &
  PF_PID=$!
  local port="" _
  for _ in $(seq 1 30); do
    port=$(sed -n 's/^Forwarding from 127.0.0.1:\([0-9]*\).*/\1/p' "$TMP/pf.log" | head -n1)
    [ -n "$port" ] && break
    sleep 1
  done
  [ -n "$port" ] || { echo "   port-forward kam nicht hoch:"; cat "$TMP/pf.log"; exit 1; }
  BASE="https://localhost:${port}"

  # Anmelden als lokaler Admin. Das Passwort geht aus der Datei an curl,
  # damit es nicht in der Prozessliste steht.
  stratos_curl -D "$TMP/login.h" -o /dev/null -X POST "$BASE/pp/v1/auth/login/uaa" \
    --data-urlencode "username=admin" --data-urlencode "password@$TMP/pw"
  XSRF=$(sed -n 's/^[Xx]-[Xx]srf-[Tt]oken:[[:space:]]*//p' "$TMP/login.h" | tr -d '\r' | head -n1)
  [ -n "$XSRF" ] || { echo "   Anmeldung ohne XSRF-Token - Antwort von Stratos pruefen"; exit 1; }
}
