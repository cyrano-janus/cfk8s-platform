# Ausnahmen von den Basis-Image-Regeln – Format

Gilt ab 2026-12-20 (Probezeit 180 Tage, Bewertung bis 2027-06-18). Regeln R1–R5 und Hintergrund:
`docs/basis-images-entwurf.md`. Dieses Dokument legt nur das Format fest (Stufe B1); die automatische Prüfung
(`make basis-check`) folgt in Stufe B2 und hält sich an genau diese Felder.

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

Ob `cf push` die Annotation aus dem Manifest auf dieser Plattform setzt, wird zu Beginn von B2 gemessen.

## Inhalt

```yaml
schema: 1
ausnahmen:
  - app: meine-app            # Pflicht: CF-App-Name; bei Images: Referenz ohne Tag
    space: <org>/<space>      # optional, macht den App-Namen eindeutig
    regel: R2                 # Pflicht: R1 | R2 | R3 | R4 | R5
    wert: buildpack           # Pflicht: was abweicht (Stack, Lifecycle, Basis-Image, Buildpack-Quelle)
    begruendung: >-           # Pflicht, mindestens ein Satz: warum, und was der Weg zurück ist
      Klassischer Node-Buildpack nötig, weil …; Umstieg auf CNB geplant in …
    erstellt: 2026-12-20      # Pflicht, Datum JJJJ-MM-TT
    ablauf: 2027-06-18        # Pflicht, höchstens 180 Tage nach `erstellt`
```

| Feld | Pflicht | Regel |
|---|---|---|
| `schema` | ja | genau `1` |
| `app` | ja | muss zur geprüften App passen; ein Repo mit mehreren Apps führt je App eigene Einträge |
| `space` | nein | `org/space`; wenn gesetzt, muss es passen |
| `regel` | ja | eine von R1–R5; zwei Abweichungen = zwei Einträge (z. B. R1 und R2) |
| `wert` | ja | konkret: `cflinuxfs4`, `buildpack`, `docker`, Image-Präfix, Registry |
| `begruendung` | ja | Freitext; in Meldungen nur gekürzt (120 Zeichen) |
| `erstellt`, `ablauf` | ja | `ablauf` ≤ `erstellt` + 180 Tage; abgelaufen = Verstoß |

Unbekannte Felder werden abgelehnt. Die Datei darf höchstens 64 KB groß sein und wird nur als Daten gelesen
(keine YAML-Anker oder -Tags). **Keine Personennamen** – Rolle oder Team statt Person.

## Grenzen (bewusst)

- Wer `erstellt` und `ablauf` gemeinsam hochsetzt, verlängert unbemerkt; eine Prüfung gegen die Git-Historie ist
  nicht vorgesehen.
- Private Repos sind erst prüfbar, wenn ein reines Lese-Token eingerichtet ist (wie in `cve-monitoring`); bis
  dahin gelten Ausnahmen dort als „nicht prüfbar“.
