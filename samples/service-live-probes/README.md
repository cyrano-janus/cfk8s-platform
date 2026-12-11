# service-live-probes

Vier dauerhaft laufende CF-Test-Apps fuer PostgreSQL, PostgreSQL mit
pgvector, RabbitMQ und OpenSearch. Alle vier laufen mit demselben Go-Programm (`service-live-probe`);
`PROBE_SERVICE` legt fest, welcher Dienst geprueft wird. Jede App prueft
**ihre** Bindung beim Start und danach periodisch. Das Ergebnis jeder
Pruefung steht als eine Zeile in `cf logs`:

```
PROBE PASS {"probe":"service-live-probe","service":"postgresql","outcome":"PASS","category":"ok","detail":"select_42=ok","duration_ms":12,"check":3,"time":"...","last_success":"..."}
PROBE FAIL {"probe":"service-live-probe","service":"rabbitmq","outcome":"FAIL","category":"plaintext_refused","detail":"binding_is_plain_amqp",...}
PROBE NOT_CONFIGURED {"probe":"service-live-probe","service":"opensearch","outcome":"NOT_CONFIGURED","category":"not_configured","detail":"binding_not_found",...}
```

Abgrenzung zu `samples/db-probe`: db-probe misst bewusst nur den Netzweg
(TCP). Diese Apps pruefen den Dienst selbst (Anmeldung, SQL, Nachrichtenfluss,
Cluster-Status). Konventionen wie bei db-probe: lokal bauen, mit
`binary_buildpack` pushen, und `/healthz` haengt nie vom Pruefergebnis ab.

## Was geprueft wird

| Dienst | Echte Pruefung | Besteht nur, wenn |
|---|---|---|
| `postgresql` | TLS-Verbindung (verify-full), Anmeldung, `SELECT 42`; optional pgvector (nur lesend: Erweiterung vorhanden, `'[1,2,3]'::vector <-> '[1,2,5]'::vector` = 2) | Ergebnis 42 (und ggf. pgvector ok) |
| `rabbitmq` | amqps-Verbindung, servergenannte exklusive auto-delete Queue, Nachricht mit Zufalls-Nonce, Publisher Confirm, dieselbe Nachricht konsumieren und vergleichen, Queue loeschen | Broker-Ack, Nonce zurueckgelesen, Queue geloescht |
| `opensearch` | HTTPS mit Basic Auth: `GET /`, `GET /_cluster/health` | beide 200; `version.number` vorhanden; Status `green` (oder `yellow` nur mit `PROBE_OPENSEARCH_ACCEPT_YELLOW=true`); `red` faellt immer durch |

Es gibt keine Schreibzugriffe ausser der fluechtigen RabbitMQ-Testqueue und
keinen HTTP-Endpunkt, der eine Pruefung ausloest oder etwas veraendert.

## Dateien

```
go.mod                    Modul, Go 1.26.10, pgx v5.7.6, amqp091-go v1.10.0
main.go                   Start, -once, HTTP-Server
runner.go                 Zyklus, Frist, keine Ueberlappung, Zustand, /healthz /readyz /status, Log
config.go                 Umgebung, Bindungsauswahl, CA-Override
probe.go                  Fehlerkategorien, TLS-Grundkonfiguration
postgres.go rabbitmq.go opensearch.go   die drei Pruefungen
*_test.go                 Verhaltenstests (nur lokal, nur synthetische Daten)
manifest-postgresql.yml manifest-rabbitmq.yml manifest-opensearch.yml
manifest-pgvector.yml     wie manifest-postgresql.yml, aber PROBE_PGVECTOR=true
```

## Bauen und testen (lokal)

```sh
cd samples/service-live-probes
go mod tidy                 # einmalig: schreibt go.sum und indirekte Abhaengigkeiten (braucht Netz)
gofmt -l .                  # erwartet: keine Ausgabe
go vet ./...
go test -count=1 ./...
go test -count=1 -race ./...
CGO_ENABLED=0 GOOS=linux GOARCH=amd64 go build -trimpath -o dist/service-live-probe .
```

`dist/` ist per `.gitignore` (`samples/*/dist/`) ausgeschlossen. Alle vier
Manifeste pushen dasselbe `dist/`.

## Pushen und binden (Beispiel PostgreSQL)

Platzhalter: `<BINDING_NAME>` ist der Name, unter dem die Bindung in
`VCAP_SERVICES` erscheint (der Bindungsname, wenn einer vergeben wurde, sonst
der Name der Service-Instanz). `<SERVICE_INSTANCE>` ist die vorhandene
Instanz.

```sh
cf push -f manifest-postgresql.yml --var binding_name=<BINDING_NAME> --no-start
cf bind-service live-probe-postgresql <SERVICE_INSTANCE> --binding-name <BINDING_NAME>
cf start live-probe-postgresql
cf logs live-probe-postgresql | grep 'PROBE '
```

Fuer RabbitMQ und OpenSearch entsprechend mit `manifest-rabbitmq.yml` /
`live-probe-rabbitmq` und `manifest-opensearch.yml` / `live-probe-opensearch`.
Fuer pgvector gibt es eine vierte App mit `manifest-pgvector.yml` /
`live-probe-pgvector` (siehe unten). Ob `--binding-name` auf dieser Plattform unterstuetzt wird, ist hier nicht
geprueft (bitte pruefen); sonst ohne die Option binden und den Namen der
Instanz als `binding_name` verwenden.

Auf dieser Plattform erledigt `make live-probes` (ops/live-probes.sh) das fuer
alle vier Dienste: je Dienst Instanz anlegen, App pushen, binden, CA setzen,
auf die erste Pruefzeile warten, alles abraeumen. Der Broker gibt die CA nicht
ins Binding; das Skript liest das oeffentliche CA-Zertifikat der Instanz aus
dem Cluster und setzt es als `PROBE_CA_CERT_PEM`. Fuer RabbitMQ (Klartext-AMQP)
und OpenSearch `dev` (ein Knoten, ggf. yellow) setzt es die Schalter unten.
Stand 2026-12-11: alle vier PASS.

### pgvector (vierte App)

`manifest-pgvector.yml` pusht dasselbe Binary aus `dist/` mit
`PROBE_SERVICE=postgresql` und `PROBE_PGVECTOR=true` als App
`live-probe-pgvector` (binary_buildpack, keine Route). Sie wird an eine
**eigene** Instanz des Angebots `cnpg-pgvector` gebunden, nicht an die
Instanz von `live-probe-postgresql`. `<PGVECTOR_INSTANCE>` und
`<PGVECTOR_BINDING_NAME>` sind Platzhalter (Angebots-/Planname bitte mit
`cf marketplace` pruefen):

```sh
cf push -f manifest-pgvector.yml --var binding_name=<PGVECTOR_BINDING_NAME> --no-start
cf bind-service live-probe-pgvector <PGVECTOR_INSTANCE> --binding-name <PGVECTOR_BINDING_NAME>
cf start live-probe-pgvector
cf logs live-probe-pgvector | grep 'PROBE '
```

Gruen ist diese App nur mit `detail` = `select_42=ok pgvector=ok`. Ein
erfolgreiches `SELECT 42` allein reicht nicht: fehlt die Erweiterung, meldet
sie `FAIL pgvector_unavailable` (`extension_not_installed`,
`vector_query_failed` oder `vector_distance_mismatch`). Die pgvector-Pruefung
ist rein lesend und deterministisch: sie prueft `pg_extension` auf `vector`
und rechnet `'[1,2,3]'::vector <-> '[1,2,5]'::vector` = 2. Sie legt weder die
Erweiterung (`CREATE EXTENSION`) noch Tabellen an; die Erweiterung muss in der
Instanz bereits vorhanden sein.

Einmalpruefung als Task (Exit 0 nur bei PASS; Task-Unterstuetzung auf dieser
Plattform bitte pruefen):

```sh
cf run-task live-probe-postgresql --command "./service-live-probe -once" --name live-probe-once
cf tasks live-probe-postgresql
cf logs live-probe-postgresql --recent | grep 'PROBE '
```

Die Apps haben keine Route; `/readyz` und `/status` sind nur im Container
erreichbar. Massgeblich fuer Betreiber ist das Log.

## Konfiguration

| Variable | Pflicht | Bedeutung |
|---|---|---|
| `PROBE_SERVICE` | ja | `postgresql`, `rabbitmq` oder `opensearch`. Andere Werte: Prozess endet (`PROBE FATAL`, Exit 2). |
| `PROBE_BINDING_NAME` | ja | Exakter `name` der Bindung in `VCAP_SERVICES`. Keine Teil-, Gross/Klein- oder Label-Suche, kein Rueckfall auf "die einzige Bindung". Fehlt sie: `NOT_CONFIGURED`. Kommt der Name mehrfach vor: `binding_ambiguous`. Feldnamen (`name`, `credentials`) gelten exakt. Enthaelt irgendein Objekt in `VCAP_SERVICES` einen Schluessel doppelt (Gruppe, `name`, `credentials`, Credential-Feld, auf jeder Tiefe): `config_invalid` / `vcap_services_duplicate_key`. |
| `PROBE_INTERVAL` | nein | Go-Dauer, Standard `60s`, Grenzen 15s bis 1h (wird hineingezogen und beim Start gemeldet). |
| `PROBE_TIMEOUT` | nein | Frist je Pruefung, Standard `10s`, Grenzen 1s bis 30s, hoechstens halbes Intervall. |
| `PROBE_CA_CERT_PEM` | nein | Vertraute CA(s) als PEM-Text. **Ersetzt** den System-Trust. |
| `PROBE_CA_CERT_FILE` | nein | Dasselbe als Dateipfad (mit `dist/` gepusht oder eingehaengt). Beide CA-Variablen zugleich: `config_invalid`. |
| `PROBE_PGVECTOR` | nein | `true`: zusaetzlich pgvector pruefen. Nur `true`/`false`/leer. |
| `PROBE_RABBITMQ_ALLOW_PLAINTEXT` | nein | `true`: **nur fuer Tests** Klartext-AMQP zulassen, nur zu privaten/Loopback-Adressen. |
| `PROBE_OPENSEARCH_ACCEPT_YELLOW` | nein | `true`: Cluster-Status `yellow` gilt als bestanden. |

Schalter akzeptieren nur `true`, `false` oder leer; alles andere ist
`config_invalid`. Fehler bei Bindung, CA oder Schaltern beenden die App nicht;
sie werden bei jeder Pruefung erneut als `FAIL`/`NOT_CONFIGURED` gemeldet.

### Erwartete Felder in den Credentials

| Dienst | Felder |
|---|---|
| `postgresql` | `fqdn-uri`, sonst `uri`: `postgres[ql]://user:password@host:port/database`. Alles fehlt -> `config_invalid`. Query-Parameter (auch `sslmode`, `host=`) werden verworfen; TLS mit voller Pruefung gilt immer. `fqdn-uri` hat Vorrang (FINDINGS #5); ist sie kaputt, wird nicht auf `uri` ausgewichen. |
| `rabbitmq` | `uri` (`amqps://` = TLS, `amqp://` = Klartext) **oder** `host`, `port`, `username`, `password`, optional `vhost`. Ohne `uri` sagt die Bindung nichts ueber TLS und gilt als Klartext. Kein Port wird geraten. |
| `opensearch` | `uri` mit `https://`, dazu `username`/`password` und/oder userinfo in der URI. Stehen beide da (so bindet der Broker), muessen sie uebereinstimmen, sonst `credentials_ambiguous`. `http://` wird abgelehnt. |

Die vorhandene RabbitMQ-Bindung liefert nach bisherigem Stand nur AMQP ohne
TLS. Die Probe meldet dafuer `FAIL plaintext_refused` - das ist gewollt. Zum
Testen ausdruecklich und zeitweise:

```sh
cf set-env live-probe-rabbitmq PROBE_RABBITMQ_ALLOW_PLAINTEXT true
cf restart live-probe-rabbitmq
```

Ein erneuter `cf push` mit dem Manifest setzt den Wert wieder auf `"false"`.
Auch mit Opt-in loest die Probe den Host auf und verbindet nur, wenn **jede**
Adresse privat (RFC 1918 / ULA) oder Loopback ist; sonst `plaintext_refused`.
Ein `PASS` mit Opt-in beweist den Nachrichtenfluss, aber keinen
verschluesselten Transport.

## Endpunkte (nur GET/HEAD; andere Methoden 405, andere Pfade 404)

| Pfad | Verhalten |
|---|---|
| `/healthz` | Immer 200, solange der Prozess lebt. CF-Health-Check. |
| `/readyz` | 200 nur, wenn die **letzte** Pruefung PASS war und ihr Alter (monoton gemessen, nie negativ) hoechstens `2 x Intervall + Frist` betraegt; sonst 503 (auch vor der ersten Pruefung, bei FAIL, NOT_CONFIGURED oder veraltetem PASS). |
| `/status` | JSON: `state` (PENDING/PASS/FAIL/NOT_CONFIGURED), `ready`, `category`, `detail`, `checked_at`, `last_success_at`, `duration_ms`, `checks_total`, `consecutive_failures`, `skipped_overlaps`, Intervall, Frist, Veraltungsgrenze. |

## Kategorien

`ok`, `pending`, `not_configured`, `config_invalid`, `binding_ambiguous`,
`plaintext_refused`, `dns`, `connect`, `timeout`, `tls`, `auth`,
`unexpected_result`, `cluster_unhealthy`, `pgvector_unavailable`,
`protocol`, `internal`.

`detail` enthaelt nur feste Werte aus dem Programm (z.B. `missing_field=uri`,
`root:http_401`, `cluster_status=yellow`). Ausgeschlossen sind in Log, `/status`
und Fehlertexten: Hosts, Ports, URIs, Benutzernamen, Passwoerter,
Antwortkoerper und rohe Treiber-Fehlermeldungen. Der Name der Bindung wird
ebenfalls nicht ausgegeben.

## Ablauf und Grenzen

- Erste Pruefung sofort beim Start, danach alle `PROBE_INTERVAL`.
- Jede Pruefung ist durch `PROBE_TIMEOUT` begrenzt. RabbitMQ schliesst bei
  Fristablauf die Verbindung hart, PostgreSQL und OpenSearch brechen ueber den
  Kontext ab.
- Pruefungen ueberlappen nie. Haengt eine ueber ihre Frist hinaus, wird sie als
  `timeout` verbucht, und folgende Zyklen werden als `PROBE SKIP` geloggt, bis
  sie zurueckkehrt. Ein Erfolg, der erst mit oder nach Fristablauf bzw.
  Abbruch eintrifft, zaehlt nie als PASS.
- Exit-Codes: `-once` 0 = PASS, 1 = jedes andere Ergebnis; 2 = ungueltige
  Startkonfiguration (`PROBE_SERVICE`, Zeiten, `PORT`) oder ungueltige
  Kommandozeile (`PROBE FATAL` mit `invalid_arguments` bzw.
  `unexpected_arguments`; die Argumente selbst werden nie ausgegeben).
  `-h`/`-help`: fester Hilfetext, Exit 0.

## Was die Tests beweisen und was nicht

`go test` laeuft rein lokal mit synthetischen Daten und `httptest`-Servern. Es
beweist:

- HTTP-Verhalten: `/healthz` immer 200; `/readyz` 503 vor der ersten Pruefung,
  bei FAIL, NOT_CONFIGURED und veraltetem PASS; keine schreibenden oder
  ausloesenden Endpunkte.
- Frist und keine Ueberlappung, auch wenn eine Pruefung ihre Frist ignoriert;
  Panics werden abgefangen; ein gleichzeitig mit Fristablauf/Abbruch
  empfangener Erfolg wird als `timeout` verbucht (deterministisch per
  Test-Hook); zurueckgestellte Uhr macht nicht bereit.
- Exakte Bindungsauswahl, Abbruch bei Mehrdeutigkeit, Ablehnung kaputter
  Eingaben und doppelter JSON-Schluessel, strikte Schalter, CA-Override.
- Kommandozeile: unbekannte Flags, ungueltige Werte und Positionsargumente
  erscheinen nicht in der Ausgabe.
- Keine Preisgabe von Zugangsdaten, Zielen oder Antwortkoerpern in Log,
  `/status` und Fehlertexten.
- OpenSearch-Pruefung gegen lokales HTTPS: Erfolg mit vertrauter CA, `tls` mit
  fremder CA und mit System-Trust, `auth` bei 401, Redirects werden nicht
  verfolgt, Statusregeln green/yellow/red, nur die zwei GETs.
- PostgreSQL: Die Konfiguration erzwingt verifiziertes TLS ohne Fallbacks,
  gleich welches `sslmode` in URI oder `PGSSLMODE` steht.
- RabbitMQ: TLS-Pruefung gegen lokalen TLS-Server (fremde CA -> `tls`),
  Klartext nur mit Opt-in und nur zu privaten Adressen; Abbruch schliesst die
  rohe TCP-Verbindung eines haengenden TLS-Verbindungsaufbaus (lokaler
  TLS-Server, der nie antwortet).

Die Tests beweisen **nicht**: eine echte PostgreSQL-Anmeldung und `SELECT 42`,
pgvector, einen echten AMQP-Durchlauf mit Confirm, Staging mit
`binary_buildpack`, den HTTP-Health-Check ohne Route, Netzregeln/ASGs auf der
Plattform oder das tatsaechliche Credential-Layout der Broker-Bindungen.
Belegt ist das erst durch **`PROBE PASS`-Zeilen der laufenden App in
`cf logs`** (bzw. `SUCCEEDED` eines `-once`-Tasks in `cf tasks`). Ein
`PROBE FAIL` zeigt mit `category`, auf welcher Ebene es scheitert.

## Offene Punkte (bitte pruefen)

Geklaert auf kind-cfk8s (2026-12-11, `make live-probes`):
- RabbitMQ bindet `uri` mit `amqp://` (Klartext); die Probe braucht dort
  `PROBE_RABBITMQ_ALLOW_PLAINTEXT=true`.
- HTTP-Health-Check ohne Route funktioniert. Gebunden wird ohne
  `--binding-name`, der Name in `VCAP_SERVICES` ist dann der Instanzname.
- Die Dienstzertifikate stammen von je einer eigenen CA der Instanz (CNPG:
  Secret `<cluster>-ca`), nicht im System-Trust; `PROBE_CA_CERT_PEM` ist noetig.

Weiter offen:
- `cf bind-service --binding-name` und `cf run-task` (-once) sind hier nicht
  verifiziert.
