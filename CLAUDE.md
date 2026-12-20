# Arbeitsanweisung für dieses Repo

Entwicklungsplattform für den OSB-Broker aus `../osb-broker-go`: **echtes**
Cloud Foundry auf kind, plus die Operatoren, die der Broker bedient.

**Der Unterschied zum Vorgänger ist der ganze Punkt.** Die frühere Plattform
fuhr Korifi — einen Nachbau der CF-API auf Kubernetes. Hier läuft
`cloud_controller_ng` selbst, dieselbe Software, die ein Zielsystem fährt. Ein
Befund hier ist deshalb eine Aussage über das Zielsystem, kein Hinweis.

## Harte Regeln

1. **Nie ohne Kontext.** Jeder Cluster-Zugriff trägt `--context kind-cfk8s`
   (`kubectl`) bzw. `--kube-context kind-cfk8s` (`helm`). Es existiert ein
   zweiter kind-Cluster `observability` mit Prometheus und Grafana. Ein
   falscher `current-context` trifft sonst diesen. Das Makefile macht es über
   `$(KUBECTL)` und `$(HELM)` durchgängig, für den zweiten Cluster über
   `$(OBS_KUBECTL)` — neue Aufrufe genauso.
2. **Der Cluster `observability` wird nicht nebenbei gelöscht.** Er misst
   diese Plattform und den Broker ([observability/](observability/README.md))
   und ist der einzige Ort, dessen Daten einen Neuaufbau überdauern — deshalb
   liegt er neben der Plattform und nicht in ihr. `make obs-down` fragt nach,
   bevor es Messreihen wegwirft; ein `kind delete cluster` von Hand tut das
   nicht.
3. **Die CNI steht in `versions.env`, und sie entscheidet mit.** Diese
   Plattform fährt `CNI=calico`. Unter Cilium gilt FINDINGS #32 — eine ASG
   öffnet den Weg einer App zu ihrem Dienst nicht —, unter Calico nicht. Wer
   umstellt, ändert die Bedeutung von Befunden und braucht einen getrennten
   Neuaufbau; `make cf-up` akzeptiert hier nur Calico. Die Targets `network`
   und `netz-reparieren` setzen Cilium voraus und sagen es.
4. **`versions.env` ist die einzige Quelle für Versionen.** Keine Version darf
   irgendwo sonst stehen. Das gilt auch für den Upstream: `CF_KIND_COMMIT`
   pinnt `cloudfoundry/kind-deployment` auf einen Commit, nicht auf einen
   Branch — ein Repo, das seine BOSH-Release-Versionen laufend nachzieht,
   änderte sonst unter uns die Plattform, gegen die wir Befunde protokollieren.
5. **Cloud Foundry wird nicht nachgebaut.** Alles, was CF selbst betrifft,
   gehört in den Upstream. `cf-up` ruft dessen Charts über Helmfile auf. Die
   lokale Portbindung wird getrennt gerendert; der Upstream bleibt unverändert.
   Was hier gebaut wird, ist alles daneben: PKI, Operatoren, Broker,
   Registrierung, Prüfungen.
6. **Kein Ad-hoc-`kubectl apply`/`patch` als Lösung.** Jede Änderung am Cluster
   gehört als YAML oder Helm-Value ins Repo und hinter ein Makefile-Target.
   Ad-hoc-Kommandos sind zum Diagnostizieren erlaubt, nicht zum Herstellen von
   Zuständen.
7. **Jedes Target ist idempotent und einzeln aufrufbar.**
8. **Zwischenstände committen.** Ein Arbeitsschritt endet mit sauberem
   Working Tree.
9. **Begründungen gehören in die Datei, nicht in den Chat.** Jede nicht
   offensichtliche Zeile trägt einen Kommentar, der sagt *warum*, nicht *was*.
10. **Komplexe Rezepte stehen in `ops/*.sh`, nicht im Makefile.** Ein Target
    ruft ein Skript auf. In einem Make-Rezept bedeuten Anführungszeichen,
    Backslashes und `$` drei Dinge auf einmal — mehrzeilige Logik dort zu
    schreiben kostet mehr Zeit an Escaping als an Inhalt (RETRO 2026-09-23).

## Was diese Plattform belegt — und was nicht

Das ist die wichtigste Unterscheidung im Repo, und sie wird leicht überdehnt.

**Belegt: der Protokollvertrag.** Katalogauswertung, `plan_updateable` je Plan,
der `maintenance_info`-Vergleich, `ServicePlanNotUpdateable`, die
PATCH-Weitergabe, asynchrone Vorgänge — das ist derselbe Ruby-Code, den ein
Zielsystem fährt. Grün hier heißt grün dort.

**Nicht belegt: der Betrieb.** TAS läuft auf BOSH-VMs, nicht auf Kubernetes.
Hier liegt der Broker *zufällig* im selben Cluster wie CF; auf einem Zielsystem
läuft er in einem getrennten Cluster der Operatoren
([ADR 0009](../osb-broker-go/docs/de/adr/0009-deployment-model.md)). Daraus
folgen drei Dinge, die hier nicht geprüft werden können und in
[FINDINGS.md](FINDINGS.md) stehen: der Ziel-Namespace (#30), der
Vertrauensanker (#31) und der Netzweg.

Wer einen Befund von hier auf ein Zielsystem überträgt, muss sagen, in welche
der beiden Hälften er fällt.

## Reihenfolge beim Aufbau

```
make cf-clone cf-plan
make cf-node-image
make cf-up        # nur neuer Cluster, kein Überschreiben; ein älterer holt
                  # den policy-agent mit make cf-networking nach (FINDINGS #38)
export CF_HOME="$HOME/.local/state/cfk8s-platform"
export KUBECONFIG="$CF_HOME/kubeconfig"
make cf-login
make cf-buildpacks     # go/binary/java/nodejs/nginx/ruby/php/dotnet-core aus versions.env; fehlende werden angelegt
make deps pki     # cert-manager, Plattform-CA
make services     # CNPG, RabbitMQ Cluster Operator
cp broker/values.local.yaml.example broker/values.local.yaml   # Passwort setzen
make broker       # bauen, laden, CRDs, Definitions, Rollout
make register     # bei CF registrieren, Pläne freigeben
make security-groups  # sonst erreicht keine App ihren gebundenen Dienst
make verify       # read-only, Sekunden
make conformance  # legt eine echte Instanz an, Minuten
git clone https://github.com/cyrano-janus/cfk8s-samples.git ../cfk8s-samples
                  # Test-Apps fuer asg-probe und live-probes (SAMPLES_DIR)
make asg-probe    # traegt die ASG im Netz? Minuten (FINDINGS #38)
```

Optional danach die Oberfläche, in dieser Reihenfolge (README „Anschauen“,
„Von aussen“):

```
make stratos            # braucht pki und die CA des laufenden CF
make stratos-proxy      # Zugang von aussen, Teil Cluster
make host-proxy         # Zugang von aussen, Teil Wirt (fragt nach sudo)
make stratos-cf stratos-k8s   # Endpunkte über die API, nie über die Oberfläche
make verify
```

`observability` und `apps` sind eigene Cluster mit eigener Reihenfolge und
hängen nicht an diesem Ablauf.

## Prüfen

`make verify` ist read-only und läuft in Sekunden — es gehört nach jeder
Änderung gefahren. Zwei Läufe kosten Minuten und bleiben deshalb getrennt, und
sie beantworten **verschiedene** Fragen:

- **`make conformance`** prüft den BROKER. Es spricht direkt mit ihm und sagt,
  ob er OSB 2.17 einhält — unabhängig von jeder Plattform.
- **`make cf-smoke`** prüft das ZUSAMMENSPIEL. Es fährt den Lebenszyklus über
  die echte `cf`-CLI und sagt, ob Cloud Foundry die Zusagen des Brokers so
  liest, wie er sie meint: erreicht ein `cf update-service -c` den Broker,
  lehnt der Cloud Controller einen nicht zugesagten Planwechsel selbst ab,
  wird aus `maintenanceInfo` ein `upgrade available`.

Keiner der beiden beantwortet die Frage des anderen. Wer nur `conformance`
fährt, weiß nicht, ob die Plattform mitspielt; wer nur `cf-smoke` fährt, weiß
bei Rot nicht, ob der Broker oder die Plattform schuld ist.

Beide Richtungen des Katalogs werden geprüft: was ausgerollt ist, muss CF
kennen, **und** was CF kennt, muss ausgerollt sein. Die zweite Richtung fängt
eine bekannte Lücke des Cloud Controllers ab (#1911): er entfernt keine
Angebote, die aus dem Katalog verschwinden. Aufräumen mit
`make broker-catalog-prune APPLY=1`.
