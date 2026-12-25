# cfk8s-platform

Entwicklungs- und Testplattform für den OSB-Broker aus
[`../osb-broker-go`](../osb-broker-go): **echtes Cloud Foundry auf kind**, plus
die Operatoren, die der Broker bedient.

Cloud Foundry selbst kommt von
[`cloudfoundry/k8s-deployment`](https://github.com/cloudfoundry/k8s-deployment) —
`cloud_controller_ng`, UAA, Diego, gorouter, credhub, loggregator, als
Helm-Charts auf drei kind-Knoten. Dieses Repo baut das nicht nach, es klont den
Upstream auf einen gepinnten Commit und ruft ihn auf. Gebaut wird hier alles
daneben: PKI für Broker-TLS, Service-Operatoren, Broker, Registrierung,
Akzeptanzprüfungen.

## Warum nicht mehr Korifi

Der Vorgänger fuhr Korifi, einen **Nachbau** der CF-API auf Kubernetes. Zwei
Gründe für den Wechsel:

- **Korifi ist upstream archiviert** (Cloud Foundry RFC 0060).
- **Der Nachbau war unvollständig, und zwar an einer Stelle, die zählt.**
  Korifis OSB-Client kennt kein `PATCH /v2/service_instances/:id`. Damit waren
  `cf update-service -c`, der Planwechsel und `cf upgrade-service` gar nicht
  prüfbar — drei Symptome einer fehlenden Methode.

Hier laufen alle drei. Belegt am 2026-09-06: ein Parameter-Update erreicht den
Broker und ändert die Ressource wirklich; ein nicht zugesagter Planwechsel wird
vom Cloud Controller mit *„The service does not support changing plans"*
abgelehnt, ohne den Broker zu fragen; und `cf upgrade-service` hebt eine Instanz
von `upgrade available: yes` auf `no`.

## Loslegen

Für den lokalen Aufbau unter Linux/amd64 müssen Docker (lokaler Unix-Socket),
kind, kubectl, Helm 4, Helmfile, CF CLI, yq, jq und crane im `PATH` liegen.
Die geprüften Versionen stehen in `versions.env`; für den Broker-Bau wird
zusätzlich Go benötigt. `make cf-up` setzt voraus, dass der Host mindestens
512 `inotify`-Instanzen pro Benutzer erlaubt (`sysctl -n fs.inotify.max_user_instances`).
Es ändert keinen Host-Wert selbst.

```
make cf-clone     # gepinnten Upstream holen
make cf-plan      # nur lokale kind-Konfiguration ansehen
make cf-node-image # lokales Image prüfen oder aus geprüftem Release bauen
make cf-up        # nur ein neuer Cluster; ein vorhandener bleibt unverändert
export CF_HOME="$HOME/.local/state/cfk8s-platform"
export KUBECONFIG="$CF_HOME/kubeconfig"
make cf-login
make deps pki
make services
make object-store      # gemeinsames SeaweedFS fuer seaweedfs-s3
cp broker/values.local.yaml.example broker/values.local.yaml   # Passwort setzen
make broker
make register
make security-groups   # sonst erreicht keine App ihren gebundenen Dienst
make verify
```

Danach, optional, die Oberfläche — erst im Cluster, dann auf dem Wirt, zuletzt
die Endpunkte (Abschnitte „Anschauen“ und „Von aussen“):

```
cp stratos/admin.local.yaml.example stratos/admin.local.yaml   # Passwort setzen
cp stratos/proxy.local.yaml.example stratos/proxy.local.yaml   # nur für den Zugang von aussen
make stratos           # braucht deps pki und ein laufendes CF (dessen CA)
make stratos-proxy     # nur für den Zugang von aussen
make host-proxy        # Wirt, root; nur für den Zugang von aussen
make stratos-cf        # CF registrieren, CA hinterlegen, als ccadmin verbinden
make stratos-k8s       # Cluster cfk8s registrieren und verbinden
make verify
```

Die Cluster `observability` und `apps` sind davon unabhängig und haben ihre
eigene Reihenfolge (Abschnitt „Messen“, [`apps/README.md`](apps/README.md)).

`CF_STATE_DIR` kann beim Aufbau auf einen anderen privaten Ordner gesetzt
werden; `CF_HOME` und `KUBECONFIG` für Folgekommandos entsprechend anpassen.
Anmeldedaten, Zertifikate und Kubeconfig nicht einchecken. Ein bestehender
Cluster wird mit `make start` gestartet oder mit `make verify` geprüft,
nicht mit `make cf-up` neu aufgebaut. `make down` ist destruktiv und fragt
in einem Terminal nach dem Clusternamen.

Die lokale Porttabelle in `cf/loopback-ports.json` speist kind und den
NodePort-Service. Der Helm-Postrenderer hält den von Istio erzeugten Service
auf `ClusterIP`; Docker veröffentlicht nur die festgelegten Loopback-Ports.
Der privilegierte Upstream-Helfer `cloud-provider-kind` bleibt aus. Der
Aufbau wartet auf die Calico-v3-API, bevor er die Netzwerkregeln installiert.

`make security-groups` ist keine Kür. Cloud Foundry schottet Anwendungen vom
Service-Netz des Clusters ab; ohne die Gruppe läuft jeder Verbindungsversuch
einer App zu ihrer Datenbank in einen `i/o timeout`. Gemessen mit
`db-probe` ([cfk8s-samples](https://github.com/cyrano-janus/cfk8s-samples)): mit Gruppe 3 ms, ohne Gruppe fünf Sekunden bis zum Timeout.
Die Test-Apps liegen in diesem eigenen Repo; `make asg-probe` und
`make live-probes` erwarten es neben diesem Repo (`../cfk8s-samples`) oder
unter dem Pfad in `SAMPLES_DIR` und nennen beim Lauf den benutzten Commit
(sofern es ein eigener Git-Checkout ist).
Die Gruppe wirkt nur, wenn der `policy-agent` sie in eine Calico-Policy
übersetzt. `make cf-up` installiert ihn, ein älterer Cluster holt ihn mit
`make cf-networking` nach. Ob der Weg wirklich offen ist und ein anderer zu
bleibt, prüft `make asg-probe` über eine echte App (FINDINGS #38).

**Unter Cilium reicht die Gruppe nicht** — dort prüft die CNI gegen die
Endpunkt-Identität des Ziel-Pods, und eine CIDR-Regel trifft die nie. Für
diesen Fall liegt in [`network/`](network/README.md) eine Umgehung, die
`make network` anwendet; unter Calico überspringt sich das Target selbst. Die
Langfassung steht in `FINDINGS.md` #32.

Zwei Prüfläufe, die verschiedene Fragen beantworten:

```
make verify       # read-only, Sekunden — läuft der Aufbau?
make cf-smoke     # Minuten — liest Cloud Foundry die Zusagen des Brokers so,
                  #           wie er sie meint?
make conformance  # Minuten — hält der Broker allein OSB 2.17 ein?
```

Dazu, ebenfalls nur lesend: `make basis-check` prüft alle CF-Apps gegen die Basis-Image-Regeln
(Standard-Stack `cflinuxfs5`; klassische Buildpacks und CNB erlaubt, Docker nur als begründete Ausnahme;
minimale Distributionen; `docs/basis-images-entwurf.md`)
und liest begründete Ausnahmen aus dem Repo der App (`docs/ausnahmen-format.md`). `make cnb-samples`
(Minuten) pusht die Beispiel-Apps aus `cfk8s-samples` mit Cloud Native Buildpacks auf den Standard-Stack
und prüft sie; static-, ruby-, php- und dotnet-hello laufen dort mit den klassischen Buildpacks, die
`make cf-buildpacks` mit anlegt (`FINDINGS.md` #39, #40).

`make help` listet alles. `make status` zeigt den Ist-Zustand.

## Anhalten und wieder starten

```
make stop            # gibt rund 6 GiB Speicher frei, verliert nichts
make start           # rund zwei Minuten
make verify-restart  # ist wirklich alles wiedergekommen?
```

**Ein paar Minuten Geduld nach `make start`.** Einzelne Komponenten und die
CF-Anwendungen brauchen Anläufe — `nfsbroker` etwa fing sich beim fünften
Neustart, eine gepushte App war nach wenigen Minuten wieder da. Wer sofort
prüft, sieht Rot, das keines ist.

**Nach einem Neustart des Wirts entscheidet eine Prüfung, welcher Fall vorliegt.**
Manchmal vergibt Docker den Knoten-Containern neue Adressen; Cilium findet die
Knoten dann nicht wieder, und keine CF-Komponente löst mehr einen Namen auf. Das
sieht aus wie Anlaufschwierigkeiten, ist aber stabil falsch und heilt **nicht**
durch Warten — gemessen acht Stunden und über 350 Neustarts lang (FINDINGS #33).
Es passiert aber **nicht** bei jedem Neustart. Welcher Fall vorliegt, sagen zwei
Befehle:

```
kubectl --context kind-cfk8s get nodes -o custom-columns=\
  'NAME:.metadata.name,IP:.status.addresses[?(@.type=="InternalIP")].address'
docker inspect -f '{{.Name}} {{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' \
  cfk8s-control-plane cfk8s-worker cfk8s-worker2
```

Weichen die Listen ab, ist `make netz-reparieren` fällig, und Warten hilft nie.
Stimmen sie überein, ist Warten genau richtig — dann steht die Plattform nach
rund 20 Minuten von selbst.

**Restart-Zähler nach einem Neustart des Wirts sind kein Befund.** Alle Pods
zeigen `Exit Code 255` / `Reason: Unknown` zur Sekunde des Herunterfahrens, und
die Zähler wachsen mit jedem Boot: Komponenten ohne Startabhängigkeit um eins,
der `cloud-controller` um rund zwanzig, weil CF die BOSH-Startreihenfolge
erwartet und auf Kubernetes alles gleichzeitig hochkommt. Dreistellige Zähler
sind nach ein paar Wochen normal. Was zählt, ist **wann** der letzte Neustart
war: liegt er in den ersten Minuten nach dem Boot, ist die Komponente gesund
(FINDINGS #33, Nachtrag).

## Aufbau

| Pfad | Was |
|---|---|
| `versions.env` | **Alle** Versionen, einschließlich des gepinnten Upstream-Commits |
| `cf/` | Der geklonte Upstream (nicht mitversioniert, per Commit gepinnt) |
| `pki/` | Plattform-CA über cert-manager, für Broker-TLS |
| `services/*/service.env` | Ein Operator ist ein Verzeichnis mit einer Datei — `URL` für ein Release-Manifest, `CHART`/`REPO` für ein Helm-Chart (OpenSearch, SeaweedFS; optional `VALUES`/`HELM_SET`) |
| `broker/` | Chart-Werte; `values.local.yaml` trägt das Passwort und bleibt lokal |
| `ops/` | Werkzeuge: Katalog abfragen, verwaiste Einträge aufräumen, Konformität, Status |
| `observability/` | Ein **zweiter** kind-Cluster mit Prometheus und Grafana, der diesen hier misst |
| `apps/` | Ein **dritter** kind-Cluster für Anwendungen, die Nutzern gehören — er überdauert `make down` |
| `stratos/` | Stratos-Oberfläche für CF und Kubernetes, davor oauth2-proxy (Descope); `admin.local.yaml` und `proxy.local.yaml` tragen Secrets und bleiben lokal |
| `verify/` | Akzeptanzprüfungen, read-only, Sekunden |
| `FINDINGS.md` | Das Messprotokoll: Beobachtung, verifizierte Ursache, Vorschlag |

## Messen

Ein **eigener** kind-Cluster daneben, nicht ein Namespace in diesem:

```
make obs-up       # Cluster, Prometheus, Grafana
make obs-scrape   # der Weg zu den Metriken des Brokers
make obs-verify   # misst er wirklich?
```

Prometheus auf <http://127.0.0.1:9090>, Grafana auf <http://127.0.0.1:3000>.

Der Grund für den eigenen Cluster steht in
[`observability/README.md`](observability/README.md) und ist kurz: `make down`
löscht diese Plattform vollständig. Ein Beobachter, der mit dem Beobachteten
stirbt, kann über Läufe hinweg nichts aussagen.

`make obs-verify` fragt Prometheus nach seinen **Zielen**, nicht nach seinen
Pods. Der Vorgänger dieses Clusters lief 25 Tage fehlerfrei und maß nichts,
weil ein ServiceMonitor auf einen Portnamen zeigte, den es nicht gab — alle
Pods grün, null Ziele, keine Fehlermeldung.

## Anschauen

Stratos zeigt Cloud Foundry und den Cluster `cfk8s` in einer Oberfläche. Es
ist ein Zusatz: nichts hängt davon ab, und `make verify` überspringt es, wenn
es fehlt.

```
cp stratos/admin.local.yaml.example stratos/admin.local.yaml   # Passwort setzen
make stratos      # braucht make deps pki
make stratos-cf   # CF-Endpunkt: registrieren, CA, als ccadmin verbinden
make stratos-k8s  # Kubernetes-Endpunkt: registrieren, mit Token verbinden
make stratos-ui   # https://localhost:5443, port-forward
```

Die Endpunkte richtet niemand in der Oberfläche ein. Von Hand registriert
fehlte dem CF-Endpunkt die CA — Stratos' CAPI-Client ignoriert „Skip SSL
validation“, und der Marketplace meldete „endpoint is unreachable“ —, und das
Token des Clusters lässt sich im Browser nicht einfügen. Die Endpunkte liegen
in SQLite auf einem Volume und überstehen einen Neustart des Pods, nicht aber
`make down` oder `make stratos-down`; danach beide Targets erneut.

Der Kubernetes-Zugang ist ein ServiceAccount mit `view` und der ClusterRole
`stratos-cluster-reader`: Stratos liest den Cluster einschließlich Knoten,
Volumes, RBAC **und Secrets** (Helm legt Releases als Secrets ab), ändern
kann es nichts. Wer durch Descope- und Stratos-Anmeldung kommt, sieht damit
alle Secrets des Clusters — eine bewusste Entscheidung, Begründung in
`stratos/stratos.yaml`.
Das Helm-Chart aus dem Stratos-Repo wird nicht benutzt, weil der Upstream es
nicht veröffentlicht und es auf veraltete Images zeigt; der Grund steht in
`versions.env` und in `stratos/stratos.yaml`.

## Von aussen

Cloud Foundry lauscht nur auf `127.0.0.1` und bleibt dabei. Der einzige Weg
von aussen ist Stratos, und nur nach Anmeldung bei Descope:

```
Internet ─443─▶ nginx (Wirt, Let's Encrypt) ─▶ 127.0.0.1:443 (Istio-Gateway)
             ─▶ Route stratos.cf.127-0-0-1.nip.io ─▶ oauth2-proxy ─▶ Stratos
                                                       │
                                                       └─ OIDC ─▶ Descope (Flow sign-in)
```

nginx reicht genau einen Namen weiter. CF-API, UAA und Apps hängen zwar am
selben Gateway, sind von aussen aber nicht erreichbar. Wer durch den Proxy
kommt, entscheidet das Descope-Projekt: Selbstregistrierung ist aus, Benutzer
werden dort angelegt. Danach meldet man sich in Stratos noch mit dem lokalen
Admin an.

**CVE-Dashboard unter `/cve/`:** Derselbe Proxy liefert hinter derselben
Descope-Anmeldung das Dashboard aus `cve-monitoring` als statische Datei
(`https://<öffentlicher Name>/cve/`, mit Schrägstrich). Es liegt in der
ConfigMap `cve-dashboard`; `make cve-dashboard CVE_DASHBOARD=<absoluter Pfad>`
schreibt sie (nur HTML mit der strikten CSP aus `cve-monitoring`), der
tägliche Lauf von `cve-monitoring` ruft das Target über
`scripts/publish-dashboard.sh` auf. Kein zweiter Dienst, kein zweiter Name,
keine zweite Descope-App. Die Struktur (Upstream, Mount) steht in
`stratos/proxy.yaml` und kommt mit `make stratos-proxy` – das rollt auch
Stratos neu aus (kurze Unterbrechung, Strategie `Recreate`); das
Cookie-Secret des Proxys bleibt, Descope-Sitzungen bleiben bestehen.
Sichtbarkeit: Jeder Benutzer im Descope-Projekt sieht das Dashboard (Repo-
Namen, offene CVEs) – anders als bei Stratos ohne zweite Anmeldung. Der
Proxy setzt keine Cache-Header; am Smartphone ggf. neu laden.

**Einmalig in Descope:** eine föderierte OIDC-App `stratos-proxy` (Client-Typ
confidential) mit der Redirect-URL `https://<öffentlicher Name>/oauth2/callback`.

**Im Cluster:**

```
cp stratos/proxy.local.yaml.example stratos/proxy.local.yaml   # Name, IP, Issuer, Client
make stratos-proxy   # rollt auch Stratos neu aus
```

**Auf dem Wirt** (root, fragt nach dem sudo-Passwort). Der A-Eintrag des
Namens muss auf `listen_ip` zeigen; das Skript prüft es, bevor es certbot
fragt.

```
make host-proxy   # nginx, Zertifikat per HTTP-01, Erneuerung mit Reload
```

nginx bindet an die öffentliche Adresse, nicht an alle: kind hält
`127.0.0.1:80` und `:443`. Fremde Namen und die blanke IP weist nginx ab
(444 bzw. abgebrochener Handshake); nach innen geht nur der Name der
Stratos-Route.

**Firewall, zweimal.** Die Netzwerk-Firewall im ZapX-Panel steht ab Werk auf
ACCEPT. Sie ist die eigentliche Grenze, weil Docker veröffentlichte Ports an
ufw vorbei in iptables einträgt. kind bindet hier zwar nur an `127.0.0.1`,
aber jeder spätere `docker run -p` ohne Adresse wäre sonst offen.

- ZapX-Panel, Netzwerk-Firewall: 22 (möglichst nur von der eigenen IP), 80
  und 443 annehmen, alles andere verwerfen.
- Auf dem Wirt dasselbe noch einmal mit ufw. **Noch nicht eingeschaltet und
  nicht erprobt:** ufw setzt die FORWARD-Kette auf DROP, durch die der
  Verkehr der kind-Knoten läuft. Ob kind und die Pods danach noch nach aussen
  kommen (oauth2-proxy braucht Descope), ist vorher zu prüfen. `make
  host-proxy` fasst ufw deshalb nicht an.

  ```
  sudo ufw default deny incoming && sudo ufw default allow outgoing
  sudo ufw allow 22/tcp && sudo ufw allow 'Nginx Full'
  sudo ufw enable   # danach: make verify
  ```

`make verify` prüft, dass der Proxy ohne Anmeldung zu Descope weiterleitet
statt zu Stratos.

## Was hier belegt wird — und was nicht

**Belegt ist der Protokollvertrag.** `cloud_controller_ng` hier ist dieselbe
Software wie auf einem Zielsystem; ein Befund über das OSB-Verhalten überträgt
sich.

**Nicht belegt ist der Betrieb.** Der Broker liegt hier im selben Cluster wie
CF, auf einem Zielsystem läuft er getrennt. Ziel-Namespace, Vertrauensanker und
Netzweg bleiben offen — siehe [FINDINGS.md](FINDINGS.md) #30 und #31 und
[CLAUDE.md](CLAUDE.md).

## Stand

Der aktive lokale Aufbau verwendet `k8s-deployment` v0.26.0 mit Kubernetes
1.36.7 und Calico als CNI. Die API, eine HTTPS-App-Route, `make verify` und
der PostgreSQL-Smoke-Test wurden auf dem laufenden Aufbau nachgewiesen.

**Stand 2026-12-01, Stratos von aussen.** Stratos ist unter dem öffentlichen Namen aus `stratos/proxy.local.yaml` (`public_host`) erreichbar: nginx auf dem Wirt
(Let's Encrypt bis 2027-03-01), davor oauth2-proxy mit Descope (Projekt
`stratos`, App `stratos-proxy`, Flow `sign-in`), dahinter der lokale
Stratos-Admin. Anmeldung über Google bei Descope und Weiterreichen an Stratos
sind von aussen nachgewiesen; CF bleibt auf Loopback, fremde Namen weist nginx
ab. CF registriert Stratos bei der Anmeldung selbst (`AUTO_REG_CF_URL`); am
2026-12-02 von aussen nachgewiesen — nach dem Login steht CF in Stratos. Die Descope-App `cf-uaa` bleibt für eine
spätere cf-CLI-Anmeldung liegen, ist aber an nichts angeschlossen.

**Historischer Stand 2026-11-22.** `kind-deployment` v0.24.0, Calico als CNI, CloudNativePG
1.30.2; die Tags der PostgreSQL-Images 17/18/19 stehen in `versions.env`,
`make broker-images` reicht sie als Chart-Werte an den Broker durch
(FINDINGS #37). `make verify`, `make conformance` und `make cf-smoke` laufen
ohne Fehlschlag. Daneben der Cluster `observability` (Prometheus, Grafana,
`make obs-verify`) und der Anwendungs-Cluster `apps` (`make apps-mandant`),
zurzeit ohne Mandanten.

**Offen**, ohne Reihenfolge:

| Punkt | Woran es hängt |
|---|---|
| Logs und Traces im Observability-Cluster | Loki braucht einen Sammler davor, die CF-Logs kommen über einen Syslog-Drain. Der Upstream-RFC „Provide CF Platform Logs over Otel" ist in Abstimmung — abwarten, statt den Weg selbst zu erfinden |
| Metriken der CF-Komponenten selbst | Prometheus misst heute den Broker, nicht Cloud Controller, Diego oder Gorouter |
| Vertrauensanker hier prüfbar machen | `skip_cert_verify: false` und die Plattform-CA in den Trust-Store der Cloud-Controller-Pods (FINDINGS #31) |
| Buildpack-Rauchtest | fehlt; auf echtem CF läuft Staging anders als auf der Vorgängerplattform |
| `apps`: TLS am Ingress, Grenzen je Mandant | Im Betrieb das Erste, was dazukommt; heute keine ResourceQuota, das Anmeldetoken geht im Klartext über das Docker-Netz |
| Stratos: CF verbinden ohne Abtippen | `ccadmin`-Passwort ist nicht abtippbar; Vorschlag: CF-Benutzer `admin` mit dem Stratos-Passwort, damit Stratos nach dem Login selbst verbindet — Rechte (voll oder nur Org) offen |
| Stratos: Kubernetes-Endpunkt verbinden | Token (JWT) ist nicht abtippbar, Stratos kann K8s nicht selbst registrieren; Weg hängt davon ab, wo der Browser läuft |
| ZapX-Panel-Firewall | steht ab Werk auf ACCEPT; 22/80/443 annehmen, Rest verwerfen — nur im Panel möglich |
| ufw auf dem Wirt | nicht eingeschaltet: FORWARD auf DROP könnte kind treffen, vorher erproben |
| Unbekanntes Google-Konto am Flow `sign-in` | sollte abgewiesen werden (reine Anmelde-Aktionen), nicht getestet |
| `nfsbroker` fängt sich nach einem Neustart nicht | ohne Folge, hier nicht gebraucht (FINDINGS #33) |
