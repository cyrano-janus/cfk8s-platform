# Entwurf: Basis-Images und Build-Weg (Stack, CNB, minimale Distributionen)

**Fassung 2, 2026-12-20** – nach Review Claude Fable („tragfähig mit Änderungen“, 3 blockierende Befunde zu
Stack-Umstellung und Ausnahmeformat, eingearbeitet); Nachprüfung „tragfähig“, Hinweise N1–N5 eingearbeitet.
Fassung 1: erster Entwurf. Entscheidungen des Nutzers
vom 2026-12-20 unten als „Vorgaben“; offene Punkte als E1–E10 (ohne E9, um Verwechslung mit
`cve-monitoring` E9 zu vermeiden). Umsetzung erst nach Freigabe, in Stufen je
eigener PR.

## Vorgaben (Nutzer, 2026-12-20)

1. **CF auf den neuesten Stack:** `cflinuxfs5` (Ubuntu 24.04) wird Standard; `cflinuxfs4` (Ubuntu 22.04) bleibt
   installiert, aber nur für begründete Ausnahmen.
2. **CNB vorrangig – in CF und auf Kubernetes** (für CF geändert, siehe 5): CF-Apps per `cf push --lifecycle cnb`; eigene Images, die direkt
   auf Kubernetes laufen, per Cloud Native Buildpacks statt Dockerfile.
3. **Nur minimale Distributionen ohne Begründung:** Ubuntu 24.04 in minimaler Form (CF: `cflinuxfs5`; außerhalb
   CF: minimale CNB-Run-Images), distroless, Wolfi/Chainguard. Alles andere ist eine Ausnahme.
4. **Ausnahmen werden im Repo der App begründet.**
5. **Geändert am 2026-12-20 (nach B3):** In CF sind klassische Buildpacks auf `cflinuxfs` und CNB gleichermaßen
   ohne Ausnahme erlaubt. Docker-Apps sind eine dokumentierte Ausnahme und sollen auf CF so selten wie möglich
   laufen. Beim Stack bleibt Vorgabe 1 (`cflinuxfs5` Standard, `cflinuxfs4` nur mit Ausnahme). Vorgabe 2 gilt
   damit in CF nicht mehr als Vorrang, sondern als gleichwertige Wahl; für eigene Images auf Kubernetes bleibt sie.
6. **Ergänzt am 2026-12-20:** Klassische Buildpacks nur aus dem Bestand der Plattform (die per `make cf-buildpacks`
   installierten, Quelle `ghcr.io/cloudfoundry/k8s`, Versionen in `versions.env`). Fremde Buildpacks per Git- oder
   HTTP-Link (`cf push -b https://…`) sind eine Abweichung (R5) und brauchen eine begründete Ausnahme. Geprüft und
   gemeldet, nicht gesperrt (E4).
7. **Entschieden am 2026-12-20:** Bezugsquelle für klassische Buildpacks ist vorerst nur das offene Cloud-Foundry-
   Projekt (`ghcr.io/cloudfoundry/k8s`, Upstream-Releases). Kommerzielle Buildpacks (z. B. Tanzu/Broadcom, SAP)
   werden nicht installiert; eine Aufnahme wäre eine neue Entscheidung des Nutzers.

## Entscheidungen (Nutzer, 2026-12-20)

E1–E8 und E10 **wie vorgeschlagen** (Tabelle „Offene Entscheidungen“). Die Regeln gelten als **Probezeit von
180 Tagen**; Bewertung bis **2027-06-18** (Wirkung der Prüfung, Zahl und Art der Ausnahmen, Aufwand für CNB),
danach Entscheidung über Beibehalten, Verschärfen (z. B. Sperren) oder Lockern.

## Stand der Umsetzung

- **R5 für klassische Buildpacks** (PR „R5: Herkunft klassischer Buildpacks“, Vorgabe 6): `make basis-check` liest
  die installierten Buildpacks (`/v3/buildpacks`, Lifecycle `buildpack`) und meldet bei klassischen Apps jede
  Buildpack-Angabe, die kein installierter Name ist (Git-/HTTP-Link, fremder Name), als R5. Erster Lauf
  2026-12-20: alle Apps OK.
- **Regeländerung R2** (PR „R2: klassische Buildpacks erlaubt“, Vorgabe 5): `make basis-check` meldet bei
  `buildpack` keine Abweichung mehr, nur noch bei `docker` (und unbekannten Lifecycles). R1, R4, R5 unverändert.
  Damit entfallen die R2-Ausnahmen der Messproben (`cfk8s-samples`). `retroboard-test` ist am 2026-12-20 auf
  `cflinuxfs5` umgezogen: Stack am App-Lifecycle per CF-API auf `cflinuxfs5` gesetzt, dann `cf restage --strategy
  rolling` aus dem vorhandenen Paket (weiter `nodejs_buildpack`); das Manifest im Projekt nennt jetzt ebenfalls
  `stack: cflinuxfs5`. Damit regelkonform.
  Die folgenden Abschnitte zu B1–B3 beschreiben den Stand ihrer Zeit; wo sie R2-Abweichungen für `buildpack`
  nennen, gilt das nicht mehr.

- **B1** (PR „B1: cflinuxfs5 als Standard-Stack“): `cf/upstream-values.yaml` (Neuaufbau, über
  `ADDITIONAL_VALUES_FILES` in `ops/cf-up.sh`; tiefes Mischen mit `helmfile build --embed-values` geprüft),
  Chart-Werte in `cf/capi-overrides.yaml`, Target `make cf-overrides` (alter Name `cf-staging-disk` bleibt als
  Alias; `cf-up` ruft es am Ende auf), Checks in `verify/01-cf.sh`, Ausnahmeformat `docs/ausnahmen-format.md`.
  Ausrollen und Umzug von `retroboard-test` nach Merge, je mit Freigabe. Release-Stand `cloudfoundry/cflinuxfs5`
  (2026-12-20): Repo aktiv, neuestes Release v0.74.0 (2026-11-13), gepinnt 0.53.0; eine Aussage zur Stabilität der
  0.x-Reihe steht dort nicht (nicht gesichert). Anheben gehört zu E8.

- **B2** (PR „B2: make basis-check“): `ops/basis_check.py` mit Wrapper `ops/basis-check.sh`, Target
  `make basis-check`, Listen in `cf/basis-regeln.json` (Konten, erlaubte Präfixe für R4/R5, 180/14 Tage),
  Tests `tests/test_basis_check.py` ohne Cluster und Netz, Melde-Skript `ops/basis-check-meldung.sh` für einen
  wöchentlichen Hermes-Job (Einrichtung separat freizugeben). Gemessen 2026-12-20: `cf push` setzt Annotationen
  aus dem Manifest; das Image einer Docker-App steht am Droplet (`/v3/apps/:guid/droplets/current`). Erster Lauf:
  `retroboard-test` VERSTOSS R1 (`cflinuxfs4`) und R2 (`buildpack`), keine Annotation. Form der Buildpack-Referenzen
  bei CNB-Apps: in B2 noch offen (normalisiert), seit B3 gemessen:
  `docker://docker.io/paketobuildpacks/<name>:<tag>[@sha256:…]` (FINDINGS #39). Eine CNB-App ohne Buildpack-Angabe
  ist `NICHT PRÜFBAR`; `:latest` gilt nicht als gepinnt. R3 prüft `basis-check` nicht (eigene
  Images auf Kubernetes, Stufe B5).
- **B3** (PR „B3: make cnb-samples“): `make cnb-samples` (`ops/cnb-samples.sh`) pusht die `*-hello`-Apps aus
  `cfk8s-samples` mit `--lifecycle cnb` auf den Standard-Stack in den Space `system/basis-samples` und prüft
  Antwort, Lifecycle, Stack und Buildpack; die Apps bleiben als Referenz stehen. Buildpacks gepinnt mit Tag und
  Digest in `versions.env` (`CNB_*_BUILDPACK`), per `-b` aus dem Skript, nicht aus dem Manifest. Gemessen
  (FINDINGS #39): Go, Node.js, Python, Java und Procfile laufen auf `cflinuxfs5`; nginx (static-hello), Ruby, PHP
  und .NET nicht – Paketo führt deren Laufzeiten bzw. ICU nicht für die CF-Stacks, auf `cflinuxfs4` ebenso. Die
  Messproben `db-probe` und `service-live-probes` bleiben beim `binary_buildpack`; ihre zunächst angelegte
  R2-Ausnahme ist seit der Regeländerung (Vorgabe 5) entfallen und entfernt (cfk8s-samples #7). `make basis-check` meldet die fünf
  CNB-Apps mit OK. static-hello, ruby-hello, php-hello, dotnet-hello: Entscheidung des Nutzers 2026-12-20 –
  klassische Buildpacks (Variante b; verworfen: Heroku auf die R5-Liste, Zurückstellen).
- **B3b** (PR „B3b: klassische Buildpacks“): `make cf-buildpacks` legt nginx-, ruby-, php- und dotnet-core-Buildpack
  an (Versionen in `versions.env`, je `cflinuxfs4` und `cflinuxfs5`); `make cnb-samples` pusht die vier Beispiele
  damit auf den Standard-Stack und prüft sie wie die CNB-Apps (Lifecycle `buildpack`, Stack, Buildpack an App und
  Droplet). Gemessen (FINDINGS #40): alle vier laufen auf `cflinuxfs5`; ruby-hello brauchte ein Procfile. Nach
  Vorgabe 5 regelkonform, ohne Ausnahme.

## Ausgangslage (gemessen 2026-12-20, nur lesend)

- **Upstream am Pin** (`CF_DIR` = `~/.local/state/cfk8s-platform/current-upstream`, `CF_KIND_COMMIT` b42a88a;
  nicht der ältere Stand unter `cf/kind-deployment`): `versions.yaml` `stacks.default: cflinuxfs4`, Stack-Images
  `cflinuxfs4` 1.324.0 und `cflinuxfs5` 0.53.0. `helmfile.yaml.gotmpl` setzt daraus die Chart-Werte
  `cloudController.default_stack` und `cloudController.docker_staging_stack`.
- **capi-Chart 1.248.1-1:** `default_stack` landet in einer eigenen Datei `stacks.yaml` (`default: …`), die
  `cloud_controller_ng.yaml` nur über `stacks_file` einbindet. `configOverrides` mischt nur in die Hauptdatei –
  **der Standard-Stack ist darüber nicht änderbar**. `docker_staging_stack` steht in der Hauptdatei unter `diego:`.
- Der Upstream liest zusätzliche Werte-Dateien aus `ADDITIONAL_VALUES_FILES`, „merged last“ (README).
- Stacks live: beide ACTIVE. Klassische Buildpacks go, binary, java, nodejs je für beide Stacks
  (`make cf-buildpacks`, Versionen in `versions.env`). **Kein System-CNB-Buildpack registriert**; CNB-Apps holen
  ihre Buildpacks aus einer Registry (Samples: `paketo-buildpacks/…`).
- CNB in CF: Lifecycle-Bündel `cnb/cflinuxfs4|5` – die App läuft auf dem **Stack-Dateisystem**. In CF ist die
  Laufzeit-Basis also immer der Stack; ein separates minimales Run-Image gibt es dort nicht. `cflinuxfs5` ist ein
  vollständiges Ubuntu-Dateisystem, gilt nach Vorgabe 3 aber als erlaubt.
- Feature-Flags: `diego_docker` und `diego_cnb` an.
- **Staging-Platte live 4096 MB**, nicht 8192: `make cf-staging-disk` lief seit dem Neuaufbau (capi Revision 1,
  2026-12-01) nicht. CNB braucht laut FINDINGS #36 mehr.
- Laufende Apps: eine (`retroboard-test`, klassisch, `nodejs_buildpack`, `cflinuxfs4`, ohne Annotationen).
- Eigene Images direkt auf Kubernetes: der Broker (`osb-broker-go`, Dockerfile; Build-Stufe
  `golang:1.26-alpine`, Endstufe `gcr.io/distroless/static-debian12:nonroot`). Alles Übrige sind Fremd-Images
  (PostgreSQL, Stratos, oauth2-proxy, Operatoren, Observability) – E3.
- Proben und Beispiele: `cfk8s-samples` (elf Apps in einem Repo), teils klassisch, teils CNB.

## Regeln

| Nr. | Regel | Ohne Begründung erlaubt | Ausnahme |
|---|---|---|---|
| R1 | Stack in CF (gilt nicht für Docker-Apps) | `cflinuxfs5` | `cflinuxfs4` |
| R2 | Lifecycle in CF | `cnb`, `buildpack` (klassisch, auf `cflinuxfs`; seit 2026-12-20, Vorgabe 5) | `docker` – so selten wie möglich |
| R3 | Build-Weg eigener Images auf Kubernetes | CNB-Build | Dockerfile – Lesart offen (E7) |
| R4 | Basis-Distribution der **Endstufe** (Docker-Lifecycle, eigene Images) | distroless, Wolfi/Chainguard, minimales Ubuntu 24.04 | jede andere (Alpine, Debian/Ubuntu voll, UBI, Jammy-basierte Run-Images …) |
| R5 | Herkunft der Buildpacks (CNB und klassisch, Vorgabe 6) und CNB-Images | klassisch: Name eines auf der Plattform installierten Buildpacks (oder keine Angabe = Auto-Erkennung); CNB: Registries auf einer Liste (Vorschlag: `docker.io/paketobuildpacks`, `gcr.io/paketo-buildpacks`), mit Tag (Digest bevorzugt, Pflicht für Plattform-eigene Images); für Plattform-eigene Proben gepinnt in `versions.env` | andere Quelle (klassisch: Git-/HTTP-Link, fremder Name) |

Build-Stufen (z. B. `golang:1.26-alpine`) fallen nicht unter R4. Eine App mit zwei Abweichungen (z. B.
`docker` und ein Image außerhalb der Liste) braucht zwei Ausnahmen (R2 und R4).

## Ausnahmen im Repo der App (Vorgabe 4)

Datei **fest** unter `.cfk8s/ausnahmen.yaml` im Repo der App, per PR geändert:

```yaml
schema: 1
ausnahmen:
  - app: meine-app              # CF-App-Name (Pflicht); bei Images: Image-Referenz ohne Tag
    space: <org>/<space>        # optional, eindeutig machen
    regel: R1                   # R1–R5
    wert: cflinuxfs4            # was abweicht
    begruendung: >-
      Abhängigkeit X läuft auf Ubuntu 24.04 noch nicht; Umstieg, sobald Version Y erscheint.
    erstellt: 2026-12-20
    ablauf: 2027-06-18          # Pflicht, höchstens 180 Tage nach `erstellt` (E2)
```

- **Bindung an die App:** `app` (und ggf. `space`) muss zur geprüften App passen; ein Repo mit vielen Apps
  (`cfk8s-samples`) führt je App eigene Einträge.
- **Verknüpfung:** Annotation im `manifest.yml` der App, **nur `owner/repo`**, keine freie URL; der Pfad ist fest.

  ```yaml
  applications:
    - name: meine-app
      metadata:
        annotations:
          cfk8s.io/ausnahmen-repo: <konto>/<repo>
  ```

  `cf push` setzt `metadata.annotations` aus dem Manifest (gemessen 2026-12-20, B2).
- **Sicherheit der Abfrage:** Die Annotation kann jeder setzen, der pushen darf. Deshalb: `owner` muss auf einer
  Liste stehen (`cf/basis-regeln.json`, heute genau das eine eigene Konto); Datei höchstens 64 KB;
  YAML nur als Daten (sicherer Loader, keine Anker/Tags, keine doppelten Schlüssel, Tiefe begrenzt), striktes
  Schema, unbekannte Felder abgelehnt; in die Meldung kommen Org/Space/App, Regel, Wert, Ablauf, Repo-Name, die
  Begründung gekürzt auf 120 Zeichen und bei ungültiger Datei ein kurzer Fehlertext – alles vorher entschärft
  (eine Zeile, keine Steuerzeichen, kein Slack-Markup). Gelesen wird mit
  einem **reinen Lese-Token** – für private Repos derselbe offene Punkt wie das Lese-Token in `cve-monitoring` (dort E9) (bis dahin
  nur öffentliche Repos; private als `NICHT PRÜFBAR`).
- **Selbst erklärt:** Wer die App pusht, schreibt auch die Ausnahme; die Plattform gibt nichts frei. Das deckt
  Vorgabe 4 und ist bewusst so. Optional schützt `CODEOWNERS` im App-Repo die Datei.
- **Ablauf:** geprüft gegen `erstellt`. Wer beide Daten hochsetzt, verlängert unbemerkt – Grenze offen benannt;
  eine Prüfung gegen die Git-Historie wäre möglich, ist aber nicht vorgesehen.

Für Images auf Kubernetes (R3/R4) liegt die Datei im Repo, das das Image baut; die Zuordnung Image → Repo legt
B5 fest (sie ergibt sich nicht aus der Repo-Liste allein).

## Durchsetzung

Prüfen und melden, nicht sperren (E4): ein hartes Verbot (`diego_docker` aus) träfe auch begründete
Ausnahmen. Klassische Buildpacks sind seit Vorgabe 5 regulär erlaubt.

- `make basis-check` (`ops/basis-check.sh`, nur lesend) für alle Apps aller Orgs, auch gestoppte und die
  Proben in der Org `system` (`CF_ORG`); Apps ohne Droplet nur nach Lifecycle/Stack.
  - Liest `/v3/apps` (Lifecycle, Stack, Buildpacks, Annotation); bei `docker` die Image-Referenz aus dem
    aktuellen Droplet bzw. Paket und prüft sie gegen eine Liste erlaubter Präfixe (R4); sonst `NICHT PRÜFBAR`.
  - Ergebnis je App: `OK`, `AUSNAHME (bis …)`, `VERSTOSS`, `ABGELAUFEN`, `NICHT PRÜFBAR`.
  - Exit-Codes von `ops/basis-check.sh`: 0 alles OK oder gültige Ausnahmen; 3 mindestens ein
    `VERSTOSS`/`ABGELAUFEN`/`NICHT PRÜFBAR` oder eine Ausnahme läuft in 14 Tagen ab; 1 Prüfung selbst gescheitert
    (Anmeldung, CF-API). `make basis-check` selbst endet bei 3 und 1 mit 2. Scheitert nur die GitHub-Abfrage eines
    Repos, ist nur dessen App `NICHT PRÜFBAR`.
- Wöchentlich als Hermes-Job ohne Sprachmodell (wie der Buildpack-Check, mit dessen `cf-login`); Meldung nur bei
  Exit ≠ 0. Einrichtung separat freigeben.
- Kubernetes (R3/R4, B5) über die Trivy-Ergebnisse aus `cve-monitoring`: CNB-Images tragen `io.buildpacks.*`-
  Labels (an einem Paketo-Image prüfen), die Distribution meldet Trivy (`os.Family/Name`); distroless meldet
  Trivy als `debian`, daher zusätzlich Präfix-Liste.

## Stufen (je eigener PR, Review Claude Fable, Merge durch den Nutzer)

- **B1 Standard-Stack `cflinuxfs5`:**
  - Neuaufbau: Werte-Datei `cf/upstream-values.yaml` mit `stacks.default: cflinuxfs5`, in `ops/cf-up.sh` über
    `ADDITIONAL_VALUES_FILES` übergeben (Upstream unverändert). Vorher nur lesend mit `helmfile template`
    prüfen, dass die Map `stacks` tief gemischt wird (Einträge `cflinuxfs4`/`cflinuxfs5` bleiben).
  - Laufender Cluster: Chart-Werte `cloudController.default_stack` und `cloudController.docker_staging_stack` in
    `cf/capi-overrides.yaml`; das Target dafür umbenennen in `cf-overrides` (setzt auch die Staging-Platte
    8192 MB, Vorbedingung für CNB), über `helm upgrade --reuse-values -f`. Folgestellen der Umbenennung:
    `Makefile` (Target, `.PHONY`), `README.md`, `FINDINGS.md`, Kommentar in `cf/capi-overrides.yaml`.
  - Zwei Dateien tragen denselben Wert (`cf/upstream-values.yaml`, `cf/capi-overrides.yaml`): Kommentar mit
    Verweis in beiden, `make verify` vergleicht sie. Pfad in `ADDITIONAL_VALUES_FILES` absolut (`ops/cf-up.sh`
    wechselt vorher nach `$CF_LINK`).
  - Gegenprobe im Target: `stacks.yaml` im Secret des Cloud Controllers, `cf curl /v3/stacks` (`default`), und
    `make verify` prüft Standard-Stack und Staging-Platte.
  - Docker-Probe: eine Docker-App vor und nach dem Wechsel stagen (Wirkung von `docker_staging_stack` in diesem
    Kubernetes-Diego nicht gesichert); scheitert sie, `docker_staging_stack` vorerst auf `cflinuxfs4` lassen und
    begründen.
  - Ob der Cloud Controller den Standard bei jedem Start aus der Datei liest (nicht aus der Datenbank): erwartet,
    beim Ausrollen messen.
  - Rollback: Wert ausdrücklich auf `cflinuxfs4` setzen (Entfernen der Zeile wirkt wegen `--reuse-values`
    nicht). Apps, die in der Zwischenzeit ohne Stack-Angabe gepusht wurden, bleiben auf `cflinuxfs5`.
  - Bestehende Apps behalten ihren Stack (Stack hängt an der App). Ein bloßer Restage zieht nicht um; nötig ist
    `stack: cflinuxfs5` im Manifest oder der Stack am App-Lifecycle (so bei `retroboard-test` am 2026-12-20).
    Vorgesehen war für `retroboard-test` bis B3 eine befristete Ausnahme (R2); angelegt wurde sie nicht (kein
    App-Repo unter den erlaubten Konten), der Basis-Check meldete VERSTOSS. Mit Umzug und Regeländerung entfällt
    sie. Das Ausnahmeformat kam **in B1** (nur Format und Datei, die Prüfung in B2).
- **B2 Prüfung:** `ops/basis-check.sh`, `make basis-check`, Schema-Prüfung, Tests mit Attrappen ohne Cluster;
  zuerst messen, ob `cf push` Annotationen aus dem Manifest setzt.
- **B3 Proben/Beispiele (`cfk8s-samples`):** je App auf `cnb` + `cflinuxfs5` oder begründete Ausnahme; je
  Sprache messen, ob die Paketo-Buildpacks auf `cflinuxfs5` laufen (FINDINGS #36 vermutlich auf `cflinuxfs4`
  gemessen), dazu Staging-Zeit und Droplet-Größe; Buildpack-Referenzen nach R5 gepinnt – festlegen, wie der Wert aus
  `versions.env` der Plattform in die Proben kommt (z. B. `-b` aus dem Probe-Skript statt im Manifest in
  `cfk8s-samples`). `make live-probes` grün.
- **B4 Broker (`osb-broker-go`):** vorher klären, ob es ein minimales Paketo-Run-Image auf Ubuntu 24.04 gibt
  (nicht gesichert; ein Jammy-basiertes „tiny“ erfüllt Vorgabe 3 nicht). Dann CNB-Build gegen heutiges
  Dockerfile vergleichen (Größe, Trivy-Funde, Reproduzierbarkeit). Builder und Run-Image als `*_IMAGE=` mit
  Digest in `versions.env`, damit die Trivy-Erfassung (liest `FROM` und `*_IMAGE=`) die Basis weiter sieht.
- **B5 Kubernetes-Prüfung** in `cve-monitoring` (R3/R4, Zuordnung Image → Repo), nach B4.

## Entscheidungen im Einzelnen (alle wie vorgeschlagen bestätigt, 2026-12-20)

| Nr. | Frage | Vorschlag |
|---|---|---|
| E1 | Weg für den Standard-Stack | beides wie in B1: Werte-Datei für Neuaufbau, Chart-Werte für den laufenden Cluster |
| E2 | Höchstdauer einer Ausnahme | 180 Tage ab `erstellt`; Verlängerung per PR mit neuer Begründung |
| E3 | Fremd-Images (PostgreSQL, Stratos, oauth2-proxy, Operatoren, Observability) | außerhalb von R3 (nicht selbst gebaut); R4 nur informativ, Überwachung über Trivy (M3); Register mit Begründung je Fremd-Image in `cfk8s-platform` |
| E4 | Prüfen oder sperren | prüfen und melden; `diego_docker` bleibt an |
| E5 | Broker | Entscheidung nach Messung in B4 |
| E6 | Klassische Buildpacks für `cflinuxfs4` | installiert lassen, solange eine Ausnahme sie nutzt; Entfernen als eigener Schritt |
| E7 | Ist ein Dockerfile mit distroless-/Wolfi-Endstufe eine Ausnahme? | Vorgabe 2 („CNB vorrangig“) spricht dafür, Vorgabe 3 (distroless erlaubt) dagegen. Vorschlag: erlaubt ohne Ausnahme, wenn die Endstufe R4 erfüllt; CNB ist Standard für **neue** Images |
| E8 | Patchstand der Stacks („auf die neuesten cflinuxfs“) | Stack-Tags wie die Buildpacks in `versions.env` führen (bewusste Abweichung vom Upstream-Pin), `buildpack-check` um Stacks erweitern |
| E10 | Geltungsbereich | alle Orgs einschließlich `system` (dort liegen die Proben aus `live-probes`/`asg-probe`), auch gestoppte Apps |

## Risiken und Grenzen

- `cflinuxfs5` trägt eine 0.x-Version (0.53.0); ob der Upstream ihn als stabil führt, ist nicht gesichert – vor B1
  in den Release-Notes prüfen.
- CNB-Staging braucht deutlich mehr Platte und Zeit (FINDINGS #36); seit Vorgabe 5 können solche Apps ohne
  Ausnahme beim klassischen Buildpack bleiben.
- Herkunft klassischer Buildpacks: seit Vorgabe 6 geprüft (R5), siehe Regeltabelle. Grenzen: Als „Bestand“ gilt
  jeder in `/v3/buildpacks` installierte Name, unabhängig vom Stack und auch ein von einem Admin per
  `cf create-buildpack` hochgeladener fremder; die Bezugsquelle sichert also `make cf-buildpacks` (nur
  `ghcr.io/cloudfoundry/k8s`, Vorgabe 7), nicht die Prüfung. Geprüft wird die Angabe an der App, nicht womit das laufende
  Droplet gebaut wurde.
- Die Prüfung meldet, verhindert aber nichts; zwischen zwei Läufen (wöchentlich) kann eine Abweichung unbemerkt
  laufen. Ausnahmen sind selbst erklärt (siehe oben).
