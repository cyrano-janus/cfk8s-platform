# Entwicklungsplattform: echtes Cloud Foundry auf kind, plus der eigene
# OSB-Broker und die Operatoren, die er bedient.
#
# WAS HIER LÄUFT UND WAS NICHT
#
# Cloud Foundry selbst rollt `cloudfoundry/kind-deployment` aus — die echten
# Komponenten, cloud_controller_ng (capi), UAA, Diego, gorouter, credhub,
# loggregator. Dieses Repo baut das NICHT nach; es klont den Upstream auf einen
# gepinnten Commit (cf/) und ruft ihn auf.
#
# Was hier gebaut wird, ist alles daneben: die PKI für Broker-TLS, die
# Service-Operatoren, der Broker selbst, seine Registrierung, und die
# Akzeptanzprüfungen, die sagen, ob das Zusammenspiel trägt.
#
# Alle Versionen stehen in versions.env, keine zweite Stelle.

SHELL := /usr/bin/env bash
.DEFAULT_GOAL := help

include versions.env
export

CTX     := kind-$(KIND_CLUSTER_NAME)
KUBECTL := kubectl --context $(CTX)
HELM    := helm --kube-context $(CTX)
CF_STATE_DIR ?= $(HOME)/.local/state/cfk8s-platform
# An existing deployment can select its pinned checkout via this local link.
CF_DIR ?= $(if $(wildcard $(CF_STATE_DIR)/current-upstream/.git),$(CF_STATE_DIR)/current-upstream,cf/kind-deployment)

# Der Upstream wird ueber diesen Symlink aufgerufen, nicht ueber CF_DIR.
#
# scripts/init.sh baut seine Docker-Aufrufe mit einem ungequoteten pwd-Aufruf:
#   docker run --rm -v <pwd>/temp/certs:/certs alpine/openssl
# Dieses Arbeitsverzeichnis heisst "Claude DEV" - mit Leerzeichen. Das Argument
# zerfaellt dann in zwei Worte, und docker bricht mit "invalid reference format"
# ab, bevor ein einziges Zertifikat entsteht. Ein Symlink ohne Leerzeichen macht
# den Pfad, den das Skript sieht, harmlos; cd haelt ihn logisch fest, und Docker
# loest ihn beim Binden auf.
#
# Den Upstream zu patchen scheidet aus: er wird hier aufgerufen, nicht nachgebaut
# (CLAUDE.md, Regel 4), und ein Patch waere nach dem naechsten cf-clone weg.
CF_LINK ?= $(HOME)/.cache/cfk8s-upstream

# Der Observability-Cluster ist ein ZWEITER Cluster. Jeder Zugriff dorthin
# nennt seinen eigenen Kontext - dieselbe Regel wie fuer die Plattform, nur
# ein anderes Ziel. Die Skripte in ops/ tun es ebenso.
OBS_CTX     := kind-$(OBS_CLUSTER_NAME)
OBS_KUBECTL := kubectl --context $(OBS_CTX)
CM_URL  := https://github.com/cert-manager/cert-manager/releases/download/$(CERT_MANAGER_VERSION)/cert-manager.yaml
CF_API  := https://api.cf.127-0-0-1.nip.io

# BROKER_DEFINITIONS steht in versions.env in Anführungszeichen, damit die
# Shell-Skripte es als eine Variable lesen. Make übernimmt sie wörtlich - ohne
# dieses subst wäre der ganze String EIN Wort.
BROKER_DEFS := $(subst ",,$(BROKER_DEFINITIONS))

## help: diese Übersicht
help:
	@grep -hE '^## ' $(MAKEFILE_LIST) | sed 's/## /  /' | sort

# ---------------------------------------------------------------- Cloud Foundry

## cf-clone: kind-deployment auf den gepinnten Commit klonen
cf-clone:
	@if [ ! -e "$(CF_DIR)/.git" ]; then \
	   echo ">> klone $(CF_KIND_REPO)"; \
	   mkdir -p -- "$$(dirname -- "$(CF_DIR)")" && git clone -q -- "$(CF_KIND_REPO)" "$(CF_DIR)"; \
	 fi
	@changes=$$(git -C "$(CF_DIR)" status --porcelain --untracked-files=no) || exit 1; \
	 test -z "$$changes" || { echo 'Upstream hat lokale Änderungen.' >&2; exit 1; }; \
	 (git -C "$(CF_DIR)" cat-file -e '$(CF_KIND_COMMIT)^{commit}' 2>/dev/null || \
	  git -C "$(CF_DIR)" fetch -q '$(CF_KIND_REPO)' '$(CF_KIND_COMMIT)') && \
	 git -C "$(CF_DIR)" checkout -q --detach '$(CF_KIND_COMMIT)'
	@echo "   $(CF_DIR) auf $(CF_KIND_COMMIT)"

## cf-link: leerzeichenfreier Pfad auf den Upstream (Begruendung bei CF_LINK)
cf-link: cf-clone
	@mkdir -p -- "$$(dirname -- "$(CF_LINK)")"
	@ln -sfnT -- "$$(realpath -- "$(CF_DIR)")" "$(CF_LINK)"
	@echo "   $(CF_LINK) -> $(CF_DIR)"

## cf-tools: lokale Buildpack-Werkzeuge prüfen und Upstream-Pfad vorbereiten
cf-tools: cf-link
	@command -v yq >/dev/null && command -v crane >/dev/null

## cf-plan: kind-Konfiguration aus dem gepinnten Upstream ausgeben (nur lesend)
cf-plan:
	@test "$$(git -C "$(CF_DIR)" rev-parse HEAD 2>/dev/null)" = '$(CF_KIND_COMMIT)' || { echo 'Zuerst make cf-clone ausführen.' >&2; exit 1; }
	@bash ops/cf-render.sh kind "$(CF_DIR)/kind.yaml"

## cf-node-image: gepinntes lokales Kubernetes-Node-Image prüfen oder bauen
cf-node-image:
	@bash ops/cf-node-image.sh

## cf-up: neuen lokalen CF-Cluster anlegen (nur Loopback, nie ersetzen)
cf-up:
	@bash ops/cf-up.sh

## cf-networking: policy-agent nachziehen, ohne ihn wirkt keine ASG (Issue #1)
cf-networking: cf-link
	@# cf-link zuerst: der Link muss auf den Checkout zeigen, aus dem der Cluster
	@# gebaut wurde, denn nur dort liegt das Datenbankpasswort (temp/secrets.sh).
	@bash ops/cf-networking.sh

## cf-login: bei der CF-API anmelden und Org/Space setzen
cf-login:
	@# cf auth statt cf login: fragt nie interaktiv nach (cf login wartet bei
	@# mehreren Orgs auf eine Auswahl) und nimmt das Passwort aus der Umgebung
	@# statt von der Kommandozeile, wo es in der Prozessliste stuende.
	@# Reihenfolge: erst alles pruefen und die Anmeldung in einem leeren
	@# CF_HOME erproben (LC_ALL=C, damit die Meldungen englisch und damit
	@# auswertbar sind), dann erst die bestehende Sitzung ersetzen - ein
	@# Abbruch vorher, auch ein abgelehntes Passwort, laesst sie stehen. Eine aktive Client-Sitzung
	@# (cf auth --client-credentials) muss weg, sonst verweigert cf auth den
	@# Wechsel zum Passwort. secrets.sh wird in einer Subshell mit set -e und
	@# ohne Ausgabe geladen: Fehler brechen ab, Bash-Diagnosen (die eine Zeile
	@# der Datei zitieren koennen) bleiben stumm. Die Zuweisung pw=$$(...) steht
	@# bewusst nicht hinter ||, sonst ignoriert Bash das set -e darin.
	@set +x; \
	 api='$(CF_API)'; \
	 [ -n "$$api" ] || { echo "cf-login: CF_API ist leer" >&2; exit 1; }; \
	 [ -r "$(CF_DIR)/temp/secrets.sh" ] || { echo "cf-login: $(CF_DIR)/temp/secrets.sh fehlt oder ist nicht lesbar" >&2; exit 1; }; \
	 pw=$$(exec 2>/dev/null; unset CC_ADMIN_PASSWORD; set -e; . "$(CF_DIR)/temp/secrets.sh" >/dev/null; printf '%s' "$${CC_ADMIN_PASSWORD:-}"); \
	 [ $$? -eq 0 ] || { echo "cf-login: secrets.sh nicht fehlerfrei ladbar" >&2; exit 1; }; \
	 [ -n "$$pw" ] || { echo "cf-login: CC_ADMIN_PASSWORD fehlt in secrets.sh" >&2; exit 1; }; \
	 info=$$(curl -fsk --max-time 10 "$$api/" 2>/dev/null); \
	 [ $$? -eq 0 ] && printf '%s' "$$info" | python3 -c 'import json,sys,urllib.parse as p; import re; u=p.urlparse(json.load(sys.stdin)["links"]["cloud_controller_v3"]["href"]); u.port; sys.exit(0 if u.scheme in ("http","https") and re.fullmatch(r"[A-Za-z0-9.-]+", u.hostname or "") else 1)' 2>/dev/null \
	   || { echo "cf-login: unter $$api antwortet keine CF-API" >&2; exit 1; }; \
	 command -v cf >/dev/null || { echo "cf-login: cf nicht im PATH" >&2; exit 1; }; \
	 probe=$$(mktemp -d) || { echo "cf-login: kein temporaeres Verzeichnis" >&2; exit 1; }; \
	 trap '[ -n "$$probe" ] && rm -rf "$$probe"' EXIT; \
	 out=$$(export CF_HOME="$$probe" LC_ALL=C LANG=C; cf api "$$api" --skip-ssl-validation 2>&1 >/dev/null && \
	        CF_USERNAME=ccadmin CF_PASSWORD="$$pw" cf auth 2>&1); rc=$$?; \
	 [ -n "$$probe" ] && rm -rf "$$probe"; \
	 if [ $$rc -ne 0 ]; then \
	   echo "cf-login: Anmeldung als ccadmin an $$api fehlgeschlagen (bestehende Sitzung unveraendert):" >&2; \
	   printf '%s\n' "$$out" | grep -v '^Authenticating' >&2; \
	   if printf '%s\n' "$$out" | grep -qx 'Credentials were rejected, please try again\.'; then \
	     echo "Stimmt secrets.sh, weicht das Passwort in der UAA-Datenbank vom Secret ab; ein" >&2; \
	     echo "Neustart der UAA setzt den Startbenutzer neu (scim.user.override):" >&2; \
	     echo "  $(KUBECTL) -n cf-system rollout restart deploy/uaa" >&2; \
	   fi; exit 1; \
	 fi; \
	 cf logout >/dev/null 2>&1 || true; \
	 out=$$(cf api "$$api" --skip-ssl-validation 2>&1 >/dev/null && CF_USERNAME=ccadmin CF_PASSWORD="$$pw" cf auth 2>&1) || { \
	   echo "cf-login: Anmeldung nach erfolgreicher Probe fehlgeschlagen; die bisherige Sitzung ist beendet:" >&2; \
	   printf '%s\n' "$$out" | grep -v '^Authenticating' >&2; exit 1; }
	@cf create-org $(CF_ORG) >/dev/null 2>&1 || true
	@cf create-space $(CF_SPACE) -o $(CF_ORG) >/dev/null 2>&1 || true
	@cf target -o $(CF_ORG) -s $(CF_SPACE)

## cf-buildpack-python: den Python-Buildpack nachladen (cf-up laedt ihn nicht)
cf-buildpack-python: cf-tools
	@# `bootstrap` des Upstreams laedt nur Java, Node, Go und Binary. Python
	@# gibt es dort nur ueber ALL_BUILDPACKS=true, und das zieht sieben weitere
	@# Buildpacks fuer zwei Stacks mit - fuer eine Django-Anwendung (cf-wger)
	@# braucht es genau einen. Version und Image kommen aus der versions.yaml
	@# des Upstreams, derselben Quelle wie bei `bootstrap`, damit die Staende
	@# nicht auseinanderlaufen.
	@cd "$(CF_LINK)" && \
	 tag=$$(yq e '.buildpacks.python-buildpack.tag' versions.yaml) && \
	 image=$$(yq e '.buildpacks.python-buildpack.image' versions.yaml) && \
	 mkdir -p temp/buildpacks && \
	 if [ ! -f temp/buildpacks/python-buildpack-cflinuxfs4-v$$tag.zip ]; then \
	   echo ">> python-buildpack $$tag exportieren"; \
	   crane export "$$image:$$tag" - | tar -x -C temp/buildpacks -f -; \
	 fi && \
	 for stack in cflinuxfs4 cflinuxfs5; do \
	   zip=temp/buildpacks/python-buildpack-$$stack-v$$tag.zip; \
	   if cf buildpacks | grep -q "python_buildpack *$$stack"; then \
	     cf update-buildpack python_buildpack -p $$zip -s $$stack >/dev/null; \
	   else \
	     cf create-buildpack python_buildpack $$zip 100 >/dev/null; \
	   fi; \
	   echo "   python_buildpack $$tag ($$stack)"; \
	 done
	@cf buildpacks | grep python_buildpack

## cf-buildpacks: go/binary/java/nodejs/nginx/ruby/php/dotnet-core auf die Staende aus versions.env heben (fehlende anlegen)
cf-buildpacks: cf-tools
	@# Wie cf-buildpack-python, aber Versionen aus versions.env statt aus der
	@# versions.yaml des Upstreams - die Begruendung steht dort. Name und
	@# Position bleiben, cf update-buildpack tauscht nur das Paket je Stack;
	@# laufende Apps behalten ihr Droplet bis zum naechsten Restage.
	@# Fehlt ein Buildpack (nginx/ruby/php/dotnet-core sind nicht im Standardsatz
	@# des Upstreams), legt cf create-buildpack es hinten an; der Stack kommt aus
	@# dem Paket. Name wie im Upstream: dotnet-core -> dotnet_core_buildpack.
	@set -o pipefail; mkdir -p "$(CF_STATE_DIR)/buildpacks" && cd "$(CF_STATE_DIR)/buildpacks" && \
	 vorhanden=$$(cf buildpacks 2>/dev/null | awk 'NR>3 {print $$2"@"$$3}') || exit 1; \
	 for bp in go:$(GO_BUILDPACK_TAG) binary:$(BINARY_BUILDPACK_TAG) \
	           java:$(JAVA_BUILDPACK_TAG) nodejs:$(NODEJS_BUILDPACK_TAG) \
	           nginx:$(NGINX_BUILDPACK_TAG) ruby:$(RUBY_BUILDPACK_TAG) \
	           php:$(PHP_BUILDPACK_TAG) dotnet-core:$(DOTNET_CORE_BUILDPACK_TAG); do \
	   name=$${bp%%:*}; tag=$${bp#*:}; cfname=$$(echo $$name | tr - _)_buildpack; \
	   if [ ! -f $$name-buildpack-cflinuxfs4-v$$tag.zip ]; then \
	     echo ">> $$name-buildpack $$tag exportieren"; \
	     crane export "$(BUILDPACK_REGISTRY)/$$name-buildpack:$$tag" - | tar -x -f - || exit 1; \
	   fi; \
	   for stack in cflinuxfs4 cflinuxfs5; do \
	     zip=$$name-buildpack-$$stack-v$$tag.zip; \
	     test -f "$$zip" || { echo "fehlt: $$zip" >&2; exit 1; }; \
	     if grep -qx "$$cfname@$$stack" <<<"$$vorhanden"; then \
	       cf update-buildpack $$cfname -p "$$zip" -s $$stack >/dev/null || exit 1; \
	     else \
	       cf create-buildpack $$cfname "$$zip" 100 >/dev/null || exit 1; \
	     fi; \
	     echo "   $$cfname $$tag ($$stack)"; \
	   done; \
	 done
	@cf buildpacks | grep -E "^ *[0-9]+ +(go|binary|java|nodejs|nginx|ruby|php|dotnet_core)_buildpack"

## buildpack-check: installierte Buildpacks gegen die neuesten Versionen (nur lesend)
buildpack-check:
	@bash ops/buildpack-check.sh

## basis-check: CF-Apps gegen die Basis-Image-Regeln R1/R2/R4/R5 (nur lesend; Exit 0/3/1 von ops/basis-check.sh, make selbst 0/2)
basis-check:
	@bash ops/basis-check.sh

## cf-overrides: capi-Werte aus cf/capi-overrides.yaml (Standard-Stack, Staging-Platte 8 GB)
cf-overrides: cf-tools
	@# Einspielen, auf alle CC-Rollouts warten, gegen die Soll-Werte pruefen
	@# (Exit 1 bei Abweichung). Begruendung der Werte: cf/capi-overrides.yaml.
	@CF_LINK="$(CF_LINK)" CTX="$(CTX)" CF_SYSTEM_NAMESPACE="$(CF_SYSTEM_NAMESPACE)" bash ops/cf-overrides.sh

## cf-staging-disk: alter Name von cf-overrides
cf-staging-disk: cf-overrides

# ---------------------------------------------------------------- Unterbau

## deps: cert-manager (Version aus versions.env)
deps:
	@echo ">> cert-manager $(CERT_MANAGER_VERSION)"
	@$(KUBECTL) apply -f $(CM_URL) >/dev/null
	@$(KUBECTL) -n cert-manager rollout status deploy/cert-manager-webhook --timeout=3m

## pki: Plattform-CA (ClusterIssuer osb-ca-issuer) für Broker-TLS
pki:
	@echo ">> Plattform-CA"
	@$(KUBECTL) apply -f pki/ca.yaml >/dev/null
	@# Der ClusterIssuer wird erst brauchbar, wenn cert-manager das CA-Zertifikat
	@# ausgestellt hat. Ohne dieses Warten scheitert das erste Broker-Zertifikat
	@# mit "secret not found" und das Deployment hängt.
	@$(KUBECTL) -n cert-manager wait --for=condition=Ready certificate/osb-platform-ca --timeout=2m
	@$(KUBECTL) wait --for=condition=Ready clusterissuer/osb-ca-issuer --timeout=2m

## services: alle Backing-Service-Operatoren aus services/*/service.env
# instance-namespace zuerst: der seaweedfs-operator legt seine Rollen im
# beobachteten Instanz-Namespace an.
services: instance-namespace
	@bash ops/services.sh

# ---------------------------------------------------------------- Broker

## broker: Image bauen, laden, CRDs, Definitions und Rollout in einem
broker: broker-image broker-crds broker-definitions broker-images instance-namespace broker-deploy

## broker-image: Image bauen und in den kind-Cluster laden
broker-image:
	@echo ">> baue $(BROKER_IMAGE) aus $(BROKER_SRC)"
	@cd $(BROKER_SRC) && go test ./... >/dev/null && docker build -q -t $(BROKER_IMAGE) . >/dev/null
	@echo ">> lade Image in kind"
	@kind load docker-image $(BROKER_IMAGE) --name $(KIND_CLUSTER_NAME) 2>&1 | grep -v "already present" || true

## broker-crds: State-CRDs des Brokers installieren (clusterweit)
broker-crds:
	@echo ">> State-CRDs"
	@$(KUBECTL) apply -f $(BROKER_SRC)/deploy/crds/ >/dev/null
	@$(KUBECTL) wait --for=condition=Established crd/osbserviceinstances.broker.osb.io crd/osbservicebindings.broker.osb.io --timeout=1m >/dev/null

## broker-definitions: ServiceDefinitions aus dem Broker-Repo als Chart-Werte rendern
broker-definitions:
	@echo ">> rendere Definitions: $(BROKER_DEFS)"
	@{ echo "# GENERIERT von 'make broker-definitions' - nicht bearbeiten."; \
	   echo "definitions:"; echo "  create: true"; echo "  files:"; \
	   for d in $(BROKER_DEFS); do \
	     src=$(BROKER_SRC)/definitions/$$d.yaml; \
	     [ -f "$$src" ] || { echo "FEHLT: $$src" >&2; exit 1; }; \
	     echo "    $$d.yaml: |"; sed 's/^/      /' "$$src"; \
	   done; } > broker/definitions.generated.yaml
	@echo "   $$(wc -l < broker/definitions.generated.yaml) Zeilen gerendert"

## broker-images: die PostgreSQL-Images je Major aus versions.env als Chart-Werte rendern
# Der Katalog selbst kommt aus dem Chart des Brokers (postgresImageCatalog);
# hier steht nur, WELCHE Tags - damit versions.env die eine Stelle bleibt, an
# der Versionen stehen. Dasselbe Muster wie bei den Definitions.
broker-images:
	@echo ">> rendere PostgreSQL-Images: 17 18 19"
	@{ echo "# GENERIERT von 'make broker-images' - nicht bearbeiten."; \
	   echo "postgresImageCatalog:"; echo "  create: true"; echo "  images:"; \
	   for m in 17 18 19; do \
	     eval img=\$$PG$${m}_IMAGE; \
	     [ -n "$$img" ] || { echo "FEHLT: PG$${m}_IMAGE in versions.env" >&2; exit 1; }; \
	     echo "    - major: $$m"; echo "      image: $$img"; \
	   done; } > broker/images.generated.yaml

## broker-deploy: Helm-Release des Brokers
broker-deploy:
	@test -f broker/values.local.yaml || { \
	  echo "FEHLT: broker/values.local.yaml"; \
	  echo "  cp broker/values.local.yaml.example broker/values.local.yaml"; \
	  echo "  und ein Passwort setzen"; exit 1; }
	@echo ">> Helm-Release $(BROKER_NAME) in $(BROKER_NAMESPACE)"
	@$(HELM) upgrade --install $(BROKER_NAME) $(BROKER_SRC)/deploy/helm/osb-broker-go \
	  --namespace $(BROKER_NAMESPACE) --create-namespace \
	  -f broker/values.cfk8s.yaml \
	  -f broker/definitions.generated.yaml \
	  -f broker/images.generated.yaml \
	  -f broker/values.local.yaml \
	  --wait --timeout 5m
	@# Pflicht, nicht Vorsicht: der Broker liest die ServiceDefinitions beim
	@# Start (LoadFromDir) und die Chart-Templates tragen keine
	@# checksum-Annotation. Ein Upgrade, das nur die ConfigMap ändert, ließe
	@# das Deployment unberührt - der Broker serviert weiter den alten Katalog.
	@$(KUBECTL) -n $(BROKER_NAMESPACE) rollout restart deployment/$(BROKER_FULLNAME) >/dev/null
	@$(KUBECTL) -n $(BROKER_NAMESPACE) rollout status deployment/$(BROKER_FULLNAME) --timeout=3m

## dev-broker: schneller Dev-Loop (test, build, load, rollout)
dev-broker: broker-image
	@$(KUBECTL) -n $(BROKER_NAMESPACE) rollout restart deployment/$(BROKER_FULLNAME) >/dev/null
	@$(KUBECTL) -n $(BROKER_NAMESPACE) rollout status deployment/$(BROKER_FULLNAME) --timeout=2m

## broker-catalog: OSB-Katalog des Brokers direkt abfragen (ohne CF)
broker-catalog:
	@ops/broker-catalog.sh

## broker-catalog-prune: verwaiste Katalogeinträge melden (APPLY=1 löscht)
broker-catalog-prune:
	@ops/broker-catalog-prune.sh

# ---------------------------------------------------------------- Registrierung

## register: Broker bei CF registrieren und alle Pläne freigeben
register:
	@user=$$($(KUBECTL) -n $(BROKER_NAMESPACE) get secret $(BROKER_FULLNAME)-auth -o jsonpath='{.data.username}' | base64 -d); \
	 pass=$$($(KUBECTL) -n $(BROKER_NAMESPACE) get secret $(BROKER_FULLNAME)-auth -o jsonpath='{.data.password}' | base64 -d); \
	 url=https://$(BROKER_FULLNAME).$(BROKER_NAMESPACE).svc.cluster.local; \
	 if cf service-brokers 2>/dev/null | grep -q '^$(BROKER_NAME) '; then \
	   echo ">> Broker aktualisieren (Katalog neu einlesen)"; \
	   cf update-service-broker $(BROKER_NAME) "$$user" "$$pass" "$$url"; \
	 else \
	   echo ">> Broker registrieren"; \
	   cf create-service-broker $(BROKER_NAME) "$$user" "$$pass" "$$url"; \
	 fi
	@# Anders als Korifi setzt CF Pläne nicht von selbst sichtbar: ein frisch
	@# registrierter Broker taucht im Marketplace GAR NICHT auf, bis der
	@# Zugriff je Angebot freigegeben ist.
	@for d in $(BROKER_DEFS); do cf enable-service-access $$d >/dev/null && echo "   freigegeben: $$d"; done

## unregister: Broker aus CF entfernen (Deployment bleibt)
unregister:
	@cf delete-service-broker $(BROKER_NAME) -f

## instance-namespace: den Namespace anlegen, in dem die Instanzen liegen
instance-namespace:
	@# Der Broker legt ihn nicht selbst an (ADR 0010): er entfernte ihn nie
	@# wieder, weil OSB nur das Loeschen einer INSTANZ kennt und nicht das Ende
	@# eines Mandanten. Also legt ihn der Betreiber an - einmal.
	@$(KUBECTL) create namespace $(INSTANCE_NAMESPACE) --dry-run=client -o yaml | $(KUBECTL) apply -f - >/dev/null
	@echo "   Namespace $(INSTANCE_NAMESPACE) da"

## object-store: das gemeinsame SeaweedFS osb-seaweedfs fuer seaweedfs-s3
object-store: instance-namespace
	@# Der Broker legt nur Buckets darin an; das SeaweedFS selbst ist Plattform
	@# (siehe services/seaweedfs/). Image aus versions.env.
	@envsubst '$$SEAWEEDFS_IMAGE' < services/seaweedfs/osb-seaweedfs.yaml | \
	  $(KUBECTL) -n $(INSTANCE_NAMESPACE) apply -f - >/dev/null
	@$(KUBECTL) -n $(INSTANCE_NAMESPACE) wait --for=condition=Ready seaweed/osb-seaweedfs --timeout=10m >/dev/null
	@echo "   SeaweedFS osb-seaweedfs in $(INSTANCE_NAMESPACE) bereit"

## network: Egress-Regel, die eine ASG hier nicht leisten kann (network/README.md)
network:
	@# Cilium prueft gegen die Endpunkt-Identitaet des Ziel-Pods, nicht gegen
	@# die Service-Adresse. Eine ASG kennt nur CIDRs und kann diesen Weg
	@# deshalb nicht oeffnen - auch nicht ueber einen LoadBalancer. Gemessen
	@# in FINDINGS #32.
	@#
	@# Die Regel ist eine CiliumClusterwideNetworkPolicy: unter einer anderen
	@# CNI fehlt die CRD, und `kubectl apply` braeche mit einer Meldung ueber
	@# eine unbekannte Ressource ab, die niemanden auf den Grund stiesse.
	@# Daher die Weiche. Unter Calico ist die Umgehung nicht nur unanwendbar,
	@# sondern moeglicherweise unnoetig - ob dort die ASG allein traegt, ist
	@# die offene Messung am Ende von FINDINGS #32.
	@if [ "$(CNI)" != "cilium" ]; then \
	   echo "   uebersprungen: CNI=$(CNI) - die Regel setzt Cilium voraus"; \
	   echo "   ob eine ASG hier allein traegt, ist offen: FINDINGS #32"; \
	 else \
	   $(KUBECTL) apply -f network/backing-services-egress.yaml >/dev/null; \
	   echo "   Egress cf-workloads -> $(INSTANCE_NAMESPACE) erlaubt"; \
	 fi

## security-groups: Application Security Groups aus security-groups/ anwenden
security-groups:
	@# Eine ASG, die nur im Cluster steht, ist nach dem naechsten Neuaufbau weg.
	@# Gebunden wird GLOBAL: eine space-gebundene Running-Group wird hier nicht
	@# in eine CiliumNetworkPolicy uebersetzt (siehe security-groups/README.md).
	@for f in security-groups/*.json; do \
	   name=$$(basename "$$f" .json); \
	   if cf security-groups 2>/dev/null | awk '{print $$1}' | grep -qx "$$name"; then \
	     cf update-security-group "$$name" "$$f" >/dev/null; echo "   aktualisiert: $$name"; \
	   else \
	     cf create-security-group "$$name" "$$f" >/dev/null; echo "   angelegt: $$name"; \
	   fi; \
	   cf bind-running-security-group "$$name" >/dev/null; \
	 done
	@echo "   global gebunden. Wirkt fuer laufende Apps erst nach einem Neustart."

## netz-reparieren-calico: nach einem Neustart des Wirts - Calico wieder in Gang
#
# Das Gegenstueck zu netz-reparieren fuer die CNI, die diese Plattform fährt.
# Anderer Befund, andere Behebung: unter Calico sind die Adressen richtig, aber
# niemand uebersetzt die ClusterIP, weil kube-proxy dem eBPF-Dataplane
# gewichen ist (FINDINGS #34). Das Rezept steht in ops/, weil es ueber Pods
# iteriert und Make dafuer die falsche Sprache ist.
netz-reparieren-calico:
	@ops/netz-reparieren-calico.sh

# ---------------------------------------------------------------- Anwendungen

## verify: alle Akzeptanz-Checks der Reihe nach (read-only, Sekunden)
verify:
	@# 06 bleibt draussen: es prueft den Neustartvertrag und duldet dabei eine
	@# abgelaufene CF-Sitzung. In der taeglichen Pruefung waere diese Nachsicht
	@# falsch.
	@rc=0; for f in verify/0[1-5]*.sh; do bash "$$f" || rc=1; done; exit $$rc

## verify-restart: nach `make start` - ist wirklich alles wiedergekommen?
verify-restart:
	@bash verify/06-restart.sh

## cf-smoke: der Lebenszyklus ueber die echte cf-CLI (Minuten!)
cf-smoke:
	@bash ops/cf-smoke.sh

## asg-probe: traegt die ASG im Netz? erlaubt und gesperrt, ueber eine echte App (Minuten!)
asg-probe:
	@bash ops/asg-probe.sh

## cnb-samples: *-hello-Apps aus cfk8s-samples mit CNB (Paketo, gepinnt) auf dem Standard-Stack pushen und pruefen (Minuten!)
cnb-samples: cf-tools
	@bash ops/cnb-samples.sh

## live-probes: Dienste aus einer App benutzen (SQL, pgvector, AMQP, OpenSearch-Status, S3-Objekt), je Instanz (Minuten!)
live-probes:
	@bash ops/live-probes.sh

## conformance: osb-gate direkt gegen den ausgerollten Broker (Minuten!)
conformance:
	@bash ops/conformance.sh

# ---------------------------------------------------------------- Betrieb

## stop: Cluster anhalten, ohne etwas zu löschen (Gegenstück ist make start)
stop:
	@for n in $$(docker ps -q --filter "name=$(KIND_CLUSTER_NAME)-"); do docker stop $$n >/dev/null; done
	@echo "   angehalten. Erhalten bleiben: CF-Objekte, Broker-State, Images."
	@echo "   Wieder hoch mit: make start"

## start: angehaltenen Cluster hochfahren
start:
	@for n in $$(docker ps -aq --filter "name=$(KIND_CLUSTER_NAME)-"); do docker start $$n >/dev/null; done
	@# **Erst auf die API warten, dann auf die Knoten.** Direkt nach dem Start
	@# antwortet der API-Server schon, autorisiert aber noch nicht: der erste
	@# Zugriff kommt als "nodes is forbidden" zurueck, nicht als
	@# "connection refused". Wer darauf abbricht, haelt einen Cluster fuer
	@# kaputt, der zehn Sekunden spaeter laeuft.
	@echo ">> warte auf die API"
	@for i in $$(seq 1 60); do \
	   $(KUBECTL) get nodes >/dev/null 2>&1 && break; \
	   [ $$i = 60 ] && { echo "   API antwortet nicht"; exit 1; }; \
	   sleep 5; \
	 done
	@echo ">> warte auf die Knoten"
	@$(KUBECTL) wait --for=condition=Ready node --all --timeout=5m
	@echo ">> warte auf die CF-Komponenten"
	@$(KUBECTL) -n $(CF_SYSTEM_NAMESPACE) wait --for=condition=Available deploy --all --timeout=10m

## netz-reparieren: nach einem Neustart des Wirts - Cilium und CoreDNS neu registrieren
#
# NICHT nach `make stop`/`make start` noetig, sondern nach einem ungeplanten
# Neustart der Maschine: Docker vergibt den Knoten-Containern dann neue
# Adressen, die CiliumEndpoint- und CiliumNode-Objekte tragen noch die alten,
# und der VXLAN-Tunnel formt sich nie neu. Ergebnis ist ein Cluster, in dem
# kein Pod auf dem Worker das CoreDNS auf der Control-Plane erreicht - jede
# CF-Komponente stirbt an "i/o timeout" bei der Namensaufloesung.
#
# Das Tueckische daran ist, dass es wie Anlaufschwierigkeiten aussieht. Ist es
# aber nicht: der Zustand ist stabil falsch und heilt nicht durch Warten.
# Gemessen in FINDINGS #33 - acht Stunden, ueber 350 Neustarts, unveraendert.
netz-reparieren:
	@# Die Behebung greift in Ciliums eigene Objekte ein. Unter einer anderen
	@# CNI ist weder gemessen, ob der Befund auftritt, noch was ihn behebt -
	@# ein Neustart fremder Pods waere geraten statt geprueft.
	@if [ "$(CNI)" != "cilium" ]; then \
	   echo "   CNI=$(CNI): fuer diese CNI ist weder der Befund noch seine"; \
	   echo "   Behebung gemessen - siehe FINDINGS #33."; exit 1; \
	 fi
	@$(KUBECTL) -n kube-system rollout restart ds/cilium deploy/cilium-operator deploy/coredns >/dev/null
	@echo ">> warte auf Cilium"
	@$(KUBECTL) -n kube-system rollout status ds/cilium --timeout=5m
	@$(KUBECTL) -n kube-system rollout status deploy/coredns --timeout=2m
	@# Die Gegenprobe gehoert ins Target, nicht in eine Erinnerung: ohne sie
	@# meldet es Erfolg, sobald die Pods laufen - und ob die Aufloesung wieder
	@# geht, hat dann niemand geprueft.
	@echo ">> Gegenprobe: loest ein Pod auf dem Worker wieder auf?"
	@$(KUBECTL) -n $(CF_SYSTEM_NAMESPACE) exec nats-0 -c nats -- \
	   getent hosts postgresql.$(CF_SYSTEM_NAMESPACE).svc.cluster.local >/dev/null \
	   && echo "   DNS antwortet wieder." \
	   || { echo "   DNS antwortet NICHT - der Befund ist ein anderer, siehe FINDINGS #33"; exit 1; }
	@echo "   Die CF-Komponenten brauchen danach einige Minuten; make status zeigt es."

# ---------------------------------------------------------------- Anwendungen

## apps-up: Anwendungs-Cluster fuer Nutzer (eigener Cluster, ueberdauert `down`)
apps-up:
	@ops/apps-up.sh

## apps-openbao: Geheimnisspeicher im Anwendungs-Cluster (OpenBao + External Secrets)
apps-openbao:
	@ops/apps-openbao.sh

## apps-geheimnis: einen Wert in den Pfad eines Mandanten legen (NAME= PFAD= FELD= [WERT=])
apps-geheimnis:
	@ops/apps-secret-put.sh

## openbao-unseal: OpenBao entsiegeln - nach jedem Start des Clusters noetig
openbao-unseal:
	@ops/apps-openbao-unseal.sh

## apps-metrics: den Anwendungs-Cluster im Observability-Cluster sichtbar machen
apps-metrics:
	@ops/apps-metrics.sh

## apps-mandant: Namespace, Rechte und Kubeconfig fuer einen Mandanten (NAME=...)
apps-mandant:
	@ops/apps-tenant.sh "$(NAME)"

## apps-mandant-weg: Mandanten samt Anwendungen und Datenbanken entfernen (NAME=...)
apps-mandant-weg:
	@ops/apps-tenant-remove.sh "$(NAME)"

## apps-verify: traegt der Anwendungs-Cluster? Prueft den Weg, nicht die Pods
apps-verify:
	@ops/apps-verify.sh

## apps-down: Anwendungs-Cluster loeschen (Anwendungen der Nutzer sind dann weg)
apps-down:
	@printf '   loescht Cluster %s samt allem, was Mandanten darin betreiben. Weiter? [j/N] ' "$(APPS_CLUSTER_NAME)"
	@read -r a; [ "$$a" = "j" ] || { echo "   abgebrochen"; exit 1; }
	@kind delete cluster --name $(APPS_CLUSTER_NAME)

# ---------------------------------------------------------------- Stratos

# Eine Oberflaeche zum Anschauen, kein Teil der Plattform: nichts anderes
# haengt davon ab, und verify ueberspringt sie, wenn sie fehlt.

## stratos: Stratos-Oberflaeche fuer CF und Kubernetes ausrollen (braucht pki)
stratos:
	@CF_DIR="$(CF_DIR)" ops/stratos.sh

## stratos-ui: Stratos auf https://localhost:$(STRATOS_LOCAL_PORT) (port-forward, blockiert)
stratos-ui:
	@ops/stratos-ui.sh

## stratos-cf: CF in Stratos registrieren, CA hinterlegen, als ccadmin verbinden (ohne Browser)
stratos-cf:
	@CF_DIR="$(CF_DIR)" ops/stratos-cf.sh

## stratos-k8s: Cluster cfk8s in Stratos registrieren und verbinden (nur Lesen, ohne Token-Eintippen)
stratos-k8s:
	@ops/stratos-k8s.sh

## stratos-proxy: Stratos von aussen, Teil Cluster - oauth2-proxy (Descope) und Route
stratos-proxy:
	@CF_DIR="$(CF_DIR)" ops/stratos-proxy.sh

## cve-dashboard: CVE-Dashboard aus cve-monitoring unter /cve/ hinter Descope (CVE_DASHBOARD=<index.html>)
cve-dashboard:
	@ops/cve-dashboard.sh

## host-proxy: nginx und Let's-Encrypt-Zertifikat auf dem Wirt (fragt nach dem sudo-Passwort)
host-proxy:
	@sudo ops/host-proxy.sh

## stratos-down: Stratos samt Datenbank entfernen (fragt nach)
stratos-down:
	@ops/stratos-down.sh

# ---------------------------------------------------------------- Observability

## obs-up: Observability-Cluster mit Prometheus und Grafana (eigener Cluster!)
obs-up:
	@ops/obs-up.sh

## obs-scrape: Knotenport, Plattform-CA und ScrapeConfig - der Weg zum Broker
obs-scrape:
	@ops/obs-scrape.sh

## obs-host: Messfuehler fuer den Laptop (node-exporter, cAdvisor) - auf dem WIRT
obs-host:
	@ops/obs-host.sh

## obs-dashboards: Dashboards aus observability/dashboards/ nach Grafana
obs-dashboards:
	@ops/obs-dashboards.sh

## obs-verify: misst Prometheus wirklich? Fragt die Ziele, nicht die Pods
obs-verify:
	@ops/obs-verify.sh

## obs-down: Observability-Cluster loeschen (Messreihen sind dann weg)
obs-down:
	@# Kein `kind delete` ohne Nachfrage: hier liegen die einzigen Daten, die
	@# einen Neuaufbau der Plattform ueberdauern. Wer sie wegwirft, soll es
	@# gesagt haben.
	@printf '   loescht Cluster %s samt aller Messreihen. Weiter? [j/N] ' "$(OBS_CLUSTER_NAME)"
	@read -r a; [ "$$a" = "j" ] || { echo "   abgebrochen"; exit 1; }
	@kind delete cluster --name $(OBS_CLUSTER_NAME)

## status: Ist-Zustand auf einen Blick
status:
	@ops/status.sh

## down: Cluster löschen (alles weg)
down:
	@test -t 0 || { echo 'make down benötigt eine interaktive Bestätigung.' >&2; exit 1; }; \
	 printf 'Cluster %s samt Daten löschen? Namen zur Bestätigung eingeben: ' '$(KIND_CLUSTER_NAME)'; \
	 read -r answer && [ "$$answer" = '$(KIND_CLUSTER_NAME)' ] && \
	 KIND_EXPERIMENTAL_PROVIDER=docker kind delete cluster --name '$(KIND_CLUSTER_NAME)' --kubeconfig "$(CF_STATE_DIR)/kubeconfig"

.PHONY: object-store live-probes help cf-clone cf-link cf-plan cf-node-image cf-up cf-networking cf-login cf-buildpack-python cf-buildpacks buildpack-check basis-check cnb-samples cf-overrides cf-staging-disk deps pki services broker broker-image broker-crds \
        broker-definitions broker-deploy dev-broker broker-catalog broker-catalog-prune \
        register unregister instance-namespace network security-groups cf-tools verify verify-restart cf-smoke asg-probe conformance stop start status netz-reparieren apps-up apps-openbao apps-geheimnis openbao-unseal apps-metrics apps-mandant apps-mandant-weg apps-verify apps-down obs-up obs-scrape obs-host obs-dashboards obs-verify obs-down stratos stratos-ui stratos-cf stratos-k8s stratos-proxy cve-dashboard host-proxy stratos-down down
