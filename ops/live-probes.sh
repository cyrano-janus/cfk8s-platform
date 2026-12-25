#!/usr/bin/env bash
# Funktioniert der Dienst - nicht nur der Netzweg? Aufruf ueber
# `make live-probes` (Minuten: legt je Dienst eine echte Instanz an).
#
# ABGRENZUNG
#
# asg-probe misst, ob eine App ihren Dienst ERREICHT. Diese Probe misst, ob sie
# ihn BENUTZEN kann: Anmeldung und SQL bei PostgreSQL (dazu die
# vector-Erweiterung bei pgvector), eine Nachricht hin und zurueck bei RabbitMQ,
# den Cluster-Status bei OpenSearch, ein Objekt hin und zurueck bei S3. Das Programm steht in
# service-live-probes aus cfk8s-samples; je Dienst laeuft es als eigene App.
#
# ABLAUF JE DIENST
#
# Instanz anlegen, App pushen, binden, starten, auf die erste Pruefzeile warten,
# alles wieder abraeumen. Nacheinander, damit nie fuenf Instanzen zugleich
# Speicher belegen. Auswahl: LIVE_PROBES="postgresql pgvector rabbitmq opensearch s3".
#
# TLS UND DIE CA
#
# Die Probe prueft Zertifikate vollstaendig (PostgreSQL verify-full,
# OpenSearch mit Kette und Hostname). Der Broker gibt die CA nicht ins Binding
# (bekannte Grenze, docs/de/known-issues.md im Broker). Das Skript holt deshalb
# das CA-Secret der Instanz (fester Name <cluster>-ca) und reicht daraus NUR das
# oeffentliche Zertifikat ca.crt als PROBE_CA_CERT_PEM an die App weiter.
# kubectl laedt dabei das ganze Secret in den Prozess; ausgegeben oder
# weitergegeben wird nur ca.crt. Damit misst die Probe, was eine App mit korrekt
# hinterlegter CA erlebt.
#
# BEWUSSTE SCHALTER
#
# - rabbitmq: der Broker bindet auf dieser Plattform Klartext-AMQP (uri
#   amqp://). Ohne PROBE_RABBITMQ_ALLOW_PLAINTEXT=true meldet die Probe
#   plaintext_refused; der Schalter gilt nur fuer private Adressen.
# - s3: der Broker bindet den Filer clusterintern ueber http://
#   (seaweedfs-s3). Ohne PROBE_S3_ALLOW_PLAINTEXT=true meldet die Probe
#   plaintext_refused; der Schalter gilt nur fuer private Adressen. Setzt das
#   gemeinsame SeaweedFS voraus (make services object-store).
# - opensearch: Plan dev hat einen Knoten; sobald ein Index Replikate
#   verlangt, steht der Cluster auf yellow (beobachtet 2026-12-11; frisch
#   angelegt meldet er green). PROBE_OPENSEARCH_ACCEPT_YELLOW=true.
#
# WAS NICHT AUSGEGEBEN WIRD
#
# Keine Binding-Werte und kein Zertifikat. Aus der Pruefzeile werden nur
# outcome, category und detail gezeigt.
set -uo pipefail
cd "$(dirname "$0")/.." && set -a && . versions.env && set +a && . verify/lib.sh
SPACE="${LIVE_PROBES_SPACE:-live-probes}"
AUSWAHL="${LIVE_PROBES:-postgresql pgvector rabbitmq opensearch s3}"
# Die Test-Apps liegen seit 2026-12-17 im eigenen Repo cfk8s-samples,
# standardmaessig neben diesem Repo; SAMPLES_DIR ueberschreibt den Pfad
# (ein relativer Pfad gilt ab dem Wurzelverzeichnis dieses Repos).
SAMPLES_DIR="${SAMPLES_DIR:-../cfk8s-samples}"
[ -d "$SAMPLES_DIR/service-live-probes" ] || { fail "Test-App fehlt: $SAMPLES_DIR/service-live-probes" \
  "git clone https://github.com/cyrano-janus/cfk8s-samples.git ../cfk8s-samples oder SAMPLES_DIR setzen"; finish; }
SRC="$SAMPLES_DIR/service-live-probes"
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
NS=osb-instances

aktuell_app=""; aktuell_inst=""
abraeumen() {
  [ -n "$aktuell_app" ] && { cf delete "$aktuell_app" -f >/dev/null 2>&1 \
    || fail "Aufraeumen: cf delete $aktuell_app" "App von Hand loeschen"; }
  [ -n "$aktuell_inst" ] && { cf delete-service "$aktuell_inst" -f --wait >/dev/null 2>&1 \
    || fail "Aufraeumen: cf delete-service $aktuell_inst" "Instanz samt PVC bleibt stehen - von Hand loeschen"; }
  aktuell_app=""; aktuell_inst=""
}
zurueck() {
  abraeumen
  cf target -o "$CF_ORG" -s "$CF_SPACE" >/dev/null 2>&1
}
trap zurueck EXIT

# dienst -> angebot plan manifest app
plan_fuer() {
  case "$1" in
    postgresql) echo "cnpg-postgresql small manifest-postgresql.yml live-probe-postgresql" ;;
    pgvector)   echo "cnpg-pgvector small manifest-pgvector.yml live-probe-pgvector" ;;
    rabbitmq)   echo "rabbitmq-cluster dev manifest-rabbitmq.yml live-probe-rabbitmq" ;;
    opensearch) echo "opensearch-cluster dev manifest-opensearch.yml live-probe-opensearch" ;;
    s3)         echo "seaweedfs-s3 standard manifest-s3.yml live-probe-s3" ;;
    *) return 1 ;;
  esac
}

# Oeffentliches CA-Zertifikat der Instanz (PEM) auf stdout, sonst leer.
# CNPG und der OpenSearch-Operator legen die CA unter <cluster>-ca ab.
ca_fuer() { # ca_fuer <dienst> <cluster-name>
  case "$1" in
    postgresql|pgvector|opensearch) ;;
    *) return 0 ;;
  esac
  $K -n "$NS" get secret "$2-ca" -o jsonpath='{.data.ca\.crt}' 2>/dev/null | base64 -d 2>/dev/null
}

# Pruefzeilen der App, je Zeile "OUTCOME category detail" (ohne Ziele und
# Zugangsdaten). Gewertet wird das erste PASS im Wartefenster: die erste
# Pruefung laeuft sofort beim Start und kann an einer noch nicht
# nachgezogenen Netzregel scheitern. Kommt kein PASS, zaehlt die letzte Zeile.
befunde() { # befunde <app>
  cf logs "$1" --recent 2>/dev/null | tr -d '\r' \
    | sed -n 's/.*PROBE \(PASS\|FAIL\|NOT_CONFIGURED\|FATAL\) \({.*}\)[[:space:]]*$/\2/p' \
    | python3 -c '
import json,sys
for line in sys.stdin:
    try: b=json.loads(line)
    except Exception: continue
    print(b.get("outcome",""), b.get("category",""), b.get("detail",""))'
}

echo "Live-Probes (Minuten): $AUSWAHL"
cf target >/dev/null 2>&1 || { fail "keine CF-Sitzung" "vorher: make cf-login"; finish; }
cf create-space "$SPACE" -o "$CF_ORG" >/dev/null 2>&1
cf target -o "$CF_ORG" -s "$SPACE" >/dev/null || { fail "Space $SPACE nicht erreichbar"; finish; }

( cd "$SRC" && CGO_ENABLED=0 GOOS=linux GOARCH=amd64 go build -o dist/service-live-probe . ) \
  || { fail "service-live-probe bauen" "go build schlug fehl"; finish; }

for dienst in $AUSWAHL; do
  p=$(plan_fuer "$dienst") || { fail "unbekannter Dienst: $dienst"; continue; }
  set -- $p
  angebot=$1 plan=$2 manifest=$3 app=$4
  inst="lp-$dienst"
  aktuell_app="$app"; aktuell_inst="$inst"
  # Altbestand eines abgebrochenen Laufs: cf create-service naehme eine
  # vorhandene gleichnamige Instanz sonst stillschweigend an.
  abraeumen
  aktuell_app="$app"; aktuell_inst="$inst"

  if ! cf create-service "$angebot" "$plan" "$inst" --wait >/dev/null 2>&1; then
    hinweis=""; [ "$dienst" = s3 ] && hinweis="SeaweedFS da? make services object-store"
    fail "$dienst: cf create-service $angebot $plan" ${hinweis:+"$hinweis"}; abraeumen; continue
  fi
  cluster="osb-$(cf service "$inst" --guid 2>/dev/null)"
  ca=$(ca_fuer "$dienst" "$cluster")

  # Gebunden wird ohne --binding-name; der Name in VCAP_SERVICES ist dann der
  # der Instanz.
  if ! cf push -f "$SRC/$manifest" -p "$SRC/dist" --var binding_name="$inst" --no-route --no-start >/dev/null 2>&1; then
    fail "$dienst: cf push $app"; abraeumen; continue
  fi
  cf bind-service "$app" "$inst" --wait >/dev/null 2>&1 || { fail "$dienst: cf bind-service"; abraeumen; continue; }
  case "$dienst" in
    postgresql|pgvector|opensearch)
      if [ -z "$ca" ]; then fail "$dienst: CA-Zertifikat der Instanz nicht gefunden"; abraeumen; continue; fi
      cf set-env "$app" PROBE_CA_CERT_PEM "$ca" >/dev/null 2>&1 \
        || { fail "$dienst: cf set-env PROBE_CA_CERT_PEM"; abraeumen; continue; } ;;
  esac
  schalter=""
  [ "$dienst" = rabbitmq ] && schalter=PROBE_RABBITMQ_ALLOW_PLAINTEXT
  [ "$dienst" = opensearch ] && schalter=PROBE_OPENSEARCH_ACCEPT_YELLOW
  [ "$dienst" = s3 ] && schalter=PROBE_S3_ALLOW_PLAINTEXT
  if [ -n "$schalter" ] && ! cf set-env "$app" "$schalter" true >/dev/null 2>&1; then
    fail "$dienst: cf set-env $schalter"; abraeumen; continue
  fi
  cf start "$app" >/dev/null 2>&1 || { fail "$dienst: cf start $app"; abraeumen; continue; }

  erwartet="PASS ok"
  [ "$dienst" = pgvector ] && erwartet="PASS ok select_42=ok pgvector=ok"
  b=""
  for i in $(seq 1 18); do
    alle=$(befunde "$app")
    b=$(printf '%s\n' "$alle" | grep -m1 '^PASS ' || true)
    [ -n "$b" ] && break
    b=$(printf '%s\n' "$alle" | tail -1)
    [ "$i" -lt 18 ] && sleep 5
  done
  # Der Befund wird als Variable ausgewertet, nie als Text in eval (check).
  if [ "$dienst" = pgvector ]; then
    check "$dienst: Dienst benutzbar aus der App ($angebot $plan)" "$erwartet" 'printf "%s\n" "$b"'
  else
    # Das detail ist dienstspezifisch (etwa select_42=ok); gefordert ist PASS/ok.
    check "$dienst: Dienst benutzbar aus der App ($angebot $plan)" "$erwartet" 'printf "%s\n" "$b" | cut -d" " -f1,2'
  fi
  [ -n "$b" ] && echo "        Befund: $b"
  abraeumen
done
finish
