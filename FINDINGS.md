# Befunde

Messprotokoll der Plattform und des Brokers, fortlaufend nummeriert. Begonnen
am 2026-09-01 gegen Korifi v0.18.0 und `osb-broker-go@afec30e`; ab #30 gegen
echtes Cloud Foundry (siehe den Kasten unten). Der erreichte Stand steht im
[README](README.md) unter „Stand".

Jeder Befund nennt Beobachtung, verifizierte Ursache mit Codestelle und einen
Vorschlag. Reihenfolge nach Schwere.

**Status des Gesamtdurchlaufs:** Der Lifecycle funktioniert Ende-zu-Ende —
`cf marketplace` → `create-service` → `bind-service` → PostgreSQL-Credentials in
`VCAP_SERVICES` → `unbind` → `delete-service` mit korrektem Abräumen des
CNPG-Clusters. Zwei plattformseitige Umgehungen sind dafür nötig (#1, #2).

Zweimal verifiziert: einmal inkrementell während des Aufbaus, einmal vollständig
von null nach `make reset` (Cluster gelöscht und neu erstellt). Der zweite Lauf
lief ohne Eingriff durch und erzeugte ein bit-identisches Builder-Image
(`sha256:67b74403…`) — die Versions-Pins greifen also.

**Die vier wichtigsten Befunde in einem Satz:** Der Broker antwortet synchron,
obwohl er einen Async-Apparat hat (#4); er liest Space/Org aus dem falschen Teil
des OSB-Requests und legt darum alles in `default` ab (#3); die Credentials, die
er weitergibt, enthalten einen aus der App nicht auflösbaren Hostnamen (#5); und
sein Helm-Chart erteilt eine RBAC-Berechtigung, die Kubernetes nie gewährt (#1).

---

> **Plattformwechsel am 2026-09-06.** Die Befunde #1 bis #29 sind auf der
> Vorgängerplattform entstanden (Korifi, ein Nachbau der CF-API). Sie bleiben
> stehen, weil die allermeisten den **Broker** betreffen und nicht die
> Plattform — was am Broker gefunden wurde, gilt weiter. Wo ein Befund
> ausdrücklich Korifi betrifft, steht es dort. Ab #30 ist die Plattform echtes
> Cloud Foundry (`cloud_controller_ng`).


## #1 — Chart-Role autorisiert `create` nie (RBAC-Subtilität)

**Schwere:** blockierend · **Repo:** osb-broker-go · **Gelöst:** ja

**Gelöst in Phase 5:** Der Zustand liegt in eigenen Ressourcenarten, nicht mehr
in einem einzelnen Objekt einer geteilten. Damit gibt es kein `resourceNames`
mehr, an dem `create` scheitern könnte; `broker/rbac-state-workaround.yaml` ist
entfernt.

**Beobachtung:** Jedes Provision scheitert mit HTTP 500:

```
record instance: create state configmap: configmaps is forbidden:
User "system:serviceaccount:osb-broker:osb-broker" cannot create resource
"configmaps" in API group "" in the namespace "osb-broker"
```

**Ursache:** `deploy/helm/osb-broker-go/templates/role-state.yaml` fasst in *einer*
Regel zusammen:

```yaml
verbs: [get, create, update]
resourceNames: [<fullname>-state]
```

Kubernetes-RBAC kann `create` nicht über `resourceNames` einschränken: beim Create
steht der Objektname im Request-*Body*, nicht im Pfad — zum
Autorisierungszeitpunkt existiert also kein Name, gegen den geprüft werden könnte.
Die Regel autorisiert `create` deshalb niemals. Das fällt erst beim allerersten
Provision auf, weil die ConfigMap bis dahin nicht existiert.

**Vorschlag:** zwei Regeln statt einer.

```yaml
rules:
- apiGroups: [""]
  resources: ["configmaps"]
  verbs: ["create"]              # ohne resourceNames
- apiGroups: [""]
  resources: ["configmaps"]
  resourceNames: [<fullname>-state]
  verbs: ["get", "update"]
```

**Umgehung:** `broker/rbac-state-workaround.yaml` liefert die fehlende
create-Regel plattformseitig nach. Nach dem Chart-Fix ersatzlos löschen.

---

## #2 — ConfigMap-Name doppelt definiert, Chart und Code driften auseinander

**Schwere:** blockierend · **Repo:** osb-broker-go · **Gelöst:** ja

**Gelöst in Phase 5:** Es gibt keinen hartcodierten Objektnamen mehr - die
Objektnamen leiten sich aus der jeweiligen OSB-ID ab, und das RBAC gilt für die
Ressourcenart. Der `BROKER_FULLNAME`-Zwang ist damit weg (der feste Name bleibt
nur, weil die Registrierungs-URL darauf zeigt).

**Beobachtung:** Vor der Umgehung von #1 erschien zunächst:

```
load state configmap: configmaps "osb-broker-state" is forbidden ...
```

Auffällig: die Role erlaubte `osb-broker-go-state`, angefragt wurde
`osb-broker-state`.

**Ursache:** Der Name existiert zweimal, unabhängig voneinander:

- `internal/broker/k8sstate.go:25` — `stateConfigMapName = "osb-broker-state"` (hartcodiert)
- `templates/role-state.yaml` — `resourceNames: [{{ fullname }}-state]`

Beide stimmen nur überein, wenn der Helm-Fullname exakt `osb-broker` ist. Beim
naheliegenden Release-Namen `osb-broker-go` erlaubt die Role eine ConfigMap, die
der Code nie anfragt.

**Vorschlag:** Namen konfigurierbar machen (`STATE_CONFIGMAP_NAME`, Default
`osb-broker-state`), im Chart als Env setzen und die Role daraus ableiten — eine
Quelle, kein Drift.

**Umgehung:** `fullnameOverride: osb-broker` in `broker/values.korifi.yaml`.

---

## #3 — Space- und Org-GUID kommen nie an: alle Instanzen landen in `default`

**Schwere:** architektonisch, hoch · **Repo:** osb-broker-go · **Gelöst:** ja

**Gelöst:** `ProvisionRequest` hat jetzt die Top-Level-Felder, und
`ResolvedContext()` führt beide erlaubten Quellen zusammen — `context` hat
Vorrang, Top-Level ergänzt fehlende Felder. Am laufenden Cluster nachgewiesen:
`cf create-service cnpg-postgresql` legt den Cluster im Space-Namespace an.

**Beobachtung:** Die `CFServiceInstance` liegt im Space-Namespace
(`55c8141c-…`), der CNPG-`Cluster` dagegen in **`default`** — nicht im
Space-Namespace und auch nicht im Broker-Namespace.

**Ursache — und hier liegt die Überraschung: der Broker macht es fast richtig.**
`internal/handlers/definition_instances.go:105`:

```go
func targetNamespace(ctx broker.Context) string {
	if ctx.SpaceGUID != "" { return ctx.SpaceGUID }
	return "default"
}
```

Die Space→Namespace-Abbildung ist also bereits implementiert. Sie greift nur
nicht, weil `ctx.SpaceGUID` leer ankommt:

- **Broker** (`internal/broker/types.go:19`) liest Space/Org **ausschließlich** aus
  dem verschachtelten `context`-Objekt. `ProvisionRequest` hat keine Top-Level-Felder.
- **Korifi** (`controllers/controllers/services/osbapi/types.go:73`) sendet
  `space_guid` und `organization_guid` **ausschließlich** als Top-Level-Felder und
  schickt überhaupt kein `context`-Objekt.

Beides ist OSB-konform — die Spezifikation kennt beide Varianten (Top-Level gilt
als veraltet, wird von CF aber weiter gesendet). Die zwei Implementierungen haben
sich für verschiedene Hälften entschieden.

**Folge:** Kein Mandantentrennung bei den Backing-Ressourcen. Alle Spaces teilen
`default`; Quotas, NetworkPolicies und `kubectl`-Sichtbarkeit sind nicht getrennt.
Zusätzlich braucht der Broker dadurch clusterweite Rechte, die bei
Space-Namespaces feiner geschnitten sein könnten.

**Vorschlag:** `ProvisionRequest` um Top-Level-Felder erweitern und beide Quellen
auswerten — `context` bevorzugt, Top-Level als Fallback:

```go
type ProvisionRequest struct {
    ...
    OrganizationGUID string `json:"organization_guid,omitempty"` // OSB <=2.12 / CF
    SpaceGUID        string `json:"space_guid,omitempty"`
}
```

Das ist eine kleine Änderung mit großer Wirkung: sie behebt #3 **und** #5.

---

## #4 — Provision antwortet synchron (201), der Async-Apparat läuft nie

**Schwere:** hoch, verletzt stillschweigend den Vertrag · **Repo:** osb-broker-go

**Beobachtung:** `cf create-service cnpg-postgresql small` meldet nach **16 Sekunden**
`Ready=True`. Zum selben Zeitpunkt:

```
CNPG-Cluster phase: Setting up primary
  Ready   status=False   reason=ClusterIsNotReady
initdb-Pod: PodInitializing
```

Direkte Messung des Provision-Requests mit `accepts_incomplete=true`:

```
PROVISION-HTTP=201
BODY={"dashboard_url":"https://dashboard.example.com/instances/timing-test"}
```

Request-Zählung im Broker-Log über den ganzen Lifecycle:

```
  3x  GET  catalog                              -> 200
  1x  PUT  service_instances/<guid>             -> 201
  1x  PUT  service_instances/<guid>/service_... -> 201
  0x  GET  .../last_operation
```

**Ursache:** Der Broker antwortet `201 Created` statt `202 Accepted` und liefert
kein `operation`-Feld — obwohl der Client `accepts_incomplete=true` gesendet hat.
Nach OSB-Spezifikation bedeutet 201 „Provisionierung abgeschlossen". Korifi
glaubt das korrekt, markiert die Instanz sofort als ready und fragt
`last_operation` folgerichtig **nie** ab.

**Folge:** Der `readiness`-Block der ServiceDefinition ist in diesem Pfad toter
Code — inklusive `timeoutSeconds: 600`. `EvaluateReadiness` ist selbst korrekt
implementiert (`internal/definition/readiness.go`, fehlende Condition = nicht
ready), wird aber nicht aufgerufen. Praktische Auswirkung: eine App, die
unmittelbar nach `cf create-service` gebunden und gestartet wird, trifft auf eine
Datenbank, die noch initialisiert. Bei `plan large` (3 Instanzen, 10Gi) ist das
Fenster deutlich größer als hier.

**Vorschlag:** Bei `accepts_incomplete=true` mit `202 Accepted` und einem
`operation`-Key antworten, und `last_operation` aus `EvaluateReadiness` speisen —
die Bausteine existieren alle schon. Bei `accepts_incomplete=false` schreibt die
Spezifikation `422 UnprocessableEntity` vor, wenn der Service nicht synchron
provisionieren kann. Gleiches gilt für `bind`.

---

## #5 — Der `host` in den Credentials ist aus der App nicht auflösbar

**Schwere:** hoch (Apps können sich nicht verbinden) · **Repo:** osb-broker-go

**Beobachtung:** `VCAP_SERVICES` enthält korrekte Credentials, aber:

```
Test 1 (host aus credentials, kurzer Name):
  psql: could not translate host name
        "osb-8d06e8a5-...-rw" to address: Try again
Test 2 (fqdn-uri):
  app|app            <- funktioniert
```

Getestet aus dem Space-Namespace, in dem die App läuft.

**Ursache:** Der Broker gibt die Keys des CNPG-Secrets unverändert durch. CNPG
schreibt namespace-relative Service-Namen, weil es Konsum im *selben* Namespace
annimmt. Da die Instanz in `default` liegt und die App im Space-Namespace, ist der
kurze Name dort nicht auflösbar. CNPG liefert zusätzlich `fqdn-uri` und
`fqdn-jdbc-uri`, die funktionieren — aber eine App, die nach Konvention `host`
und `port` liest, scheitert.

**Vorschlag:** Zwei Wege, der erste ist der bessere:

1. #3 beheben — dann liegt die Instanz im Space-Namespace und der kurze Name löst auf.
2. Ergänzend in der `bind`-Konfiguration ein Key-Mapping erlauben, das `host` auf
   den FQDN umschreibt. Nützlich unabhängig von #3, wenn Instanzen bewusst
   zentral liegen sollen.

**Nachtrag 2026-09-02:** Dieser Befund ist **CNPG-spezifisch, nicht generisch**.
Der RabbitMQ-Operator schreibt in dasselbe Feld einen namespace-qualifizierten
Namen (`osb-<id>.<namespace>.svc`), der auch aus einem anderen Namespace auflöst.
Die Ursache liegt also nicht im Durchgeben der Operator-Keys, sondern in CNPGs
Annahme, konsumiert werde im selben Namespace. Ein Key-Mapping bleibt sinnvoll,
ist aber kein Muss für die Engine.

---

## #6 — Fehlgeschlagenes Provision hinterlässt unsichtbare Leichen

**Schwere:** mittel · **Repo:** osb-broker-go

**Beobachtung:** Nach drei fehlgeschlagenen Provisions (HTTP 500) existierten drei
CNPG-Cluster in `default`, während die State-ConfigMap
`{"instances":{},"bindings":{}}` enthielt — also leer war. Die Cluster waren für
den Broker unsichtbar und mussten per `kubectl` entfernt werden.

**Ursache:** Die Reihenfolge im Fehlertext verrät es: `record instance: create
state configmap: ...`. Die CR wird **zuerst** erzeugt, **danach** der State
geschrieben. Scheitert der zweite Schritt, gibt es kein Rollback der CR und keinen
State-Eintrag — die Ressource ist verwaist und für den Broker nicht mehr
auffindbar. Bei echten Backing-Services heißt das: laufende Datenbanken, die
niemand mehr abräumt.

**Vorschlag:** State-Eintrag zuerst schreiben (Status `provisioning`), dann die CR
erzeugen, dann Status aktualisieren. Alternativ die CR bei Fehlern im zweiten
Schritt kompensierend löschen. Ein Reconcile-Lauf, der CRs mit
`osb.io/instance-id`-Label ohne State-Eintrag findet, wäre die robustere Lösung.

---

## #7 — `targetNamespaceFromQuery` ignoriert den Namespace (latent)

**Schwere:** latent, wird durch den Fix von #3 aktiviert · **Repo:** osb-broker-go · **Gelöst:** ja

**Gelöst:** Die Funktion ist ersatzlos entfernt; der Namespace kommt aus dem
gespeicherten Datensatz. Nachgewiesen: `cf delete-service` entfernt den
CNPG-Cluster im Space-Namespace wirklich, statt in `default` ins Leere zu
löschen und Erfolg zu melden.

**Beobachtung:** Aktuell unauffällig, weil provision und deprovision beide in
`default` landen.

**Ursache:** `internal/handlers/definition_instances.go:113`:

```go
func targetNamespaceFromQuery(c *gin.Context) string {
	return "default"          // immer, ohne Auswertung
}
```

Deprovision ermittelt den Namespace also gar nicht. Sobald #3 behoben ist und
Provision in den Space-Namespace schreibt, löscht Deprovision im falschen
Namespace. Da `OperatorClient.Delete` `IsNotFound` ignoriert
(`internal/definition/operator.go:83`), meldet der Broker **Erfolg** — und die
Datenbank läuft weiter.

**Vorschlag:** Aus dem State Store lesen statt neu ableiten — und das ist
einfacher als gedacht, denn **die Information liegt bereits dort**. Ein
State-Eintrag aus dem Durchlauf:

```json
"AppliedRefs": [{
  "APIVersion": "postgresql.cnpg.io/v1",
  "Kind": "Cluster",
  "Namespace": "default",          <-- schon gespeichert
  "Name": "osb-timing-test"
}]
```

`targetNamespaceFromQuery` durch einen Lookup in `AppliedRefs` zu ersetzen behebt
den Befund vollständig, ohne neue Datenhaltung. Das ist auch der einzig korrekte
Weg, weil der OSB-Deprovision-Request weder `context` noch `space_guid` enthält —
der Namespace ist zu diesem Zeitpunkt aus dem Request grundsätzlich nicht
herleitbar.

---

## #8 — Korifi erwartet Broker-Credentials als JSON in EINEM Secret-Key

**Schwere:** Dokumentationsfalle · **Repo:** korifi-platform · **Gelöst:** ja

**Beobachtung:** Ein Secret mit getrennten Keys `username`/`password` ergibt:

```
OSBAPIClientCreationFailed: failed to unmarshal broker credentials secret:
unexpected end of JSON input
```

**Ursache:** `controllers/controllers/services/osbapi/clientfactory.go` liest
`secret.Data["credentials"]` und `json.Unmarshal`t den Inhalt. Erwartet wird:

```yaml
data:
  credentials: <base64 von {"username":"...","password":"..."}>
```

Die Konstanten `UsernameCredentialsKey`/`PasswordCredentialsKey` in
`controllers/api/v1alpha1/cfservicebroker_types.go` bezeichnen die Keys
*innerhalb* dieses JSON — nicht die Secret-Keys. Genau das legt die
Fehlinterpretation nahe.

**Gelöst in:** `make register-credentials`.

---

## #9 — Zwei Demo-Offerings im Marketplace

**Schwere:** kosmetisch · **Repo:** osb-broker-go

**Beobachtung:** `cf marketplace` zeigt neben `cnpg-postgresql` auch
`example-service` und `database-service`.

**Ursache:** `main.go` initialisiert `store.NewInMemoryStore()` mit zwei
hartcodierten Beispiel-Offerings, unabhängig von `DEFINITIONS_DIR`.

**Vorschlag:** hinter ein Flag legen (`INCLUDE_EXAMPLE_SERVICES`, Default aus)
oder in die Tests verschieben.

---

## #10 — Korifi füllt `plan` und `tags` in VCAP_SERVICES nicht

**Schwere:** gering · **Repo:** korifi (upstream)

**Beobachtung:** In `VCAP_SERVICES` steht `"plan": null` und `"tags": []`, obwohl
der Katalog den Plan `small` und die Tags `postgresql, database, cnpg` liefert.

**Umgang:** Apps, die auf `plan` oder `tags` reagieren, funktionieren auf Korifi
nicht wie auf CF-for-VMs. Kein Handlungsbedarf im Broker; ggf. Upstream-Issue.

---

## #11 — `cf service <name>` bricht ab

**Schwere:** gering · **Repo:** korifi (upstream)

**Beobachtung:**

```
API endpoint not found at 'https://localhost/v3/feature_flags/service_instance_sharing'
```

**Ursache:** cf CLI 8.19 fragt beim Anzeigen einer Instanz das Feature-Flag
`service_instance_sharing` ab; Korifi v0.18.0 implementiert `/v3/feature_flags`
nicht. `cf services` (Plural) funktioniert.

**Umgang:** `cf services` oder die CFServiceInstance-CR nutzen.

---

# Befunde aus dem Betrieb

Aufgenommen am 2026-09-02 beim Aufbau der Neustart-Festigkeit. Andere Quelle als
die Befunde #1–#11: die stammen aus dem Lifecycle-Durchlauf, dieser hier aus
einem Stop/Start des Node-Containers.

## #12 — `unbind` lässt den Volume-Verweis in der AppWorkload stehen

**Schwere:** hoch (App startet nach dem nächsten Pod-Neubau nie wieder) ·
**Repo:** korifi (upstream) · **Umgangen:** nein

**Beobachtung:** Nach einem Neustart des Node-Containers antwortet die App-Route
mit `503`, obwohl `make status` alle Komponenten grün zeigt:

```
curl https://go-hello.apps-127-0-0-1.nip.io/   -> HTTP 503
Pod  …-3fb-ec92c5b648-0   READY 0/1   STATUS Unknown
Event: MountVolume.SetUp failed for volume "0c959455-…-sbio"
       : secret "0c959455-…-sbio" not found
```

Der Container war beim harten Stop mit `exitCode 255`, `reason: Unknown`
beendet worden — wie jeder andere Container auch. Nur dieser kam nicht zurück.

**Ursache:** Das `unbind`/`delete-service` aus dem Lifecycle-Durchlauf hat die
`CFServiceBinding` entfernt (`kubectl get cfservicebinding -A` → keine) und das
zugehörige servicebinding.io-Secret gelöscht. Der *Verweis* darauf ist aber an
zwei Stellen stehen geblieben:

```
AppWorkload  .spec.services:
  [{"guid":"0c959455-…","name":"0c959455-…-sbio","secret":"0c959455-…-sbio"}]

StatefulSet  .spec.template.spec.volumes:
  vol=0c959455-…-sbio  secret=0c959455-…-sbio     # existiert nicht
```

**Warum es im Durchlauf nicht auffiel:** Der Pod lief zu diesem Zeitpunkt schon.
Ein bestehender Mount wird vom kubelet nicht erneut aufgelöst, also blieb die App
gesund und `unbind` sah erfolgreich aus. Erst der Pod-Neubau — nach Node-Neustart,
Reschedule, Scale oder Rolling Update — versucht den Mount neu und scheitert
dauerhaft. Zwischen Ursache und Symptom liegen damit Stunden oder ein Reboot.

**Folge:** Jede App, die einmal gebunden und wieder entbunden wurde, ist eine
Zeitbombe. `cf unbind-service` meldet Erfolg, hinterlässt die App aber in einem
Zustand, aus dem sie sich nicht mehr starten kann.

**Vorschlag:** Plattformseitig ist nichts zu beheben — Korifi müsste die
AppWorkload beim Löschen einer CFServiceBinding neu abgleichen. Kandidat für ein
Upstream-Issue, zusammen mit #10 und #11.

**Umgang:**
- Reparatur einer betroffenen App, am 2026-09-02 an `go-hello` verifiziert:
  ```
  kubectl -n <space-ns> delete appworkload <name>
  ```
  Korifi erzeugt die AppWorkload sofort neu, diesmal mit `spec.services` leer,
  und das StatefulSet kommt ohne das Volume zurück — die App antwortet danach
  wieder mit 200. `cf restart <app>` tut dasselbe über die API und ist der
  dokumentierte Weg; die CR-Variante braucht kein eingerichtetes cf CLI.
- Erkennung: `make doctor`, Check 3 („Volume-Verweise auf nicht existierende
  Secrets/ConfigMaps") nennt Pod, StatefulSet, Volume und Secret in vier Zeilen.
- `make verify-restart` trennt Ingress-Kette und App-Gesundheit in zwei Checks,
  damit dieser Fall nicht als Netzwerkproblem missgedeutet wird.

---

# Architekturbefunde am Broker

Aufgenommen am 2026-09-02 aus einer systematischen Lesung von
`osb-broker-go@afec30e`. Andere Quelle als #1–#11 (Lifecycle-Durchlauf) und #12
(Betrieb): hier wurde kein Verhalten gemessen, sondern Code gelesen. Zwei
Befunde korrigieren dabei frühere Einschätzungen aus diesem Dokument — #15
nennt die tiefere Ursache von #4, #16 zeigt, dass #3 größer ist als dort
beschrieben.

**Wo die Grenze verläuft.** Von 3.859 Zeilen Produktivcode sind ~1.700 tragfähig
und ~1.900 zu ersetzen, und die Grenze läuft zwischen den Schichten, nicht quer
durch sie. Tragfähig ist die Engine `internal/definition/` (887 Zeilen:
Multi-Doc-Apply mit `ObjectRef`-Buchführung, No-Op-Erkennung inklusive
JSON-Zahlnormalisierung `update.go:106`, `SanitizeInstanceName` `render.go:17`,
gjson-Readiness `readiness.go:20`), dazu Metrics und Logging als entkoppelte
Querschnitte und `cmd/osb-checker` (507 Zeilen). Zu ersetzen ist die HTTP-Schicht
(~880 Zeilen), `broker.go` (394), `k8sstate.go` (215) und `store.go` (131).

**Empfehlung:** HTTP- und State-Schicht ersetzen, Engine behalten. Kein
Neuschreiben des Repos — die Engine ist der teure Teil und trägt. Der Grund, warum
sich der Umbau rechnet, ist gerade, dass #3 und #4 *innerhalb* der
Doppelpfad-Struktur ohnehin ein Durchstich durch sechs Dateien sind: man zahlte
fast den Preis des Umbaus und behielte die Struktur, die das Problem erzeugt.

## #13 — Zwei vollständige Broker-Implementierungen nebeneinander

**Schwere:** strukturell, Ursache mehrerer Einzelbefunde · **Repo:** osb-broker-go

Jeder Handler verzweigt zwischen Legacy- und Definitions-Weg:
`service_instances.go:47,75,111,160`, `service_bindings.go:43,78`. Daneben lebt in
`broker.go` ein zweiter, vollständiger Broker mit eigenen `instances`/`bindings`-Maps
(`:16-18`), eigenem `generateCredentials` (`:366`) und einem Fake-Katalog aus
`internal/store/store.go`, dessen zwei Demo-Offerings im Produktivkatalog
erscheinen (`catalog.go:49-67`). #9 ist nicht ein vergessenes Literal, sondern die
Sichtbarwerdung dieser Dopplung.

## #14 — Der ConfigMap-Store verliert Schreibvorgänge

**Schwere:** hoch (stiller Datenverlust) · **Repo:** osb-broker-go · **Gelöst:** ja

`K8sStateStore` hat keinen Mutex (`k8sstate.go:34-37`, im Gegensatz zu
`memoryStateStore`), und `save` liest die `resourceVersion` frisch statt sie aus
`load` mitzunehmen (`:130`). Das Read-Modify-Write-Fenster zwischen `load` (`:139`)
und `save` (`:145`) ist damit unbewacht: zwei überlappende Provisions lesen beide
den alten Stand, der zweite überschreibt den ersten konfliktfrei. Kein 409, kein
Retry. Der Definitions-Pfad läuft zusätzlich ganz ohne `Broker.mu`.

**Warum es nicht auffiel:** Im Handdurchlauf lief nie mehr als ein Request
gleichzeitig. Und in CI wird der ConfigMap-Store nie ausgeführt — `ci.yml:111`
ersetzt `STORE_BACKEND=k8s` durch `memory`. Dasselbe blinde Feld erklärt, warum
#1 und #2 erst auf der Plattform auftraten.


**Gelöst in Phase 5:** Ein Objekt je Datensatz, Schreibzugriffe in
`RetryOnConflict`. Ein Konflikt betrifft jetzt nur den einen Datensatz, an dem
wirklich zwei Schreiber arbeiten, statt das gesamte Dokument.

## #15 — `accepts_incomplete` wird an der falschen Stelle gelesen

**Schwere:** hoch, tiefere Ursache von #4 · **Repo:** osb-broker-go

`types.go:24` modelliert `AcceptsIncomplete` als **Body**-Feld. OSB überträgt den
Wert als **Query-Parameter**. `ShouldBindJSON` (`service_instances.go:16`) füllt
das Feld deshalb nie, und der Zweig in `service_instances.go:42-44` ist
unerreichbarer Code — er kann nie gelaufen sein. Ein `c.Query("accepts_incomplete")`
existiert nirgends, `StatusAccepted` kommt im ganzen Repo null Mal vor, und
`GetLastOperation` (`broker.go:324`) gibt hart `succeeded` zurück, auch für eine
unbekannte Instanz-ID.

Damit ist #4 nicht „antwortet 201 statt 202", sondern: der Async-Pfad ist nie
angebunden worden.

## #16 — Drei Codepfade setzen den Namespace hart auf `default`

**Schwere:** hoch, vergrößert #3 · **Repo:** osb-broker-go · **Gelöst:** ja

**Gelöst:** `instanceNamespace()` ersetzt alle hartkodierten Stellen (Update,
last_operation, Deprovision, Bind, Unbind). Der `InstanceRecord` hat jetzt ein
eigenes Namespace-Feld; der hier vorgeschlagene Weg über `AppliedRefs` ist die
zweite Stufe für Datensätze von vorher, dann `default`.

Der Struct-Teil von #3 sind sechs Zeilen. Der Aufwand liegt woanders:
`service_instances.go:112` (Update), `:161` (LastOperation) und
`definition_instances.go:112` (`targetNamespaceFromQuery` — nimmt einen
`*gin.Context` an, verwendet ihn nicht und gibt `"default"` zurück) ignorieren
`targetNamespace` vollständig.

DELETE- und `last_operation`-Requests haben kein `context` im Payload, die
Zuordnung müsste also aus dem `InstanceRecord` kommen — dem fehlt ein
Namespace-Feld (`engine.go:33-46`).

**Nachtrag 2026-09-02, am RabbitMQ-Durchlauf gemessen:** Die hier zunächst
vermutete Folge — Deprovision findet das CR nicht — tritt **nicht** ein.
`DeprovisionInstance` (`engine.go:168-194`) hat einen Drei-Wege-Fallback, und der
erste Weg geht über `AppliedRefs`; ein `ObjectRef` trägt den Namespace mit
(`operator.go:170-175`). Ein im Space-Namespace angelegtes CR wurde korrekt
gelöscht. Das hartkodierte `"default"` greift also nur, wo es keine Refs gibt.

Gemessen bleibt als Wirkung: `last_operation` sucht in `default`, findet die
Instanz nicht und fällt auf den Legacy-Pfad zurück, der hart `succeeded` mit der
Beschreibung „Operation completed successfully" zurückgibt (`broker.go:324-335`)
— nachweisbar an der Beschreibung, denn der Definitions-Pfad würde
„Readiness evaluated from operator CR status" senden. Der Broker meldet damit
Erfolg für eine Instanz, die er nicht findet. Derselbe Weg gilt für
`UpdateInstance` (`service_instances.go:112`) und für Instanzen, deren
`AppliedRefs` fehlen.

## #17 — Benutzerparameter erreichen das Template nicht

**Schwere:** mittel (fehlende Kernfähigkeit) · **Repo:** osb-broker-go · **Gelöst:** ja

`TemplateData.Parameters` (`render.go:65`) und der Template-Alias `"parameters"`
(`:81`) existierten, wurden aber von keinem Aufrufer gefüllt: `RenderProvision`
(`:89-98`) setzte nur `InstanceID`, `SafeName` und `Plan`.
`Engine.ProvisionInstance` (`engine.go:124`) nahm `parameters` an und verwendete
sie nicht. Plan-Parameter funktionierten, `cf create-service -c '{...}'` nicht.

Behoben in `osb-broker-go` `0f107a2`: ein geprüfter Benutzerparameter überlagert
unter `.plan` den gleichnamigen Planwert, `.parameters` bleibt daneben als reine
Benutzersicht. Dabei fielen zwei weitere Befunde mit — `plan_id` ist im `PATCH`
optional (ein reines Parameter-Update lief vorher in `ErrPlanUnknown`), und die
Parameter werden je Instanz gespeichert, womit `GET /v2/service_instances` sie
meldet und ein wiederholtes `PUT` mit abweichenden Parametern `409` ist. Die
Festlegungen stehen in ADR 0007 des Broker-Repos.

Am laufenden Cluster nachgewiesen: `-c '{"storageSize":"2Gi"}'` legt einen
CNPG-Cluster mit 2Gi an, `-c '{"instances":3}'` ist 400. **Dabei aufgefallen:**
Korifi reicht ein `cf update-service -c` gar nicht an den Broker weiter — es
meldet Erfolg, ohne einen `PATCH` zu schicken. Der Broker-Pfad ist direkt über
`kubectl port-forward` geprüft.

## #18 — HTTP-Status aus Fehlertexten geraten

**Schwere:** mittel · **Repo:** osb-broker-go

`osbErrorStatus` (`errors.go:20-34`) klassifiziert über `strings.Contains` auf
Fehlermeldungen. `respondOSBError` (`:39-49`) macht aus jedem DELETE-Fehler mit
„not found" im Text ein `410` — auch aus „service not found" und „plan not found".
`errors.go:26` verwendet zudem den Fehlernamen
`"RequiresAppInstanceAlreadyExists"`, den die OSB-Fehlerliste nicht kennt.

## #19 — Credentials im Klartext in der State-ConfigMap

**Schwere:** mittel · **Repo:** osb-broker-go · **Gelöst:** ja

`Binding.Credentials` (`broker.go:68`) wird über `PutBinding` in die ConfigMap
geschrieben (`k8sstate.go:117`) — Zugangsdaten in einem Objekt, das kein Secret
ist. Betrifft den Legacy-Pfad; der Definitions-Pfad persistiert keine Credentials
(`registry_adapter.go:17-26`), verliert dafür `Context`, `Parameters` und
`DashboardURL`, sodass `GET /v2/service_instances/{id}` leere Parameter liefert.


**Gelöst in Phase 5:** Die Credentials liegen in einem eigenen Secret, auf das
`spec.credentialsSecret` des Bindings verweist - getrennt per RBAC schützbar
und at rest verschlüsselbar. Das Secret trägt eine OwnerReference auf das
Binding und wird beim Löschen zusätzlich explizit entfernt.

## #20 — Die eigene Konformitätssuite widerspricht dem Code

**Schwere:** mittel (falsches Sicherheitsgefühl) · **Repo:** osb-broker-go

`cmd/osb-checker/checks/checks.go:290-298` verlangt beim wiederholten Provision
mit identischen Parametern `200`. Wird cnpg gewählt — der Regelfall in CI, weil
`ci.yml:104-106` alle Definitionen einspielt — läuft das Provision über
`definition_instances.go:48` und sendet **unbedingt 201**. Der Check
`lifecycle-provision-idempotent` muss also fehlschlagen. Zusätzlich prüft
`broker.Provision` (`broker.go:113-122`) Idempotenz nur über `ServiceID`/`PlanID`,
nicht über `Parameters` — abweichende Parameter ergeben `200` statt `409`.

## #21 — Veraltete und doppelte Angaben in den Definitions und Values

**Schwere:** gering · **Repo:** osb-broker-go

- `redpanda-cluster.yaml:6` trägt `broker.osb.io/status: blocked-on-multi-doc-templates`.
  Multi-Doc ist implementiert (`operator.go:218`, `render.go:104`), und das
  Template selbst ist Single-Doc. Die Annotationen liest der Code ohnehin nicht
  (`definition.go:26-28` kennt nur `Name`), beide markierten Services landen im
  Katalog.
- `deploy/helm/osb-broker-go/values-kind.yaml` (615 Zeilen) dupliziert
  `definitions/` (434 Zeilen) als YAML-Strings und hat doppelte Keys:
  `cnpg-postgresql.yaml` in Zeile 15 **und** 448, `minio-objectstorage.yaml` in 67
  und 500, `redis-standalone.yaml` in 125 und 558 — 10 Einträge für 7 Definitionen,
  die letzten gewinnen.
- Vier der sieben Definitions können nicht binden, weil der Operator kein
  Credential-Secret erzeugt und ein Admin es vorab anlegen müsste
  (`redis-standalone.yaml:53`, `valkey-cluster.yaml:55`, `redpanda-cluster.yaml:80`,
  `seaweedfs-s3.yaml:68`); ein Bind endet dort in `404`
  (`definition_bindings.go:24-31`). `minio-objectstorage.yaml` ist im Broker-README
  als DEPRECATED geführt. Belastbar sind damit CNPG und RabbitMQ.

---

# Befunde aus dem RabbitMQ-Durchlauf

Aufgenommen am 2026-09-02. Zweiter Backing-Service neben CNPG, installiert über
`services/rabbitmq/service.env` (RabbitMQ Cluster Operator v2.22.5). Der
Lifecycle wurde direkt über die OSB-API gefahren (Port-Forward auf den Broker),
nicht über `cf` — dadurch ließ sich `context.space_guid` gezielt setzen und das
Verhalten aus #3 und #16 isoliert beobachten.

**Der Zweck dieses Durchlaufs war die Frage, ob die Engine generisch ist. Sie
ist es.** Ein Operator mit anderer CRD-Gruppe, anderen Condition-Typen und
anderem Credential-Layout brauchte **keine einzige Änderung** an
`internal/definition/`:

- `SanitizeInstanceName` trug (`rabbit-messung-01` → `osb-rabbit-messung-01`).
- Das Template wurde gerendert und das CR im richtigen Namespace angelegt,
  sobald `context.space_guid` mitkam.
- `ExtractCredentials` las das Operator-Secret ohne Anpassung.
- `DeprovisionInstance` räumte CR und State restlos ab.

Das einzige Problem lag in der ServiceDefinition selbst (#22), nicht in der
Engine. Das stützt die Empfehlung aus dem Abschnitt Architekturbefunde: Engine
behalten, HTTP- und State-Schicht ersetzen.

## #22 — Die RabbitMQ-Definition prüft eine Condition, die es nicht gibt

**Schwere:** latent (wird durch den Fix von #4/#15 aktiviert) · **Repo:** osb-broker-go

`definitions/rabbitmq-cluster.yaml` erwartet:

```yaml
readiness:
  statusJSONPath: 'status.conditions.#(type=="Ready").status'
  expectedValue: "True"
```

Der Cluster-Operator setzt aber keine Condition dieses Typs. Gemessen an einem
fertig hochgefahrenen Einzelknoten-Cluster:

```
AllReplicasReady=True
ClusterAvailable=True
NoWarnings=False
ReconcileSuccess=Unknown
```

Nach `readiness.go:28` ist ein fehlender Pfad „nicht bereit", ohne Fehler. Die
Instanz wäre damit **dauerhaft** nicht bereit — sobald Readiness überhaupt
ausgewertet wird. Heute fällt das nicht auf, weil #4/#15 den Async-Pfad nie
erreichen. Wer #4 behebt, bricht damit RabbitMQ, wenn #22 nicht mit behoben ist.

**Vorschlag:** `statusJSONPath` auf `AllReplicasReady` umstellen. `ClusterAvailable`
ist der schwächere Zustand (Service erreichbar, nicht alle Replicas bereit) und
für einen `prod`-Plan mit 3 Knoten das falsche Kriterium. `NoWarnings=False` und
`ReconcileSuccess=Unknown` zeigen zugleich, dass ein naives „alle Conditions
müssen True sein" nicht funktionieren würde.

## #23 — Bind gibt alle Secret-Keys unfiltert durch, auch eine Konfigurationsdatei

**Schwere:** gering · **Repo:** osb-broker-go · **Gelöst:** ja (für Definitionen mit mapping)

**Gelöst in Phase 6:** `spec.bind.mapping` gibt die Zielform vor; ist es
gesetzt, besteht das Binding genau aus den genannten Keys. Die
rabbitmq-cluster-Definition nutzt das und liefert seither weder
`default_user.conf` noch `connection_string`. Definitionen ohne `mapping`
verhalten sich unverändert — das ist die Rückwärtskompatibilität aus 6.3,
nicht ein übersehener Rest.

Der Bind liefert acht Keys, so wie der Operator sie schreibt:

```
connection_string, default_user.conf, host, password, port, provider, type, username
```

`default_user.conf` ist keine Zugangsdaten-Angabe, sondern eine vollständige
RabbitMQ-Konfigurationsdatei (`default_user = …\ndefault_pass = …\n…`). Sie landet
unverändert in `VCAP_SERVICES`.

Das Schema kennt für genau diesen Fall ein Feld — `credentialKeys` in
`schemas/service-definition.schema.json` —, das aber in keiner der sieben
Definitions gesetzt ist (siehe #21) und den Filter in `ExtractCredentials`
(`readiness.go:41`) damit nie aktiviert.

**Vorschlag:** In `rabbitmq-cluster.yaml` `credentialKeys` auf
`[host, port, username, password, connection_string]` setzen. Das ist keine
Engine-Änderung — der Filter existiert und funktioniert, er wird nur nicht genutzt.

## #24 — Ein Definitions-Wechsel wirkt erst nach einem Broker-Neustart

**Schwere:** gering, betrifft die Plattform · **Repo:** korifi-platform · **Gelöst:** ja

Nach `helm upgrade` mit einer geänderten Definitions-ConfigMap servierte der
Broker weiter den alten Katalog: `rabbitmq-cluster` fehlte, obwohl die ConfigMap
korrekt war. Der Broker liest die Definitions beim Start (`LoadFromDir`), und die
Chart-Templates tragen keine `checksum`-Annotation auf dem Pod-Template — ein
Upgrade, das nur die ConfigMap ändert, lässt das Deployment also unberührt.

**Gelöst in:** `make broker-deploy` startet den Broker jetzt explizit neu. Die
saubere Lösung gehört ins Chart (`checksum/definitions`-Annotation) und damit in
die Broker-Arbeit.

## #25 — Korifi kennt keinen Wert für eine broker-eigene CA

**Schwere:** mittel, betrifft die Plattform · **Repo:** korifi-platform · **Gelöst:** ja

Mit der TLS-Terminierung im Broker (`osb-broker-go` Phase 4.5) wurde
`experimental.managedServices.trustInsecureBrokers: false` möglich — Korifi
prüft das Broker-Zertifikat dann wirklich. Der Weg dahin ist aber unbequemer als
erwartet: Korifi bietet **keinen** Helm-Wert, um eine broker-spezifische CA zu
hinterlegen. Für den Container-Registry-Pfad gibt es `containerRegistryCACertSecret`,
für Broker nichts Vergleichbares; das Chart hat auch keine `extraVolumes`.

Damit bleibt nur der Eingriff ins Deployment. Für Namen wie
`osb-broker.osb-broker.svc.cluster.local` kann keine öffentliche CA ausstellen,
also braucht die Plattform eine eigene, und deren Root muss in den Trust-Store
der Korifi-Pods.

**Gelöst in:** `platform/15-pki/` — cert-manager erzeugt die Plattform-CA
(`ca.yaml`, `ClusterIssuer osb-ca-issuer`), zwei Strategic-Merge-Patches legen
sie per `SSL_CERT_DIR` in die Trust-Stores von `korifi-api` und
`korifi-controllers`. `make korifi-trust` wendet sie an und hängt am
`korifi`-Target, damit ein Korifi-Upgrade den Zustand nicht still verliert.
Begründung im Detail: `platform/15-pki/README.md`.

**Zwei Details, die Zeit gekostet haben:**

- `SSL_CERT_DIR` statt eines Mounts nach `/etc/ssl/certs`: ein Verzeichnis-Mount
  dorthin verdeckt die öffentlichen Roots. Go liest die Bundle-Datei **und**
  zusätzlich jedes Verzeichnis aus `SSL_CERT_DIR` und hängt dessen Inhalt an.
- Zwei Patch-Dateien statt einer: ein Strategic-Merge-Patch indiziert Container
  über den Namen, und die beiden Deployments haben unterschiedlich heißende
  Container (`korifi-api` bzw. `manager`). Eine Datei mit beiden Einträgen
  hinge jedem Deployment einen zweiten, leeren Container an.

**Offen:** Ein `extraVolumes`/`caCertSecret` für Broker wäre der richtige Ort
upstream. Solange es fehlt, ist der Patch die einzige deklarative Möglichkeit.

## #26 — Chart mountete das TLS-Secret für den nonroot-Container unlesbar

**Schwere:** blockierend, beim Bauen gefunden · **Repo:** osb-broker-go · **Gelöst:** ja

Beim ersten TLS-Deploy lief der Broker in `CrashLoopBackOff` mit
`tls: read certificate: open /etc/osb/tls/tls.crt: permission denied`. Das
Chart mountete das Zertifikats-Secret mit `defaultMode: 0400`; Secret-Dateien
gehören root, das Image (distroless) läuft aber als `nonroot` (65532).

**Gelöst in:** `deploy/helm/osb-broker-go` — `podSecurityContext` mit
`fsGroup: 65532` und Mode `0440`, statt den privaten Schlüssel im Pod
weltlesbar zu machen. Gefunden nur, weil das neue CI-Gate den Chart-Pfad
tatsächlich im Cluster fährt: `helm template` allein hätte das nie gezeigt.

## #27 — Korifis Workload-Zertifikat matcht keinen Hostnamen

**Schwere:** mittel, betrifft die Plattform · **Repo:** korifi (upstream) · **Umgangen:** ja

App-Routen werden über TLS ausgeliefert, die Verschlüsselung war aber
Dekoration: `curl https://go-hello.apps-127-0-0-1.nip.io/` scheitert (Exit 000),
nur mit `-k` kommt eine 200. Zwei Gründe zugleich:

1. Das Zertifikat ist selbstsigniert (Korifis `selfsigned-issuer` im Namespace
   `korifi`) — keine Kette, der jemand vertrauen könnte.
2. Der Wildcard steht **escaped** im Zertifikat: `CN = \*.apps-127-0-0-1.nip.io`,
   inklusive Backslash, ebenso in `dnsNames`. Damit matcht der Name keinen
   realen Hostnamen, selbst wenn man der CA vertraut.

Punkt 2 ist ein Escaping-Fehler in Korifis Chart-Template — der Wert wird
irgendwo als Shell- oder YAML-String maskiert und landet so im CR.

**Umgangen in:** `make korifi-trust` patcht `korifi-workloads-ingress-cert` auf
den `ClusterIssuer osb-ca-issuer` und setzt `commonName`/`dnsNames` unescaped.
Danach validiert `curl --cacert <plattform-ca>` ohne `-k` (Check in
`verify/06-restart.sh`). Der Patch wird aus `APP_DOMAIN` generiert, damit die
Domain nur in `versions.env` steht.

**Achtung bei Korifi-Upgrades:** anders als der Trust-Patch (der nur Einträge
zu Listen hinzufügt und Helms Three-Way-Merge überlebt) überschreibt ein
`helm upgrade` hier ein Skalar-Feld. Der Patch ist danach weg — deshalb hängt
`korifi-trust` am `korifi`-Target.

**Offen:** upstream gehört das Escaping repariert und ein Wert ergänzt, mit dem
sich der Issuer für die Workload-Zertifikate setzen lässt.

## #28 — Definition-Bindings werden nicht persistiert, `GET binding` liefert 404

**Schwere:** mittel (Verletzung der OSB-Spezifikation) · **Repo:** osb-broker-go · **Umgangen:** nein

Beim Umstieg auf den CRD-Store aufgefallen: nach `cf create-service-key` gegen
`cnpg-postgresql` liefert `cf` korrekt Credentials, aber es entsteht **kein**
`OSBServiceBinding`. Der direkte OSB-Aufruf bestätigt die Ursache:

```
GET /v2/service_instances/<id>/service_bindings/<binding-id>
{"description":"binding not found","error":"NotFound"}   HTTP 404
```

`internal/handlers/definition_bindings.go` liest beim Bind das
Operator-Secret live und gibt es zurück, ruft aber nie `PutBinding`. `GetBinding`
fragt ausschließlich den State Store - für Definition-Services findet er dort
nichts. Die Plattform hält das Binding für vorhanden, der Broker weiß nichts
davon.

Das ist **kein** Effekt von Phase 5; der ConfigMap-Store hatte dieselbe Lücke.
Sie fällt jetzt nur auf, weil sich der Zustand mit `kubectl` ansehen lässt.

Zwei Folgen: `GET binding` verletzt die Spezifikation, und die
Deprovision-Sperre („Instanz hat noch Bindings") greift für Definition-Services
nicht, weil die Liste immer leer ist.

Die eigene Konformitätssuite fängt das nicht, weil ihr Lifecycle-Audit auf den
Legacy-Fake-Service fällt, sobald CNPG nicht im Katalog steht - und der
persistiert seine Bindings sehr wohl. Hängt damit an #20.

## #29 — Korifi entfernt keine Katalogeinträge, die aus dem Katalog verschwinden

`cf marketplace` zeigte fünf Angebote, der Broker stellte drei aus:
`database-service` und `example-service` standen weiter im Marketplace, obwohl
sie im OSB-Katalog seit Längerem fehlen.

Korifis Broker-Reconciler legt aus dem Katalog `CFServiceOffering`- und
`CFServicePlan`-Objekte an und aktualisiert sie bei jedem Abgleich. Was aus dem
Katalog **verschwindet**, entfernt er nicht. An den Labels ist es ablesbar:
`cnpg-postgresql` trägt ein `updated_at` vom letzten Abgleich, `database-service`
keines — der Reconciler hat es nicht mehr angefasst und trotzdem stehen lassen.

Die Objekte tragen **keine** `ownerReferences`, eine Garbage Collection über den
`CFServiceBroker` greift also auch nicht.

**Kein Korifi-Sonderfall.** Dieselbe Lücke hat das echte Cloud Foundry
(`cloud_controller_ng` #1911, „Missing service offerings are not removed upon
`cf update-service-broker`"). Sie geht nicht von selbst weg, und sie trifft
Zielplattformen genauso.

**Folge für einen Entwickler:** er bestellt einen Dienst, den es nicht gibt.
Der Broker antwortet auf `create-service` mit einem unbekannten Service — ein
Fehler, dessen Ursache im Marketplace steht, nicht im Broker.

**Behandlung:** `make broker-catalog-prune` hält Korifis Katalogkopie gegen den
live abgefragten Katalog des Brokers und meldet Verwaistes; `APPLY=1` entfernt
es. Zwei Sicherungen: ein leerer oder unlesbarer Katalog löscht nichts (er sähe
aus wie „der Broker stellt nichts mehr aus"), und ein verwaister Plan, an dem
noch eine Instanz hängt, wird nicht entfernt, sondern gemeldet — das ist ein
Befund, kein Aufräumfall.

`verify/05-broker.sh` prüft jetzt **beide** Richtungen: jede ausgerollte
Definition steht im Korifi-Katalog, und jedes Angebot im Korifi-Katalog ist
ausgerollt. Die zweite Richtung fehlte, und ohne sie fällt der Rückstand nie auf.

## #30 — Der Ziel-Namespace kommt aus der Space-GUID, die es auf echtem CF nicht gibt

Erstes `cf create-service` gegen echtes Cloud Foundry, und es scheitert sofort:

```
Job failed: provision could not be completed: Service broker error:
apply Cluster "osb-a6eea3c6-...": create Cluster "osb-a6eea3c6-...":
namespaces "20eca9c4-3dcd-45ab-a076-ffe900f0a82b" not found
```

Der Broker leitet den Namespace der Operator-Ressourcen aus der Space-GUID ab
(FINDINGS #3/#7/#16). Auf Korifi ging das auf, **weil Korifi je Space einen
Kubernetes-Namespace anlegt**. Echtes Cloud Foundry kennt keine Namespaces —
Spaces sind Datensätze im Cloud Controller, sonst nichts. Auf einem Zielsystem
existiert der Namespace also nie, und jedes Provision scheitert.

**Das ist eine Architekturfrage, kein Bug.** Der Broker braucht eine
Namespace-Strategie, die nicht voraussetzt, dass die Plattform Namespaces
erzeugt. Denkbare Richtungen, alle mit Folgen für die Mandantentrennung:

- ein fester Namespace für alle Instanzen (einfach, hebt die Trennung auf),
- ein Namespace je Org oder Space, **vom Broker selbst angelegt** (braucht das
  Recht, Namespaces zu erzeugen),
- eine Zuordnung, die der Betreiber pflegt (kein Automatismus, aber explizit).

**Erledigt am 2026-09-06.** [ADR 0010](../osb-broker-go/docs/de/adr/0010-instance-namespace.md)
entscheidet es: der Betreiber konfiguriert die Abbildung über ein Template auf
den Provision-Kontext, Vorgabe ist der feste Namespace `osb-instances`, und der
Broker legt keinen an. `make instance-namespace` legt ihn an, die Krücke
`make space-namespace` ist entfallen. Live belegt: `cf create-service` legt den
Cluster in `osb-instances` an, ohne dass jemand vorher einen Space-Namespace
erzeugt hätte.

**Der Live-Lauf zeigte dabei einen Fehler, den kein Test hatte:** das Leserecht
auf Namespaces hing am selben Schalter wie das Anlegen, der Broker konnte in
der Vorgabe nicht einmal prüfen und scheiterte mit `Forbidden`. `get` gilt
jetzt immer, und ein verweigertes Lesen lässt die Prüfung aus statt
abzulehnen — es ist kein Beweis, dass etwas fehlt.

Der Befund ist der erste Ertrag des Plattformwechsels: auf Korifi war er
unsichtbar, weil Korifi genau die Voraussetzung schuf, die ein Zielsystem nicht
schafft.

## #31 — Der Vertrauensanker ist hier nicht prüfbar: der Cloud Controller prüft das Broker-Zertifikat nicht

Die Registrierung des Brokers über `https://` mit einem Zertifikat der
plattformeigenen CA geht durch. Das sieht nach einer Antwort auf die offene
Vertrauensanker-Frage aus und ist keine.

`cloud-controller-config` trägt:

```yaml
skip_cert_verify: true
```

Der Cloud Controller prüft das Zertifikat also gar nicht. Die Registrierung
gelingt mit **jedem** Zertifikat, auch einem, das ein Zielsystem ablehnen
würde. Wer daraus „TLS funktioniert" liest, hat nichts gemessen.

**Was daraus folgt.** Erstens: der Vertrauensanker bleibt offen und gehört
weiter auf die Liste vor der 1.0. Zweitens: diese Plattform *könnte* ihn
beantworten — `skip_cert_verify: false` setzen und die Plattform-CA in den
Trust-Store der Cloud-Controller-Pods legen. Dann prüft echter CC-Code ein
echtes Zertifikat, und das wäre eine belastbare Aussage. Das ist ein möglicher
nächster Ausbau dieser Plattform, kein Mangel des Brokers.

## #32 — Eine CF-App erreicht die Dienste des Brokers nicht (unter Cilium)

> **Geltung:** Der Befund haengt an der CNI. Unter Cilium gilt er, unter Calico
> nicht — dort traegt die Application Security Group, und die Umgehung
> entfaellt. Gemessen am Ende dieses Abschnitts. Diese Plattform faehrt seit
> dem 2026-09-23 Calico (`CNI` in `versions.env`).
>
> Unter Calico gilt das nur, solange der `policy-agent` laeuft. Zwischen dem
> 2026-12-01 und dem 2026-12-05 lief er nicht, und die ASG trug auch unter
> Calico nicht (#38).

Der erste echte Konsument — das Lernspiel — bindet eine `cnpg-postgresql`-Instanz
und kommt nicht an sie heran:

```
Speicherbank antwortet nicht: dial tcp 10.96.234.25:5432: i/o timeout
```

Die Adresse stimmt: `10.96.234.25` ist die ClusterIP des CNPG-Service. Der Name
löst also auf, und die Zugangsdaten sind richtig. **Die Verbindung wird
blockiert.**

Cloud Foundry schottet Anwendungs-Workloads vom Service-Netz des Clusters ab.
Ein Pod im Namespace `cf-workloads` erreicht nicht einmal `kube-dns`:

```
$ kubectl -n cf-workloads run … -- nslookup kubernetes.default.svc.cluster.local
;; connection timed out; no servers could be reached
```

**Das ist korrektes Verhalten der Plattform, kein Defekt.** Eine CF-App soll
nicht im Cluster herumgreifen können. Der Befund liegt bei uns.

### Was daran der Befund ist

**Der Broker gibt Zugangsdaten heraus, die nur innerhalb des Clusters gelten.**
Der Host im Binding ist der blanke Servicename des Operators:

```
host: osb-f7d5a9f7-a53b-4308-8218-d2d6806e01f6-rw
port: 5432
```

Kein Namespace, kein FQDN, keine von außen erreichbare Adresse. Das kommt so aus
dem Secret von CloudNativePG, und die Definition reicht es unverändert durch.

**Auf Korifi fiel das nicht auf**, weil dort Anwendungen als Pods im selben
Cluster liefen und die Abschottung fehlte. Auf einem Zielsystem ist es schlimmer,
nicht besser: bei Tanzu TAS läuft die Anwendung auf einer BOSH-VM, und der
Kubernetes-Cluster steht daneben — dort gibt es überhaupt keinen Weg zu einer
ClusterIP.

### Was es kostet

**Der Broker provisioniert Datenbanken, die eine Cloud-Foundry-Anwendung nicht
benutzen kann.** Der ganze Lebenszyklus ist grün — `create-service`,
`bind-service`, Credentials im `VCAP_SERVICES` — und der eigentliche Zweck des
Bindings wird verfehlt.

Das ist damit gewichtiger als jeder bisher offene Punkt, und es war unsichtbar,
solange niemand die Zugangsdaten wirklich benutzt hat. Genau dafür war das
Dogfooding da.

### Was der Weg dorthin verlangt

Drei Ebenen, und keine davon ist allein Broker-Arbeit:

1. **Der Dienst muss außerhalb des Clusters erreichbar sein** — LoadBalancer,
   NodePort oder ein Gateway mit TCP-Unterstützung. Das entscheidet der
   Betreiber, nicht der Broker.
2. **Das Binding muss diese Adresse ausliefern**, nicht die clusterinterne. Das
   ist Definitionsarbeit (`bind.mapping` schreibt `host` und `uri` um) — und
   der Broker müsste erfahren, welche Adresse gilt.
3. **Die Plattform muss den Weg erlauben.** Bei CF ist das eine Frage der
   Egress-Regeln (`cf security-groups`).

Punkt 3 ist der, den die Entwicklungsplattform hier zusätzlich stellt: selbst
eine erreichbare Adresse hilft nicht, wenn die Security Group der Anwendung sie
nicht freigibt.

### Nebenbefund am Konsumenten, nicht an der Plattform

`database/sql` reicht den Kontext beim **ersten** Verbindungsaufbau nicht an
einen Treiber durch, der nur die alte `Open`-Schnittstelle hat. Ein
`PingContext` mit Deadline blockiert deshalb, bis das Betriebssystem aufgibt;
die Frist gehört als `connect_timeout` in die Verbindungs-URI. Auf einer
abgeschotteten Plattform heißt der Unterschied: Startabbruch statt Fehlermeldung.

### Nachtrag: die Security Group ist nötig und reicht nicht

Der naheliegende und auf produktivem CF **richtige** Weg ist eine Application
Security Group. Durchgespielt:

```
cf create-security-group backing-services rules.json   # 10.96.0.0/16 tcp/5432
cf bind-running-security-group backing-services        # global
cf restart letzter-eintrag
```

**Zwei Zwischenbefunde dabei:**

- **Nur global gebundene Running-Groups werden übersetzt.** Ein
  `cf bind-security-group … --space spike` erzeugte keine Cilium-Regel; erst
  `cf bind-running-security-group` ohne Space tat es.
- Die Regel entsteht dann wirklich: eine `CiliumNetworkPolicy` mit dem Label
  `rule-name: backing-services`, die Egress auf `10.96.0.0/16` und (nach einem
  Nachtrag) `10.244.0.0/16` für Port 5432 erlaubt.

**Und die App kommt trotzdem nicht durch.** Nach mehreren Neustarts mit
nachweislich vorhandener Regel bleibt es bei `i/o timeout`.

Die Erklärung liegt in Ciliums Semantik: **`toCIDR` greift für Ziele
*außerhalb* des Clusters.** Ein Pod oder eine ClusterIP im selben Cluster trägt
eine Cluster-Identität, und CIDR-Regeln matchen sie nicht — dafür bräuchte es
`toEndpoints`. Die ASG-Übersetzung von Cloud Foundry kennt aber nur CIDRs.

**Daraus folgt etwas Grundsätzliches:** auf dieser Plattform kann *keine* ASG
einen clusterinternen Dienst erreichbar machen. Das ist kein Konfigurationsfehler
und keine fehlende Zeile — es ist die Bauform.

### Was der Weg wirklich ist

Damit fällt die Antwort mit der zusammen, die auf Tanzu TAS ohnehin gilt:

> **Der Dienst muss an einer Adresse liegen, die für die Anwendung „außen" ist,
> und das Binding muss genau diese Adresse ausliefern.**

Drei Schritte, und sie verteilen sich sauber entlang des Trennstrichs
([ADR 0011](../osb-broker-go/docs/de/adr/0011-broker-operator-boundary.md)):

| Schritt | Wessen Arbeit |
|---|---|
| Den Dienst je Instanz nach außen legen — `Service` vom Typ `LoadBalancer` neben dem `Cluster`, als zweites Dokument im Provision-Template | **Definition**; die Fähigkeit für mehrteilige Manifeste ist gebaut und hat mit `cnpg-pgvector` einen Nutzer |
| Die vergebene Adresse ins Binding schreiben statt der ClusterIP | **Broker** — und das ist eine echte Lücke: `bind` liest heute nur ein Secret, nicht das `status` eines anderen Objekts |
| Diese Adresse per ASG freigeben | **Betreiber**, und dort greift die ASG dann auch, weil die Adresse „außen" ist |

Auf kind fehlt für Schritt 1 eine LoadBalancer-Umsetzung (MetalLB oder
`cloud-provider-kind`) — Plattformarbeit, kein Broker-Thema.

**Die Lücke im Broker ist Schritt 2** und die einzige, die niemand anders
schließen kann: eine Definition muss sagen können, dass `host` und `uri` aus dem
Status eines Objekts kommen und nicht aus dem Secret des Operators.

### Nachtrag: der vorgeschlagene Schritt 1 trägt nicht — gemessen

Die Tabelle oben behauptet, eine LoadBalancer-Adresse sei für die Anwendung
„außen", und die ASG greife dann. **Das stimmt nicht.** Nachgemessen mit
Ciliums Drop-Monitor, während die App beide Adressen anspricht:

```
drop (Policy denied) flow 0x545495c5 ... file bpf_lxc.c:1370,
  identity 59404->1446: 10.244.2.207:47578 -> 10.244.1.62:5432 tcp SYN
```

Für die ClusterIP **und** für die LoadBalancer-IP `172.18.255.200` entsteht
dieselbe Zeile. Cilium löst den Service auf die Backend-Pod-IP auf, **bevor**
es die Regel auswertet, und prüft dann gegen die *Endpunkt-Identität* des
Ziel-Pods (`1446`). Eine CIDR-Regel kann eine Endpunkt-Identität nie treffen.

Der `ipcache` zeigt, warum der Umweg über eine andere Adresse nichts hilft:

| Adresse | Identität | Bedeutung |
|---|---|---|
| `10.96.234.25` (ClusterIP) | `16777235` | CIDR-Identität — aber vor der Prüfung wegübersetzt |
| `172.18.255.200` (LoadBalancer) | `16777265` | dasselbe |
| `10.244.1.62` (Backend-Pod) | `1446` | Endpunkt-Identität — **das ist, wogegen geprüft wird** |
| `172.18.0.4` (Knoten) | `6` | `reserved:remote-node`, nie von einer CIDR-Regel getroffen |
| `1.1.1.1` | `16777223` | echtes „außen" — dorthin kommt die App durch |

Belegt ist damit auch die Gegenrichtung: die App erreicht `1.1.1.1:443`. Die
CIDR-Maschinerie funktioniert also; sie kann nur kein Ziel im selben Cluster
adressieren.

**Daraus folgt:** LB-IPAM auf kind zu installieren wäre vergebliche Arbeit
gewesen. Cilium bringt es ohnehin mit (`enable-lb-ipam=true`, Pool angelegt,
Adresse vergeben) — es ändert am Ergebnis nichts.

### Was stattdessen gebaut wurde

`network/backing-services-egress.yaml`: eine `CiliumClusterwideNetworkPolicy`,
die den Weg über **Identitäten** statt über Adressen erlaubt — CF-Anwendungen
(`workload-type: app` in `cf-workloads`) dürfen Endpunkte in `osb-instances`
auf 5432/5672/15672 erreichen. Anzuwenden mit `make network`.

Gegenprobe gelaufen: ohne die Regel meldet das Spiel nach 30 s
`GEDÄCHTNIS FLÜCHTIG`, mit ihr `GEDÄCHTNIS DAUERHAFT`. Rätsel 1 ist damit auf
der Plattform lösbar; der Rechner nennt seinen Namen und das Archiv öffnet.

**Der Befund bleibt trotzdem offen.** Die Regel behebt nichts, sie macht den
Defekt hier nur unsichtbar: der Broker liefert weiterhin eine clusterinterne
Adresse aus, und auf Tanzu TAS — Anwendung auf einer BOSH-VM, Cluster daneben —
führt dorthin kein Weg. Offen ist damit die Frage, die vorher hinter Schritt 1
verborgen lag:

> **Soll der Dienst wirklich außerhalb des Clusters liegen?** Das verlangt einen
> Weiterleiter *außerhalb* von Kubernetes (ein Prozess oder Container am
> kind-Docker-Netz, der auf den NodePort zeigt) — erst dann ist die Adresse für
> Cilium „außen", und erst dann greift die ASG. Das ist eine Entscheidung über
> die Bauform der Entwicklungsplattform, keine Zeile Konfiguration.

### Die Ursache liegt in der CNI, nicht in Cloud Foundry — mit Calico traegt die ASG

Gemessen am 2026-09-23 auf `kind-deployment@c3d6df4` (v0.24.0), das seit dem
2026-09-08 Calico als zweite CNI anbietet (`CNI=calico` in `versions.env`).

**Der Befund oben gilt fuer Cilium und nur fuer Cilium.** Unter Calico
funktioniert der Weg, den Cloud Foundry dafuer vorsieht: die Application
Security Group. Die Umgehung in `network/backing-services-egress.yaml` wird
nicht gebraucht, und `make network` ueberspringt sich deshalb selbst, wenn eine
andere CNI laeuft.

**Was der policy-agent daraus macht.** Er uebersetzt `backing-services` in eine
`NetworkPolicy` (projectcalico.org) im Namespace `cf-workloads`, benannt nach
der ASG-GUID, und die Regel bleibt, was sie in der ASG war — eine Adresse:

```yaml
spec:
  egress:
    - action: Allow
      protocol: TCP
      destination:
        nets: [10.96.0.0/16]
        ports: [5432, 5672, 15672]
  selector: cloudfoundry.org/source-type != "STG"
  types: [Egress]
```

Genau daran scheitert Cilium: es loest die ClusterIP vor der Auswertung auf die
Backend-Pod-IP auf und prueft gegen deren Endpunkt-Identitaet, die eine
CIDR-Regel nie trifft. Calico prueft gegen die Zieladresse. Dieselbe ASG, zwei
Ergebnisse.

**Gemessen mit `samples/db-probe`** — einer Anwendung, die absichtlich kein
Postgres spricht: sie liest die Adresse aus `VCAP_SERVICES`, loest den Namen
auf und versucht eine TCP-Verbindung mit fuenf Sekunden Frist. Aufloesung und
Verbindung meldet sie getrennt, weil ein unaufloesbarer Name (#5) und ein
gesperrter Weg (#32) verschiedene Befunde sind. Ihr Health Check haengt nicht
am Ergebnis; sonst meldete die Plattform einen Startabbruch statt eines
Messwerts.

Drei Zustaende, in dieser Reihenfolge gefahren:

| Zustand | Ergebnis |
|---|---|
| ASG gebunden, uebersetzt | erreichbar, **3 ms** |
| ASG geloescht, Policy verschwunden | `dial tcp 10.96.196.246:5432: i/o timeout` nach **5,005 s** |
| ASG neu angelegt, `cf restart` | erreichbar, **3 ms** |

Der mittlere Lauf ist die Gegenprobe: ohne die Regel kommt die Anwendung nicht
durch. Calico setzt also wirklich durch, und der erste Lauf ist kein Ergebnis
fehlender Absicherung.

**Zwei Beobachtungen zur Wirksamkeit, die sich nicht decken.** Das Loeschen der
ASG wirkte ohne Zutun: der Agent entfernte die Policy, und der naechste
Verbindungsversuch derselben laufenden Anwendung lief in den Timeout. Das
Anlegen wirkte erst nach `cf restart` — vorher lieferte der Cloud Controller
dem Agenten die neue Gruppe nicht aus, und ohne Policy blieb der Weg zu.
Entzug greift also sofort, Erteilung erst beim Neustart. Fuer den Betrieb ist
das die unbedenkliche Richtung; `make security-groups` sagt es im Abschluss an.

**Was das fuer ein Zielsystem heisst.** Die Haelfte des Befundes, die an der
CNI hing, ist eine Aussage ueber diese Entwicklungsplattform, nicht ueber Cloud
Foundry — sie faellt mit der CNI. Was davon unberuehrt bleibt, ist die Frage
darunter: Der Broker liefert eine clusterinterne Adresse aus. Hier erreicht sie
die Anwendung, weil Anwendung und Dienst im selben Cluster liegen. Auf Tanzu
TAS liegt die Anwendung auf einer BOSH-VM und der Cluster daneben; dorthin
fuehrt kein Weg, egal welche CNI im Cluster laeuft. Der Netzweg bleibt offen
(ADR 0009), die Umgehung nicht.

---

## #33 — Nach einem Neustart des *Wirts* findet Cilium die Knoten nicht wieder

Aufgenommen am 2026-09-15. Andere Quelle als #12: der stammt aus einem geordneten
`make stop`/`make start`, dieser aus einem **ungeplanten Neustart der Maschine**.

**Beobachtung:** Acht Stunden nach dem Hochfahren steht die Plattform immer noch
nicht. 15 Pods in `CrashLoopBackOff`, 5 in `Error`; `cf` scheitert schon an der
Anmeldung, nicht erst an einem Befehl:

```
$ cf apps
Post "https://login.cf.127-0-0-1.nip.io/oauth/token": EOF
```

Die Abstürze haben alle dieselbe Form — UAA, Cloud Controller, BBS, Auctioneer,
credhub, istio-gateway:

```
lookup nats.cf-system.svc.cluster.local: i/o timeout
```

`postgresql-0`, `nats-0` und `minio` laufen. Der Unterschied ist nicht Glück:
sie brauchen beim Start keine Namensauflösung.

**Ursache, verifiziert in drei Schritten.** Erstens, es ist wirklich DNS und
nicht die Komponente — aus einem Pod auf dem Worker:

```
$ kubectl -n cf-system exec nats-0 -c nats -- getent hosts postgresql.cf-system.svc.cluster.local
(leer, Exit 2)
```

Zweitens, es ist die Strecke zwischen den Knoten: alle `cf-system`-Pods liegen
auf `10.244.1.x` (Worker), CoreDNS auf `10.244.0.x` (Control-Plane), und der
Cilium-Agent des Workers meldet

```
Routing:          Network: Tunnel [vxlan]   Host: Legacy
Cluster health:   1/3 reachable
```

Drittens die Wurzel, im Agenten der Control-Plane:

```
error in controller sync-to-k8s-ciliumendpoint: endpoint sync cannot take
ownership of CEP that is not local: CEP's pod "coredns-974585954-jnn4j",
pod's hostIP "172.18.0.9", cilium nodeIP "172.18.0.8"
```

**Docker hat die Knoten-Adressen beim Neustart neu vergeben.** Die Control-Plane
hieß vorher `172.18.0.9` und heißt jetzt `172.18.0.8`. Die CiliumEndpoint- und
CiliumNode-Objekte tragen noch die alte, der VXLAN-Tunnel formt sich deshalb nie
neu, und ohne Tunnel erreicht kein Pod auf dem Worker das CoreDNS auf der
Control-Plane.

**Warum Warten nicht hilft.** README sagt für `make start`: „Ein paar Minuten
Geduld, einzelne Komponenten brauchen Anläufe." Das gilt hier **nicht**. Der
Zustand ist stabil falsch — nach acht Stunden und über 350 Neustarts des Cloud
Controllers stand er unverändert. Wer nur wartet, wartet unbegrenzt.

**Behebung:** die Cilium-Agenten und CoreDNS neu starten, damit sie sich mit den
aktuellen Knoten-Adressen registrieren. Jetzt `make netz-reparieren`.

Gegenprobe gelaufen: unmittelbar danach löst `getent hosts` aus demselben
Worker-Pod wieder auf (`10.96.179.158`), und die CF-Komponenten kamen ohne
weiteres Zutun hoch. Über fünf Minuten gemessen: **kein einziger Neustart** in
allen 34 Pods, alle bereit — `policy-server` eingeschlossen, der als letzter
zurückkam und den man auf halbem Weg für einen eigenen Defekt halten kann.

**Was das über ein Zielsystem sagt: nichts.** Der Befund fällt ganz in die
Betriebshälfte. Kein TAS läuft auf kind, und keine BOSH-VM bekommt beim Neustart
des Wirts eine neue Adresse von Docker. Er steht hier, weil er die
Entwicklungsplattform acht Stunden gekostet hat, nicht als Aussage über CF.

### Nachtrag: nicht jeder Neustart des Wirts löst das aus — gemessen

Aufgenommen am 2026-09-23. Der Befund oben liest sich, als zerlege jeder
Neustart der Maschine das Netz. Das stimmt nicht, und die Verwechslung ist
teuer: Sie lässt das gewöhnliche Anlaufbild nach dem Einschalten wie einen
Defekt aussehen.

**Der Wirt ist ein Laptop, der abends heruntergefahren wird.** Am 2026-09-23
war der Cluster 20 Boots alt, und das Bild am Morgen war dieses:

- Alle Pods zeigten `Exit Code 255`, `Reason: Unknown`, beendet zur Sekunde des
  Herunterfahrens. Das ist kein Absturz, sondern der Weg, auf dem systemd die
  Docker-Container beendet.
- Die Restart-Zähler sind Vielfache der Boot-Zahl: neun Pods standen auf genau
  **14**, drei auf **28**, einer auf **42**.
- Die dreistelligen Zähler — `cloud-controller` 416, `policy-server` 370,
  `routing-api` 260 — sind Anlaufserien, keine kranken Komponenten. CF erwartet
  die BOSH-Reihenfolge; auf Kubernetes startet alles gleichzeitig, und jede
  Komponente stirbt so lange, bis ihre Gegenstelle antwortet. 416 / 20 Boots
  sind rund 20 Versuche pro Morgen.
- **Alle** Vielstarter hatten ihren letzten Neustart innerhalb der ersten vier
  Minuten nach dem Boot und liefen danach stabil.

**Die Unterscheidung liegt an einer Stelle, und die ist in Sekunden geprüft:**

```
kubectl --context kind-cfk8s get nodes -o custom-columns=\
  'NAME:.metadata.name,IP:.status.addresses[?(@.type=="InternalIP")].address'
docker inspect -f '{{.Name}} {{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' \
  cfk8s-control-plane cfk8s-worker cfk8s-worker2
```

Stimmen die beiden Listen überein, hat Docker dieselben Adressen wieder
vergeben und #33 liegt **nicht** vor — dann ist Warten richtig. Weichen sie ab,
ist `make netz-reparieren` fällig, und Warten hilft nie. Am 2026-09-23 stimmten
sie (`172.18.0.2/3/4`), die `ciliumnodes` trugen dieselben Adressen, und nach
rund 20 Minuten stand die Plattform ohne Eingriff.

**Offen geblieben:** `nfsbroker` fing sich auch danach nicht. Er scheitert an
`Get "https://credhub.cf-system.svc.cluster.local:8844/info": context deadline
exceeded` — zu einem Zeitpunkt, zu dem CredHub seit zwölf Minuten bereit war und
derselbe Name aus einem Nachbar-Pod auf demselben Knoten auflöst und Port 8844
offen ist. Ursache nicht ermittelt. Der nfsbroker wird hier nicht gebraucht; der
Punkt steht, damit er nicht jedes Mal neu untersucht wird.

Eingegrenzt ist er immerhin: Im frisch gebauten Cluster desselben Tages kam er
ohne Zutun hoch — 34 von 34 Pods. Der Zustand entsteht also beim Wiederanlauf
nach dem Neustart des Wirts, nicht beim Aufbau.

---

## #34 — Nach einem Neustart des *Wirts* steht Calico still, weil es kube-proxy ersetzt

Aufgenommen am 2026-10-12. Das Calico-Gegenstück zu #33 und aus derselben
Quelle — ein Neustart der Maschine —, aber mit anderer Ursache und anderem
Ausgang: #33 beschreibt Cilium und ist mit `make netz-reparieren` zu beheben,
ein Target, das unter Calico nicht anwendbar ist.

**Beobachtung:** Anderthalb Stunden nach dem Hochfahren stehen 50 von 57 Pods
auf `Unknown`, während die Knoten `Ready` melden und die Container seit einer
Stunde laufen. `make broker` bricht ab:

```
Error: UPGRADE FAILED: cannot patch "osb-broker" with kind Certificate:
failed calling webhook "webhook.cert-manager.io": context deadline exceeded
```

Der Webhook ist nicht schuld — sein Service hat keine Endpunkte, weil sein Pod
zu den 50 gehört. Alle lebenden Calico-Komponenten scheitern an derselben
Adresse:

```
dial tcp 10.96.0.1:443: connect: connection refused
```

**Verifizierte Ursache, in vier Schritten.** Erstens, der Endpunkt ist richtig
und nicht veraltet — anders als bei #33 liegt es *nicht* an neu vergebenen
Docker-Adressen:

```
$ kubectl get endpoints kubernetes       -> 172.18.0.12:6443
$ docker inspect cfk8s-control-plane     -> 172.18.0.12
$ docker exec cfk8s-control-plane ss -ltn | grep 6443   -> kube-apiserver lauscht
```

Zweitens, niemand übersetzt die ClusterIP. kube-proxy ist abgeschaltet, und
zwar absichtlich:

```
$ kubectl get ds -n kube-system kube-proxy
NAME         DESIRED   NODE SELECTOR
kube-proxy   0         operator.tigera.io/disable-kube-proxy=true
$ docker exec cfk8s-control-plane iptables-save | grep -c 10.96.0.1
0
```

Drittens, der Grund steht in der Installation: `linuxDataplane: BPF`. Calico
fährt im eBPF-Modus und übernimmt die Aufgabe von kube-proxy selbst. Läuft
`calico-node` nicht, übersetzt niemand `10.96.0.1`.

Viertens, daraus wird ein Ring: `tigera-operator` und `calico-typha` brauchen
`10.96.0.1`, um zu starten — also genau das, was erst entsteht, wenn
`calico-node` läuft. Der Ring schließt sich, sobald alle Calico-Pods gleichzeitig
tot sind, und öffnet sich nicht von allein: nach anderthalb Stunden stand
`calico-typha` bei 186 Neustarts, `tigera-operator` bei 199.

**Was NICHT hilft, und warum das festgehalten gehört.** Der dokumentierte
Calico-Ausweg aus diesem Ring ist ein ConfigMap `kubernetes-services-endpoint`
im Namespace `tigera-operator`, das den Komponenten die Knotenadresse statt der
ClusterIP gibt; der Operator liest es über `envFrom` (`optional: true`). Es
wurde angelegt und der Operator neu gestartet. Der Operator läuft danach
tatsächlich durch — der Fehler wandelt sich von `connection refused` zu
Antwortfehlern des API-Servers —, aber er verweigert die Arbeit:

```
bpfNetworkBootstrap is Enabled but the requirements are not met:
kubernetes service endpoint is defined by the kubernetes-service-endpoints ConfigMap
```

Diese Installation trägt `bpfNetworkBootstrap: Enabled` — Calico bringt für
genau dieses Henne-Ei-Problem einen eigenen Mechanismus mit, und das ConfigMap
schaltet ihn ab. Der dokumentierte Ausweg ist hier also der falsche.

**Was half:** die Pods im Zustand `Unknown` zu entfernen. Sie sind Leichen, die
niemand ersetzt — `status.phase` steht auf `Running`, nur ihre Conditions sind
unbekannt, weshalb auch `--field-selector=status.phase!=Running` sie nicht
findet. Nach `kubectl delete pod --all --force --grace-period=0` in
`calico-system` kam `calico-typha` hoch, nach dem Rücknehmen des ConfigMaps
auch `calico-node`, und danach erholte sich der Cluster ohne weiteres Zutun:
50 `Unknown` wurden zu 50 `Running`, CF eingeschlossen.

**Nachgetragen am 2026-10-31 — die Gegenprobe ist gelaufen, und sie fiel
negativ aus.** Ein zweiter Kaltstart, diesmal ohne jeden Umweg: das ConfigMap
war nirgends im Cluster (`kubectl get cm -n tigera-operator` zeigt nur
`istio-ca-crl`, `istio-ca-root-cert`, `kube-root-ca.crt`). 50 von 57 Pods tot.
**Das Wegräumen der Leichen allein genügt nicht.** Zwei Dinge kamen dazu, und
beide stehen jetzt im Target.

*Erstens, die Leichen sahen anders aus als beim ersten Mal.* Die Erkennung
suchte Pods **ohne** Ready-Condition. Am kalten Wirt tragen sie eine — auf
`False` mit `reason: ContainersNotReady` —, und jeder Container meldet
`terminated` mit `reason: Unknown`. Der kubelet schweigt also nicht, er sagt
etwas. `netz-reparieren-calico` meldete deshalb "0 entfernt" und lief danach in
seinen Timeout. Die Erkennung prüft jetzt beide Formen.

*Zweitens, und das ist die eigentliche Ursache:* Nach dem Wegräumen scheiterte
`install-cni` weiter an `dial tcp 10.96.0.1:443: connect: connection refused`.
Der Init-Container `ebpf-bootstrap` meldete dabei Erfolg:

```
init/calico-init_linux.go 126: Included kubernetes service (10.96.0.1:443)
  and endpoints (172.18.0.12:6443) in the Nat Maps.
$ kubectl get endpoints kubernetes     -> 172.18.0.11:6443
$ docker inspect cfk8s-control-plane   -> 172.18.0.11
$ docker inspect cfk8s-worker          -> 172.18.0.12
```

Er programmierte die NAT-Map auf den **Worker**. Die Adresse steht fest im
DaemonSet, als `KUBERNETES_APISERVER_ENDPOINTS` am Init-Container, gesetzt vom
`tigera-operator` — und Docker hatte sie beim Neustart neu vergeben. Damit ist
die Wurzel **dieselbe wie bei #33**, eine veraltete Docker-Adresse; sie trifft
unter Calico nur eine andere Stelle. Das korrigiert zu Beginn von
`netz-reparieren-calico` jetzt ein eigener Schritt, mit dem Endpoints-Objekt
als Quelle der Wahrheit. Sobald der Operator läuft, schreibt er die Variable
ohnehin selbst — der Eingriff hält nur, bis das Richtige wieder greift.

Danach erholte sich der Cluster ohne weiteres Zutun: 56 von 57 Pods laufend
(der `nfsbroker` blieb stehen, siehe unten). Das Target läuft seither
idempotent durch, die Gegenprobe im Skript — löst ein Dienstname in `nats-0`
wieder auf? — ist grün. Der Vermerk im Target ist damit weggefallen.

**Was sich daraus für #33 und #34 zusammen ergibt:** Beide Befunde sind
derselbe Vorgang. Ein Neustart des Wirts vergibt Docker-Adressen neu, und was
diese Adressen zwischengespeichert hat, zeigt danach ins Leere — unter Cilium
die Endpunkt-Objekte, unter Calico eine Env im DaemonSet. Wer eine dritte CNI
aufsetzt, sucht zuerst nach genau dieser Stelle.

## #35 — Nach 24 Stunden Laufzeit antwortet jede Route mit 526, die App läuft weiter

Aufgenommen am 2026-11-21. Beim ersten Push von `cf-wger` aufgefallen, an den
schon laufenden Apps.

**Beobachtung:** Alle Apps im Space `spike` sind `running`, `cf apps` und
`make status` melden nichts. Jede Route antwortet trotzdem:

```
$ curl -si http://go-hello.apps.127-0-0-1.nip.io/
HTTP/1.1 526 Unknown
x-cf-routererror: endpoint_failure (tls: failed to verify certificate: x509:
  certificate has expired or is not yet valid: current time 2026-11-21T11:03:09Z
  is after 2026-11-20T16:22:39Z)
server: istio-envoy
```

Per HTTPS ist es ein 503 `no_endpoints`. Die Instanz war seit
2026-11-19T16:22Z gestartet; das Zertifikat, das der Gorouter ablehnt, lief
genau 24 Stunden danach ab. Es ist das Instanz-Zertifikat, mit dem der
Gorouter die Verbindung zum Container absichert, nicht das der Route.

**Gegenprobe:** `cf restart go-hello`, fünf Sekunden später antwortet die
Route mit 200. Eine neue Instanz bekommt ein neues Zertifikat.

**Ursache:** Nicht abschließend verifiziert. Das Instanz-Zertifikat ist auf
24 Stunden ausgestellt, und niemand erneuert es vor Ablauf — ob die
Erneuerung auf dieser Plattform fehlt oder scheitert, ist nicht gemessen.
Hypothese, bitte prüfen: der Rep erneuert die Instanz-Credentials nicht.

**Folge für den Betrieb:** Eine App, die länger als einen Tag läuft, ist
nicht erreichbar, bis sie neu gestartet wird. `make status` sieht das nicht,
weil es Pods und Prozesse prüft, keine Route.

**Vorschlag:** Erstens `verify` um eine Routenprobe erweitern (ein `curl`
gegen eine laufende Sample-App). Zweitens die Zertifikatslaufzeit und die
Erneuerung im Rep nachsehen, bevor eine Verlängerung der Laufzeit das
Symptom nur verschiebt.

## #36 — CNB-Staging wird bei 4 GB flüchtigem Speicher geräumt, obwohl das Droplet 392 MB hat

Aufgenommen am 2026-11-21, beim Umstellen von `cf-wger` auf `--lifecycle cnb`.

**Beobachtung:** `cf push --lifecycle cnb` mit `paketobuildpacks/python` baut
durch, exportiert und lädt das Droplet hoch — und scheitert dann mit
`StagingError: staging failed`, `Exit status 137`. Das kleine Sample
`python-hello` schafft es, `wger-web` nicht. Mehr Speicher (1, 2, 4 GB)
ändert nichts.

**Ursache, verifiziert:** Nicht Speicher, sondern Platte. Die Zelle legt
Staging-Container als Pods in `cf-workloads` an, mit
`ephemeral-storage`-Limit gleich der Staging-Platte (4 GB,
`minimum_staging_disk_mb` im capi-Chart). Kubernetes meldet:

```
Warning  Evicted  pod/2650fef4-…  Pod ephemeral local storage usage exceeds
                                  the total limit of containers 4294967296.
```

Beim CNB-Export liegen gleichzeitig unter `/tmp`: die Layer (bei wger
~1,3 GB, davon 337 MB CPython von Paketo und 306 MB `lingua`), die
Cache-Kopie derselben Layer, `cache-output.tgz` (597 MB) und das Droplet
(392 MB). Der klassische Buildpack hat keinen Cache-Export dieser Form und
kam mit 4 GB aus.

**Behebung:** `cf/capi-overrides.yaml` setzt
`cloudController.configOverrides.staging.minimum_staging_disk_mb: 8192`,
eingespielt über `make cf-staging-disk` (helm upgrade mit `--reuse-values`).
(Seit 2026-12-20 heißt das Target `make cf-overrides`, `make cf-up` ruft es selbst auf; nach dem
Neuaufbau vom 2026-12-01 fehlte der Wert, bis B1 der Basis-Image-Regeln ihn wieder setzte.)
Gegenprobe im Secret `cloud-controller-config`: der Wert steht, der
Cloud Controller ist neu ausgerollt. (Bis 2026-12-20 galt: `make cf-up` kennt
die Datei nicht, nach einem Neuaufbau musste das Target erneut laufen.)

**Nebenbefund:** `heroku/buildpack-python:7.1.0` liefert einen Python-Layer
von 47 MB (Paketo: 337 MB, davon 126 MB Testsuite und 47 MB statische
Bibliothek). Gemessen am Sample `python-hello`, beide laufen.

## #37 — Die PostgreSQL-Version kam vom Operator, nicht vom Katalog; drei Majors gemessen

Aufgenommen am 2026-11-22, beim Bau des Versionsfensters für `cnpg-postgresql`
(osb-broker-go, ADR 0012).

**Beobachtung:** Die Definition `cnpg-postgresql` nannte kein Image. Die
laufende Instanz `wger-db` fuhr `18.4-system-trixie` — die Vorgabe von
CloudNativePG 1.30.0 —, der Katalog sagte nur „PostgreSQL". CloudNativePG
1.30.2 (17.11.2026) bringt 18.7 als Vorgabe mit; nach dem Operator-Update
hätte eine neue Instanz eine andere Version bekommen als die daneben, ohne
dass eine Zeile des Katalogs sich geändert hätte. PostgreSQL 19 ist seit dem
19.11.2026 da.

**Ursache, verifiziert:** `spec.imageName` fehlte im Template, und
CloudNativePG setzt dann das Image seines eigenen Builds. Gegenprobe: ein
Cluster mit `imageCatalogRef` auf einen `ClusterImageCatalog` bekam genau das
Image des Katalogeintrags (17.12, 18.7, 19.0 — je nach `major`), `SELECT
version()` bestätigt es.

**Behebung:** Die Major ist ein Plan-Parameter `majorVersion` mit `oneOf`
17/18/19 (Vorgabe 18), das Image kommt aus einem `ClusterImageCatalog`, den
das Chart des Brokers mitliefert (`postgresImageCatalog`); die Tags stehen
in `versions.env` (`PG17_IMAGE` …), `make broker-images` rendert sie als
Chart-Werte, `verify/05-broker.sh` prüft den Katalog. Operator auf 1.30.2.
Gegenprobe der Grenze:

```
$ cf create-service cnpg-postgresql small pg-16 -c '{"majorVersion":"16"}'
… parameter "majorVersion" in plan "small" must be one of [17, 18, 19], got "16"
```

**Gemessen, Major-Wechsel per `cf update-service -c '{"majorVersion":"18"}'`**
(Stillstand vom Befehl bis `Cluster in healthy state`):

| Daten | Instanzen | Sprung | bis Primary | bis alle Replikas | Zeilen danach |
|---|---|---|---|---|---|
| 16 MB | 1 | 17 → 18 | 51 s | — | 100 000 = vorher |
| 16 MB | 1 | 18 → 19 | 51 s | — | 100 000 = vorher |
| 1,5 GB | 1 | 17 → 18 | 56 s | — | 10 000 000 = vorher |
| 456 MB | 3 | 17 → 18 | 50 s | 94 s | 3 000 000 = vorher |

Der Job `<primary>-major-upgrade` (`pg_upgrade --link`) läuft jeweils rund
30 s, unabhängig von der Datenmenge; die Replikas werden danach per
`<n>-join` neu geklont, und das skaliert mit den Daten. Planerstatistiken
(`pg_stats`) überstehen den Wechsel, Zähler (`pg_stat_user_tables`) nicht.

**Gemessen, kein Major-Wechsel:** `cf upgrade-service wger-db` hob die
Bestandsinstanz auf den Katalogeintrag (18.4 → 18.7): 17 s Neustart, 103
Tabellen danach wie vorher. `cf upgrade-service` an einer Instanz, deren
Objekt schon dem Plan entspricht, hebt nur den Stand (`generation` bleibt 1).

**Gemessen, Katalog weg:** Der Katalog wurde gelöscht, während `wger-db`
darauf verwies. PostgreSQL nahm weiter Verbindungen an (`pg_isready`), das
Image blieb 18.7 — aber der Cluster meldete `Ready=False` mit dem Ereignis
`DiscoverImage: catalog ClusterImageCatalog/postgresql not found`. Für den
Broker heißt das: bestehende Bindings laufen, ein neues Provision liefe in
den Readiness-Timeout. Nach dem Neuanlegen durch Helm war der Cluster binnen
Sekunden wieder `healthy`. Deshalb liefert das Chart den Katalog selbst und
verweigert das Rendern ohne ihn.

**Nebenbefund 1:** Cloud Foundry meldet `update succeeded` nach 6 s, die
Datenbank steht danach noch 45 s. Der Broker beantwortet das Update synchron,
sobald das Objekt geschrieben ist. Ein asynchrones Update mit `last_operation`
wäre der Weg des Protokolls — Broker-Arbeit, in der ROADMAP.

**Nebenbefund 2:** Das Operator-Update 1.30.0 → 1.30.2 hat **jeden**
Instanz-Pod neu erzeugt (alle `startTime` innerhalb von 30 s nach dem
Rollout), bei drei Instanzen rollierend mit Switchover, bei einer Instanz als
Neustart ohne Switchover. Unter einer Minute, aber nicht null: ein
Operator-Update ist auf dieser Plattform ein Wartungsvorgang für alle
Datenbanken.

---

## #38 — Der Loopback-Aufbau liess den policy-agent weg, und die ASG wirkte nicht

Aufgenommen am 2026-12-05 aus Issue #1 im Repo.

> **Geltung:** Betrifft diese Entwicklungsplattform, nicht Cloud Foundry und
> nicht den Broker. Eine Aussage über das Zielsystem folgt daraus nicht. Es
> ist die Hälfte „Betrieb“ der Unterscheidung in CLAUDE.md, und zwar die
> dieser Plattform, nicht die von TAS.

**Beobachtung:** Eine CF-App startet, ihr HTTP-Health-Check antwortet, aber
die gebundene PostgreSQL-Instanz erreicht sie nicht: Name aufgelöst, TCP 5432
im Timeout. `make verify` war grün, `cf security-groups` zeigte
`backing-services` global gebunden. Gemessen mit `make asg-probe`:

| Zustand | DB 5432 | K8s-API 443 (Gegenprobe) | Calico-Policy in `cf-workloads` |
|---|---|---|---|
| vorher (ohne policy-agent) | Timeout | Timeout | keine |
| nach `make cf-networking` | erreichbar | Timeout | vorhanden, nach ASG-GUID |

**Ursache, verifiziert:** `ops/cf-up.sh` setzt seit `6d26429` (2026-12-01)
`INSTALL_OPTIONAL_COMPONENTS=false`. Im Upstream (`helmfile.yaml.gotmpl`)
hängen `cf-networking` und `policy-agent` an genau diesem Schalter. Ohne den
Agenten übersetzt niemand die ASG in eine `NetworkPolicy`, und die
`GlobalNetworkPolicy` `public-networks` des Upstreams sperrt das Service-Netz.
Die Messung in #32 vom 2026-09-23 lief noch mit Agent. Deshalb war dort von
diesem Fehler nichts zu sehen.

**Behebung:** `ops/cf-networking.sh` (`make cf-networking`) installiert genau
diese zwei Releases mit `INSTALL_OPTIONAL_COMPONENTS=true` nach, so wie es
cf-up schon für credhub tat. cf-up ruft das Skript auf, und ein bestehender
Cluster zieht es ohne Neuaufbau nach. Ein zweiter Lauf erzeugt dieselben
Manifeste und startet keine Pods neu. Der postsync-Hook des Upstreams leitet
dabei einmalig `apps.internal` in CoreDNS an bosh-dns weiter.

**Warum es grün aussah:** verify prüfte unter Calico nur die Bindung der ASG,
nicht ihre Übersetzung. Jetzt prüft `verify/05-broker.sh` zusätzlich, dass
`policy-server` und `policy-agent` bereit sind. `make asg-probe` prüft beide
Richtungen über eine echte App: Der erlaubte Weg geht auf, ein nicht
freigegebener Port im selben Netz bleibt zu. Ohne die zweite Richtung sähe
eine breite Egress-Freigabe genauso grün aus wie die enge Regel.

## #39 — Paketo-Buildpacks auf den CF-Stacks: Go, Node.js, Python, Java ja – nginx, Ruby, PHP, .NET nein

Aufgenommen am 2026-12-20, Stufe B3 der Basis-Image-Regeln (`docs/basis-images-entwurf.md`).

> **Geltung:** Betrifft das Zusammenspiel von Cloud Foundry (Lifecycle `cnb`) mit den Paketo-Buildpacks auf den
> Stacks `cflinuxfs4`/`cflinuxfs5`, gemessen auf dieser Plattform. Ob ein anderes CF dasselbe zeigt, ist nicht
> gemessen.

**Beobachtung:** `cf push --lifecycle cnb -b docker://docker.io/paketobuildpacks/<name>:<tag> -s cflinuxfs5`
mit den `*-hello`-Apps aus `cfk8s-samples` (Space `system/basis-samples`):

| App | Buildpack | `cflinuxfs5` | Push (Staging + Start) | Droplet |
|---|---|---|---|---|
| go-hello | go 4.25.0 | läuft | 63–88 s | 8,6 MB |
| nodejs-hello | nodejs 11.2.0 | läuft | 72–78 s | 97 MB |
| python-hello | python 2.73.0 | läuft | 102–217 s | 96 MB |
| java-hello | java 25.0.0 | läuft | 91–100 s | 92 MB |
| procfile-hello | procfile 5.15.10 | läuft nach Umstellung auf perl (s. u.) | 22 s | nicht gemessen |
| static-hello | web-servers 5.0.0 (nginx 1.5.0) | Build bricht ab | – | – |
| ruby-hello | ruby 3.7.1 (mri 2.0.20) | Build bricht ab | – | – |
| php-hello | php 3.11.0 | Build bricht ab | – | – |
| dotnet-hello | dotnet-core 6.0.0 | Build bricht ab | – | – |

Die Abbrüche melden alle dieselbe Form, auf `cflinuxfs4` ebenso (nginx, Ruby, PHP gegengeprüft):

```
failed to satisfy "nginx" dependency version constraint "1.31.*": no compatible versions on "cflinuxfs5" stack. Supported versions are: []
failed to satisfy "ruby" dependency version constraint "3.4.*": no compatible versions on "cflinuxfs5" stack. Supported versions are: []
failed to satisfy "php" dependency version constraint "8.4.*": no compatible versions on "cflinuxfs5" stack. Supported versions are: []
failed to satisfy "icu" dependency version constraint "*": no compatible versions on "cflinuxfs5" stack. Supported versions are: []
```

.NET kommt dabei weiter als die anderen: Mit `net8.0` gibt es kein passendes SDK (angeboten werden auf
`cflinuxfs5` nur 10.0.405 und 11.0.101); mit `net10.0` wird das SDK installiert, dann fehlt ICU.

**Ursache, nicht gesichert:** Die Meldungen sprechen dafür, dass Paketo vorkompilierte Laufzeiten (nginx, Ruby,
PHP, ICU) nur für seine eigenen Stacks führt und für die Stack-Namen von Cloud Foundry keine Version findet; Go,
Node.js, Python und Java liefern ihre Laufzeiten offenbar unabhängig vom Stack. Im Quelltext der Buildpacks ist
das nicht nachgesehen.

**Weitere Messpunkte:**

- `cflinuxfs5` ist Ubuntu 24.04.4 und bringt `perl` und `nc` mit, aber kein `python3` (gemessen per `cf ssh`).
  `procfile-hello` nutzte `python3 -m http.server` aus dem Paketo-Run-Image `run-jammy-full`; es nutzt jetzt
  einen kleinen Perl-Server (`server.pl`, nur Kernmodule).
- CF führt die Buildpack-Angabe einer CNB-App wörtlich als `docker://docker.io/paketobuildpacks/<name>:<tag>`
  in `lifecycle.data.buildpacks`, auch mit angehängtem `@sha256:…`; der Push mit Tag und Digest läuft. Diese Form
  erkennt `make basis-check` (R5).
- Jedes Staging lädt das Buildpack-Image neu von Docker Hub. Ein Lauf brach nach sechs Minuten mit
  `failed to download buildpacks … connection reset by peer` ab, der zweite lief. Docker Hub begrenzt anonyme
  Abrufe; bei vielen Pushes ist das ein Risiko (Spiegel oder Cache nicht eingerichtet).
- Gegenprobe Heroku (nur gemessen, nicht übernommen): `heroku/buildpack-ruby:13.0.1` baut Ruby auf `cflinuxfs5`
  (Start scheiterte, weil ohne Procfile-Buildpack `rackup` erwartet wird); `heroku/buildpack-php:1.9.0` verlangt
  `composer.json` und `composer.lock`. Heroku steht nicht auf der Liste erlaubter Buildpack-Quellen (R5).

**Folge:** `make cnb-samples` pusht die fünf laufenden Apps (gepinnt in `versions.env`, `CNB_*_BUILDPACK`).
static-hello, ruby-hello, php-hello und dotnet-hello bleiben ohne CNB-Weg; sie laufen seit 2026-12-20 mit den
klassischen Buildpacks (#40).

## #40 — Klassische Buildpacks für nginx, Ruby, PHP und .NET laufen auf cflinuxfs5

Aufgenommen am 2026-12-20, Folge von #39 (Entscheidung des Nutzers: Variante b, klassische Buildpacks).

> **Geltung:** Betrifft die klassischen CF-Buildpacks aus `ghcr.io/cloudfoundry/k8s/<name>-buildpack` auf dieser
> Plattform, Stack `cflinuxfs5`. Gemessen mit den `*-hello`-Apps aus `cfk8s-samples`.

**Beobachtung:** Alle vier Images enthalten je ein Paket für `cflinuxfs4` und `cflinuxfs5`. `make cf-buildpacks`
legt sie an (vorher nicht installiert; je Stack ein Eintrag, Positionen 9–16), ein zweiter Lauf tauscht nur die
Pakete (weiter 16 Einträge). `make cnb-samples` pusht die Apps mit `--lifecycle buildpack -b <name>_buildpack`:

| App | Buildpack | `cflinuxfs5` | Push (Staging + Start) |
|---|---|---|---|
| static-hello | nginx_buildpack 1.2.44 | läuft, ohne Änderung am Beispiel | 26 s |
| ruby-hello | ruby_buildpack 1.11.6 | läuft nach Procfile (s. u.) | 64 s |
| php-hello | php_buildpack 5.1.8 | läuft, ohne Änderung am Beispiel | 63 s |
| dotnet-hello | dotnet_core_buildpack 2.4.57 | läuft, ohne Änderung am Beispiel (net8.0) | 100 s |

Droplet-Größen sind nicht gemessen.

**Messpunkte:**

- Laut `manifest.yml` der Pakete für `cflinuxfs5`: dotnet-core führt SDK 8.0, 9.0, 10.0 und 11.0 (Standard 8.0.x) –
  anders als Paketo (#39) ist net8.0 dabei; ruby führt Ruby 3.3, 3.4, 4.0 (Standard 3.4.x); php führt PHP 8.2–8.5
  (Standard 8.3.x); nginx führt 1.30 und 1.31 (Standard 1.30.x).
- `static-hello` bringt eine `nginx.conf` mit `{{port}}` mit; daran erkennt der nginx-Buildpack die App. Deshalb
  nginx_buildpack, nicht staticfile_buildpack (der erwartet eine `Staticfile`).
- `ruby-hello`: Staging lief, der Start scheiterte mit `bundler: command not found: rackup` – ohne Procfile startet
  der klassische Ruby-Buildpack `bundle exec rackup`, und `rackup` gehört ab Rack 3 nicht mehr zu `rack`. Abhilfe im
  Beispiel: `Procfile` mit `web: bundle exec puma -C config/puma.rb`.
- Die erwarteten Antworttexte der Beispiele (`EXPECT_BODY`) nennen weiterhin Paketo-Namen; sie sind fester Text im
  Quelltext der Apps und belegen nur, dass die App antwortet.
- In `ruby-hello` beschreiben die Kommentare im `Gemfile` und `EXPECT_BUILDPACK` in `smoke.env` noch den
  Paketo-Weg (mri, ClusterBuilder). Die Plattform-Skripte lesen `EXPECT_BUILDPACK` nicht; der klassische Weg hängt
  davon nicht ab.

**Folge:** `make cnb-samples` pusht alle neun `*-hello`-Apps: fünf mit CNB, vier klassisch. Klassische Buildpacks
auf `cflinuxfs5` sind nach der geänderten Regel (Nutzer, 2026-12-20; Entwurf Vorgabe 5) ohne Ausnahme erlaubt;
Versionen in `versions.env` (`NGINX_`, `RUBY_`, `PHP_`, `DOTNET_CORE_BUILDPACK_TAG`), `make buildpack-check` zeigt neuere.
