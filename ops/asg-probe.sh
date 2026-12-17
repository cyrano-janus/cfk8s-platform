#!/usr/bin/env bash
# Traegt die Application Security Group im Netz, oder steht sie nur im Cloud
# Controller? Aufruf ueber `make asg-probe` (Minuten: legt eine echte
# Datenbank an).
#
# WOZU, WENN `make verify` SCHON DEN POLICY-AGENT PRUEFT
#
# verify sieht, ob die Teile laufen. Ob sie zusammen einen Weg oeffnen - und
# einen anderen geschlossen halten -, sieht nur eine Anwendung, die es
# versucht. Genau diese Luecke hat Issue #1 offengelegt: die ASG war gebunden,
# CF meldete alles gruen, und keine App erreichte ihre Datenbank.
#
# ZWEI RICHTUNGEN
#
# - Erlaubt: die Probe erreicht die gebundene PostgreSQL-Instanz auf 5432. Das
#   deckt die Regel in security-groups/backing-services.json.
# - Gesperrt: dieselbe Probe erreicht den Kubernetes-API-Service auf 443
#   NICHT. Er liegt im selben Service-Netz, aber auf einem Port, den keine
#   Regel freigibt. Ohne diese Gegenprobe hiesse "erreichbar" auch "alles ist
#   offen" - und eine breite Egress-Freigabe sahe genauso gruen aus wie die
#   enge Regel.
#
# Die Gegenprobe kommt als user-provided service herein, damit die Probe sie
# auf demselben Weg liest wie die echte Bindung: aus VCAP_SERVICES, ohne einen
# Sonderfall im Programm.
#
# WAS NICHT AUSGEGEBEN WIRD
#
# Keine Binding-Werte: weder URI noch Host noch Adresse. Die Probe schreibt
# ihre Befunde roh ins Anwendungslog; dieses Skript liest daraus nur, ob
# aufgeloest und ob erreicht wurde, und die Art des Fehlers.
set -uo pipefail
cd "$(dirname "$0")/.." && set -a && . versions.env && set +a && . verify/lib.sh
# Die Test-Apps liegen seit 2026-12-17 im eigenen Repo cfk8s-samples,
# standardmaessig neben diesem Repo; SAMPLES_DIR ueberschreibt den Pfad
# (ein relativer Pfad gilt ab dem Wurzelverzeichnis dieses Repos).
SAMPLES_DIR="${SAMPLES_DIR:-../cfk8s-samples}"
[ -d "$SAMPLES_DIR/db-probe" ] || { fail "Test-App fehlt: $SAMPLES_DIR/db-probe" \
  "git clone https://github.com/cyrano-janus/cfk8s-samples.git ../cfk8s-samples oder SAMPLES_DIR setzen"; finish; }
PROBE="$SAMPLES_DIR/db-probe"
# Probe-Code und Skript liegen nicht mehr im selben Commit: der Lauf nennt,
# welcher Stand der Test-Apps gemessen hat.
# Nur ein eigener Checkout zaehlt (nicht ein Ordner in einem fremden Repo);
# "lokale Aenderungen" schliesst neue, nicht eingecheckte Dateien ein.
wurzel=$(git -C "$SAMPLES_DIR" rev-parse --show-toplevel 2>/dev/null) || wurzel=""
if [ -n "$wurzel" ] && [ "$wurzel" = "$(cd "$SAMPLES_DIR" && pwd -P)" ] \
   && stand=$(git -C "$SAMPLES_DIR" rev-parse --short HEAD 2>/dev/null); then
  [ -z "$(git -C "$SAMPLES_DIR" status --porcelain 2>/dev/null)" ] || stand="$stand mit lokalen Aenderungen"
else
  stand="kein eigener git-Checkout"
fi
echo "Test-Apps: $SAMPLES_DIR @ $stand"

# Ein eigener Space, damit die Probe nichts beruehrt, was in CF_SPACE laeuft,
# und ein Abbruch dort keine Reste hinterlaesst.
SPACE="${ASG_PROBE_SPACE:-asg-probe}"
APP=db-probe
DB=asg-probe-db
GEGEN=asg-probe-gegen
# Standard ist PostgreSQL. Fuer einen anderen Dienst des Brokers umschalten,
# etwa ASG_PROBE_ANGEBOT=opensearch-cluster ASG_PROBE_PLAN=dev - die Probe liest
# die Adresse aus uri/host der Bindung und braucht dafuer keinen Sonderfall.
ANGEBOT="${ASG_PROBE_ANGEBOT:-cnpg-postgresql}"
PLAN="${ASG_PROBE_PLAN:-small}"
# kubernetes.default ist in jedem Cluster da und nimmt auf 443 an. Wird die
# Verbindung erlaubt, kommt sie also zustande - ein Timeout ist dann wirklich
# eine Sperre und kein fehlender Dienst.
GEGEN_ZIEL='{"fqdn-uri":"tcp://kubernetes.default.svc.cluster.local:443"}'

abraeumen() {
  cf target -o "$CF_ORG" -s "$SPACE" >/dev/null 2>&1 || return 0
  cf delete "$APP" -f >/dev/null 2>&1
  cf delete-service "$GEGEN" -f >/dev/null 2>&1
  cf delete-service "$DB" -f --wait >/dev/null 2>&1
}
zurueck() {
  abraeumen
  # Die CF-Sitzung ist geteilt; wer danach `cf push` tippt, soll im
  # gewohnten Space landen, nicht im leeren der Probe.
  cf target -o "$CF_ORG" -s "$CF_SPACE" >/dev/null 2>&1
}
trap zurueck EXIT

echo "ASG-Probe (Minuten)"
cf target >/dev/null 2>&1 || { fail "keine CF-Sitzung" "vorher: make cf-login"; finish; }
cf create-space "$SPACE" -o "$CF_ORG" >/dev/null 2>&1
cf target -o "$CF_ORG" -s "$SPACE" >/dev/null || { fail "Space $SPACE nicht erreichbar"; finish; }
abraeumen

# Fertig gebaut pushen (Begruendung im manifest.yml der Probe).
( cd "$PROBE" && CGO_ENABLED=0 GOOS=linux GOARCH=amd64 go build -o dist/db-probe . ) \
  || { fail "db-probe bauen" "go build schlug fehl"; finish; }

cf create-service "$ANGEBOT" "$PLAN" "$DB" --wait >/dev/null 2>&1 \
  || { fail "cf create-service $ANGEBOT $PLAN"; finish; }
cf create-user-provided-service "$GEGEN" -p "$GEGEN_ZIEL" >/dev/null 2>&1 \
  || { fail "Gegenprobe anlegen"; finish; }

# Erst binden, dann starten: die Probe misst einmal beim Start, und erst ein
# Start holt neue ASGs ab (security-groups/README.md).
cf push -f "$PROBE/manifest.yml" -p "$PROBE/dist" --no-route --no-start >/dev/null 2>&1 \
  || { fail "cf push $APP"; finish; }
cf bind-service "$APP" "$DB" --wait >/dev/null 2>&1 || { fail "cf bind-service $DB"; finish; }
cf bind-service "$APP" "$GEGEN" >/dev/null 2>&1 || { fail "cf bind-service $GEGEN"; finish; }
cf start "$APP" >/dev/null 2>&1

# Der Health Check haengt nicht an der Messung. Startet die Probe nicht, ist
# das ein anderer Befund als ein gesperrter Netzweg, und der Lauf sagt es.
check "Probe laeuft (HTTP-Health-Check unabhaengig vom Netzweg)" "running" \
  "cf curl \"/v3/apps/\$(cf app $APP --guid)/processes/web/stats\" | python3 -c 'import json,sys; print(json.load(sys.stdin)[\"resources\"][0][\"state\"].lower())'"

# Die Messung steht im Log, sobald die Instanz einmal gestartet ist; der
# Loggregator liefert sie mit etwas Verzug aus.
befunde=""
for _ in $(seq 1 12); do
  befunde=$(cf logs "$APP" --recent 2>/dev/null | sed -n 's/.*PROBE \({.*}\)$/\1/p')
  [ "$(printf '%s\n' "$befunde" | grep -c .)" -ge 2 ] && break
  sleep 5
done

# Aus dem rohen Befund nur Status und Fehlerart; Adressen bleiben im Log der
# Anwendung (siehe Kopf).
status() { # status <dienst> -> "aufgeloest=.. erreichbar=.. art=.."
  printf '%s\n' "$befunde" | python3 -c '
import json,sys
want=sys.argv[1]
for line in sys.stdin:
    try: b=json.loads(line)
    except Exception: continue
    if b.get("dienst")!=want: continue
    f=b.get("fehler","")
    art=("timeout" if "timeout" in f else "abgewiesen" if "refused" in f
         else "dns" if f.startswith("Namensaufloesung") else "-" if not f else "anders")
    print("aufgeloest=%s erreichbar=%s art=%s" % (str(b.get("aufgeloest")).lower(), str(b.get("erreichbar")).lower(), art))
    break' "$1"
}

check "erlaubt: gebundene Instanz ($ANGEBOT) erreichbar" "aufgeloest=true erreichbar=true art=-" \
  "status $DB"
check "gesperrt: Kubernetes-API auf 443 bleibt zu (keine breite Freigabe)" "aufgeloest=true erreichbar=false art=timeout" \
  "status $GEGEN"
# Bindungen mit https-uri (OpenSearch) misst die Probe zusaetzlich bis zur
# Anmeldung (cfk8s-samples: db-probe/main.go, anmeldung). Erwartet: das Zertifikat
# ist dem Container unbekannt - die CA steht nicht im Binding, eine bekannte
# Grenze des Brokers -, ohne Zugangsdaten lehnt der Dienst ab (401), mit den
# gebundenen nimmt er an (200). Erst beides zusammen belegt die Anmeldung.
# Die Probe misst im Hintergrund; ihr Befund kann nach dem Start kommen.
anmeldung=""
tls_erwartet=false
case "$ANGEBOT" in opensearch*) tls_erwartet=true ;; esac
for i in $(seq 1 12); do
  anmeldung=$(cf logs "$APP" --recent 2>/dev/null | tr -d '\r' \
    | sed -n 's/.*PROBE-TLS \({.*}\)[[:space:]]*$/\1/p' \
    | python3 -c '
import json,sys
for line in sys.stdin:
    try: b=json.loads(line)
    except Exception: continue
    if b.get("dienst")==sys.argv[1]: print(line.strip()); break' "$DB")
  [ -n "$anmeldung" ] && break
  [ "$tls_erwartet" = true ] || break
  [ "$i" -lt 12 ] && sleep 5
done
if [ -n "$anmeldung" ]; then
  tls_feld() { printf '%s\n' "$anmeldung" | python3 -c 'import json,sys; b=json.load(sys.stdin); print(b.get(sys.argv[1],""))' "$1"; }
  check "TLS: Zertifikat ohne CA aus dem Binding nicht pruefbar (bekannte Grenze)" "unbekannte-ca" "tls_feld zertifikat"
  # Ein Check fuer beide Werte: ein offener Endpunkt (200/200) darf nicht als
  # gelungene Anmeldung erscheinen.
  # fehler traegt nur eine Fehlerart (keine Adresse, keine Zugangsdaten) und
  # erklaert ein Scheitern, etwa "ohne: timeout" oder "keine-zugangsdaten".
  check "TLS: Anmeldung aus der App - ohne Zugangsdaten 401, mit den gebundenen 200" "ohne=401 mit=200" \
    'f=$(tls_feld fehler); echo "ohne=$(tls_feld ohne) mit=$(tls_feld status)${f:+ fehler=$f}"'
elif [ "$tls_erwartet" = true ]; then
  fail "TLS: Anmeldeprobe fehlt im Log" "erwartet fuer $ANGEBOT (https-uri)"
fi
# Die Policy ist das, was Calico tatsaechlich durchsetzt. Sie entsteht nur,
# solange eine App im Space laeuft - deshalb hier und nicht in verify.
asg=$(cf curl "/v3/security_groups?names=backing-services" 2>/dev/null \
  | python3 -c 'import json,sys; r=json.load(sys.stdin)["resources"]; print(r[0]["guid"] if r else "")' 2>/dev/null)
# Ohne GUID passte der Teilstring auf jede Ausgabe; das waere ein gruener
# Check ueber nichts.
if [ -z "$asg" ]; then
  fail "policy-agent hat die ASG in eine Calico-Policy uebersetzt" "ASG backing-services fehlt - make security-groups"
else
  # cf-workloads ist der Workload-Namespace des Upstreams (values.yaml.gotmpl).
  contains "policy-agent hat die ASG in eine Calico-Policy uebersetzt" "$asg" \
    "\$K -n cf-workloads get networkpolicies.projectcalico.org -o name"
fi

finish
