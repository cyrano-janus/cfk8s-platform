# Ausnahmen von den Basis-Image-Regeln – Format

Gilt ab 2026-12-20 (Probezeit 180 Tage, Bewertung bis 2027-06-18). Regeln R1–R5 und Hintergrund:
`docs/basis-images-entwurf.md`. Dieses Dokument legt das Format fest (Stufe B1); `make basis-check` (Stufe B2,
`ops/basis_check.py`) prüft diese Felder maschinell; was nicht maschinell geprüft wird, steht
unten unter „Grenzen“.

## Wo

Im Repo der App bzw. des Images, **fester Pfad** `.cfk8s/ausnahmen.yaml`, geändert per PR. Die Plattform gibt
nichts frei: wer die App pusht, erklärt die Ausnahme selbst (Vorgabe 4). Optional schützt `CODEOWNERS` die Datei.

## Verknüpfung mit der CF-App

Annotation im `manifest.yml`, **nur `owner/repo`** (keine URL, kein Pfad):

```yaml
applications:
  - name: meine-app
    metadata:
      annotations:
        cfk8s.io/ausnahmen-repo: <konto>/<repo>
```

Das Konto (`owner`) muss auf der Liste erlaubter Konten der Plattform stehen (heute nur das eigene Konto); eine
Annotation, die auf ein fremdes Konto zeigt, wird nicht gelesen und gilt als „nicht prüfbar“ – sonst könnte jede
App die Prüfung beliebige Dateien lesen lassen.

`cf push` setzt die Annotation aus dem Manifest (gemessen 2026-12-20 mit einer Probe-App).

## Inhalt

```yaml
schema: 1
ausnahmen:
  - app: meine-app            # Pflicht: CF-App-Name; bei Images: Referenz ohne Tag
    space: <org>/<space>      # optional, macht den App-Namen eindeutig
    regel: R1                 # Pflicht: R1 | R2 | R3 | R4 | R5
    wert: cflinuxfs4          # Pflicht: was abweicht (Stack, Lifecycle, Basis-Image, Buildpack-Quelle)
    begruendung: >-           # Pflicht, mindestens ein Satz: warum, und was der Weg zurück ist
      Abhängigkeit … läuft auf cflinuxfs5 noch nicht; Umstieg geplant, sobald …
    erstellt: 2026-12-20      # Pflicht, Datum JJJJ-MM-TT
    ablauf: 2027-06-18        # Pflicht, höchstens 180 Tage nach `erstellt`
```

| Feld | Pflicht | Regel |
|---|---|---|
| `schema` | ja | genau `1` |
| `app` | ja | muss zur geprüften App passen; ein Repo mit mehreren Apps führt je App eigene Einträge |
| `space` | nein | `org/space`; wenn gesetzt, muss es passen |
| `regel` | ja | eine von R1–R5; zwei Abweichungen = zwei Einträge (z. B. R2 und R4) |
| `wert` | ja | R1: Stack (`cflinuxfs4`); R2: Lifecycle (`docker`; `buildpack` und `cnb` sind seit 2026-12-20 erlaubt); R4: Image-Repo **ohne** Tag, exakt (`cloudfoundry/diego-docker-app`; ein Tag am Wert wird ignoriert); R5: Buildpack-Referenz exakt – CNB (`quay.io/x/bp:1.2`) oder klassisch die Angabe wie in der App, immer exakt einschließlich `#ref` (`https://github.com/x/bp#v1.2`; die Meldung zeigt sie entschärft und ggf. gekürzt – den vollen Wert aus `cf curl /v3/apps/<guid>` nehmen) oder Repo ohne Tag für alle Versionen dieses Repos (`quay.io/x/bp`) – keine Präfixe wie `docker.io/` |
| `begruendung` | ja | Freitext; in Meldungen nur gekürzt (120 Zeichen) |
| `erstellt`, `ablauf` | ja | Datum `JJJJ-MM-TT`; `erstellt` nicht in der Zukunft; `ablauf` ≤ `erstellt` + 180 Tage; abgelaufen = Verstoß |

Unbekannte Felder und doppelte Schlüssel werden abgelehnt. Die Datei darf höchstens 64 KB groß und höchstens
32 Klammerebenen tief sein und wird nur als Daten gelesen (keine YAML-Anker, -Aliase oder -Tags, auch nicht
`!!str`). Ein Formfehler macht die ganze Datei ungültig („nicht prüfbar“). Passen mehrere Einträge, gilt der mit
dem spätesten `ablauf`. **Keine Personennamen** – Rolle oder Team statt Person.

## Grenzen (bewusst)

- Wer `erstellt` (bis heute) und `ablauf` gemeinsam hochsetzt, verlängert unbemerkt; eine Prüfung gegen die
  Git-Historie ist nicht vorgesehen.
- Nicht maschinell geprüft: dass die Begründung ein ganzer Satz ist und keine Personennamen enthält.
- Ein Repo, das GitHub umleitet (umbenannt oder übertragen), gilt als „nicht prüfbar“, bis die Annotation den
  neuen Namen trägt.
- Private Repos sind erst prüfbar, wenn ein reines Lese-Token eingerichtet ist (wie in `cve-monitoring`); bis
  dahin gelten Ausnahmen dort als „nicht prüfbar“.
