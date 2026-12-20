# Entwurf: Basis-Images und Build-Weg (Stack, CNB, minimale Distributionen)

**Fassung 1, 2026-12-20.** Entscheidungen des Nutzers vom 2026-12-20 (unten „Vorgaben“); offene Punkte als
E1–E6. Umsetzung erst nach Review (Claude Fable) und Freigabe, in Stufen je eigener PR.

## Vorgaben (Nutzer, 2026-12-20)

1. **CF auf den neuesten Stack:** `cflinuxfs5` (Ubuntu 24.04) wird Standard; `cflinuxfs4` (Ubuntu 22.04) bleibt
   installiert, aber nur für begründete Ausnahmen.
2. **CNB vorrangig – in CF und auf Kubernetes:** CF-Apps per `cf push --lifecycle cnb`; eigene Images, die direkt
   auf Kubernetes laufen, per Cloud Native Buildpacks statt Dockerfile.
3. **Nur minimale Distributionen ohne Begründung:** Ubuntu 24.04 in minimaler Form (CF: `cflinuxfs5`; außerhalb
   CF: minimale CNB-Run-Images), distroless, Wolfi/Chainguard. Alles andere ist eine Ausnahme.
4. **Ausnahmen werden im Repo der App begründet.**

## Ausgangslage (gemessen 2026-12-20, nur lesend)

- Stacks: `cflinuxfs4` 1.324.0 (Standard), `cflinuxfs5` 0.53.0, beide aktiv (`cf stacks`). Der Standard steht im
  gepinnten Upstream `cf/kind-deployment/versions.yaml` (`stacks.default`); `helmfile.yaml.gotmpl` setzt daraus
  `default_stack` **und** `docker_staging_stack` des Cloud Controllers.
- Klassische Buildpacks go, binary, java, nodejs je für beide Stacks (`make cf-buildpacks`, Versionen in
  `versions.env`).
- CNB in CF: Lifecycle-Bündel `cnb/cflinuxfs4` und `cnb/cflinuxfs5` – die App läuft auf dem **Stack-Dateisystem**.
  In CF ist die Laufzeit-Basis also immer der Stack; ein separates minimales Run-Image (z. B. Paketo „tiny“) gibt
  es dort nicht. `cflinuxfs5` ist ein vollständiges Ubuntu-Dateisystem, gilt nach Vorgabe 3 aber als erlaubt.
- Docker-Lifecycle: Feature-Flag `diego_docker` ist **an**.
- Laufende Apps: eine (`retroboard-test`, klassisch, `nodejs_buildpack`, `cflinuxfs4`). Keine App mit CNB.
- Eigene Images direkt auf Kubernetes: der Broker (`osb-broker-go`, Dockerfile, Endstufe
  `gcr.io/distroless/static-debian12:nonroot`). Alles Übrige sind Fremd-Images (PostgreSQL, Stratos,
  oauth2-proxy, Operatoren, Observability) – siehe E3.
- Proben und Beispiele: `cfk8s-samples` (go, java, nodejs, python, ruby, php, dotnet, static, procfile, db-probe,
  service-live-probes), teils klassisch, teils CNB (FINDINGS #36: `paketobuildpacks/python`).

## Regeln

| Nr. | Regel | Ohne Begründung erlaubt | Ausnahme |
|---|---|---|---|
| R1 | Stack in CF | `cflinuxfs5` | `cflinuxfs4` |
| R2 | Lifecycle in CF | `cnb` | `buildpack` (klassisch), `docker` |
| R3 | Eigene Images auf Kubernetes | CNB-Build mit minimalem Run-Image | Dockerfile (auch mit distroless/Wolfi-Endstufe) |
| R4 | Basis-Distribution (Docker-Lifecycle, R3-Ausnahmen) | distroless, Wolfi/Chainguard, minimales Ubuntu 24.04 | jede andere (Alpine, Debian/Ubuntu voll, UBI …) |

Eine Ausnahme nach R2 mit `docker` muss zusätzlich R4 einhalten oder auch dafür begründet sein.

## Ausnahmen im Repo der App (Vorgabe 4)

Vorschlag: Datei `.cfk8s/ausnahmen.yaml` im Repo der App, maschinenlesbar, per PR geändert:

```yaml
ausnahmen:
  - id: klassisch-nodejs
    regel: R2                 # R1–R4
    wert: buildpack           # was abweicht (Stack, Lifecycle, Basis-Image)
    begruendung: >-
      CNB-Node-Buildpack unterstützt <…> nicht; Umstieg geprüft am …, Ergebnis: …
    ablauf: 2027-06-30        # Pflicht, höchstens 180 Tage in der Zukunft (E2)
```

Keine Personennamen (Organisationsregel), stattdessen Rolle oder Team. Verknüpfung zur App, damit die Plattform
die Begründung findet: CF-Annotation im `manifest.yml` (CF v3 unterstützt `metadata.annotations` im Manifest –
beim Prototyp prüfen, ob `cf push` sie auf der Plattform setzt):

```yaml
applications:
  - name: retroboard-test
    metadata:
      annotations:
        cfk8s.io/ausnahmen: https://github.com/<konto>/<repo>/blob/main/.cfk8s/ausnahmen.yaml
```

Für R3/R4 (Kubernetes) liegt die Datei im Repo des Images; der Bezug ergibt sich aus der Quellenliste der
Trivy-Scans (`cve-monitoring/config/scan-quellen.json`).

## Durchsetzung

CF kann Lifecycle und Stack pro App nicht von sich aus erzwingen; ein hartes Verbot (klassische Buildpacks
deaktivieren, `diego_docker` aus) träfe auch begründete Ausnahmen. Daher **prüfen und melden, nicht sperren** (E4):

- `make basis-check` (`ops/basis-check.sh`, nur lesend): liest alle Apps (`/v3/apps`: Lifecycle, Stack,
  Annotation), holt bei Abweichung die Ausnahmedatei über die GitHub-API (`gh`, öffentliche und eigene private
  Repos), prüft Regel, Wert und Ablaufdatum. Ausgabe je App: `OK`, `AUSNAHME (bis …)`, `VERSTOSS`,
  `ABGELAUFEN`, `NICHT PRÜFBAR` (Datei fehlt/unlesbar – zählt wie Verstoß). Exit-Code wie `buildpack-check`.
- Wöchentlich als Hermes-Job ohne Sprachmodell (wie der Buildpack-Check), Meldung nur bei Verstößen,
  abgelaufenen oder bald (14 Tage) ablaufenden Ausnahmen.
- Kubernetes (R3/R4): Prüfung über die Trivy-Ergebnisse aus `cve-monitoring` (M3): CNB-Images tragen
  `io.buildpacks.*`-Labels (beim Prototyp an einem Paketo-Image prüfen), die Distribution meldet Trivy
  (`os.Family/Name`). Grenze: distroless meldet Trivy als `debian` – erkennbar nur am Image-Namen
  (`gcr.io/distroless/…`) oder an fehlender Paketverwaltung; Vorschlag: Liste erlaubter Basis-Präfixe.

## Stufen (je eigener PR, Review Claude Fable, Merge durch den Nutzer)

- **B1 Standard-Stack `cflinuxfs5`:** Upstream nicht ändern (Pin), sondern überschreiben. Weg A: `default_stack`
  und `docker_staging_stack` über `cf/capi-overrides.yaml` (`cloudController.configOverrides`, wie die
  Staging-Platte; gleiche Grenze: nach `make cf-up` erneut nötig – heute nur dokumentiert). Weg B: eigener
  Helmfile-Wert, falls der Upstream eine Überschreibung von `stacks.default` zulässt (nicht gesichert). Danach
  `retroboard-test` per Makefile-Target auf `cflinuxfs5` neu stagen; `make verify` und `make live-probes` grün.
  Ob CC beim Wechsel von `default_stack` bestehende Apps unverändert lässt: beim Ausrollen prüfen (erwartet: ja,
  Apps behalten ihren Stack).
- **B2 Prüfung und Ausnahmeformat:** `ops/basis-check.sh`, `make basis-check`, Format `.cfk8s/ausnahmen.yaml`
  (Schema im Repo), Tests mit Attrappen ohne Cluster, Hermes-Job (Einrichtung separat freigeben).
- **B3 Proben/Beispiele (`cfk8s-samples`):** je App auf `cnb` + `cflinuxfs5` oder begründete Ausnahme; Messung
  Staging-Zeit und Droplet-Größe (FINDINGS #36: CNB braucht mehr Platte). `make live-probes` grün.
- **B4 Broker (`osb-broker-go`):** CNB-Build (`pack` mit Paketo-Go-Buildpack und minimalem Run-Image) gegen
  heutiges Dockerfile (distroless/static) vergleichen – Größe, Trivy-Funde, Reproduzierbarkeit. Bleibt das
  Dockerfile, als Ausnahme nach R3 begründen (E5).
- **B5 Kubernetes-Prüfung** in `cve-monitoring` (R3/R4 auf Basis der Trivy-Ergebnisse), nach B4.

## Offene Entscheidungen

| Nr. | Frage | Vorschlag |
|---|---|---|
| E1 | Weg für den Standard-Stack | Weg A (`capi-overrides.yaml`), Grenze „nach `cf-up` erneut“ später durch ein Target `cf-overrides` lösen, das `cf-staging-disk` mit abdeckt |
| E2 | Höchstdauer einer Ausnahme | 180 Tage; Verlängerung per PR mit neuer Begründung |
| E3 | Fremd-Images (PostgreSQL, Stratos, oauth2-proxy, Operatoren, Observability) | außerhalb von R3 (nicht selbst gebaut); R4 nur informativ, Überwachung über Trivy (M3); ein Register mit Begründung je Fremd-Image in `cfk8s-platform` |
| E4 | Prüfen oder sperren | prüfen und melden; `diego_docker` bleibt an |
| E5 | Broker | Entscheidung nach Messung in B4 |
| E6 | Klassische Buildpacks für `cflinuxfs4` | installiert lassen, solange eine Ausnahme sie nutzt; Entfernen als eigener Schritt |

## Risiken und Grenzen

- `cflinuxfs5` trägt eine 0.x-Version (0.53.0); ob der Upstream ihn als stabil führt, ist nicht gesichert – vor B1
  in den Release-Notes prüfen.
- CNB-Staging braucht deutlich mehr Platte und Zeit (FINDINGS #36: 8 GB Staging-Platte nötig) – für große Apps
  kann der klassische Weg eine begründete Ausnahme sein.
- Nicht jede Sprache hat ein CNB-Gegenstück zu jedem klassischen Buildpack (z. B. `binary_buildpack` für
  `db-probe`); je Fall in B3 prüfen.
- Die Prüfung meldet, verhindert aber nichts; zwischen zwei Läufen (wöchentlich) kann eine Abweichung unbemerkt
  laufen.
