#!/usr/bin/env python3
"""basis-check (Stufe B2): CF-Apps gegen die Basis-Image-Regeln pruefen - nur lesend.

Regeln und Ausnahmeformat: docs/basis-images-entwurf.md, docs/ausnahmen-format.md.
Geprueft werden alle Apps aller Orgs (auch `system`, auch gestoppte, E10):

  R1  Stack (nur buildpack/cnb)          erlaubt: Standard-Stack aus cf/capi-overrides.yaml
  R2  Lifecycle                          erlaubt: cnb
  R4  Image einer Docker-App (Droplet)   erlaubt: Praefixe aus cf/basis-regeln.json
  R5  Quelle der CNB-Buildpacks          erlaubt: Praefixe aus cf/basis-regeln.json, mit Tag oder Digest

Abweichungen sind erlaubt, wenn das Repo aus der Annotation `cfk8s.io/ausnahmen-repo` (nur owner/repo,
Konto auf der Liste, oeffentlich) unter `.cfk8s/ausnahmen.yaml` eine passende, nicht abgelaufene Ausnahme
fuehrt. Private Repos sind erst mit einem reinen Lese-Token pruefbar (bis dahin NICHT PRUEFBAR).

Eine Zeile je Befund: OK | AUSNAHME | VERSTOSS | ABGELAUFEN | NICHT PRUEFBAR.
Exit 0: alles OK oder gueltige Ausnahmen.
Exit 3: mindestens ein VERSTOSS, ABGELAUFEN oder NICHT PRUEFBAR, oder eine Ausnahme laeuft binnen
        `warn_tage` ab.
Exit 1: Pruefung selbst nicht moeglich (keine CF-Sitzung, API-Fehler, Konfiguration). Vorrang vor 3.

Nicht gesichert: in welcher Form CF die Buildpacks einer CNB-App fuehrt (`docker://…` oder Registry-Name);
beides wird normalisiert, unbekannte Formen gelten als Abweichung von R5.
"""
from __future__ import annotations

import base64
import datetime as dt
import json
import re
import subprocess
import sys
import urllib.parse
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parent.parent
ANNOT = "cfk8s.io/ausnahmen-repo"
FILE = ".cfk8s/ausnahmen.yaml"
MAX_BYTES = 64 * 1024
REPO_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9-]{0,38}/[A-Za-z0-9._-]{1,100}$")
FIELDS = {"app", "space", "regel", "wert", "begruendung", "erstellt", "ablauf"}
REQUIRED = FIELDS - {"space"}
RULES = ("R1", "R2", "R3", "R4", "R5")
RANK = {"VERSTOSS": 0, "ABGELAUFEN": 1, "NICHT PRUEFBAR": 2, "AUSNAHME": 3, "OK": 4}


class CheckError(Exception):
    """Pruefung selbst gescheitert (Exit 1)."""


class NotFound(Exception):
    pass


# ------------------------------------------------------------------ Konfiguration

def load_rules(root: Path = ROOT) -> dict:
    try:
        rules = json.loads((root / "cf" / "basis-regeln.json").read_text(encoding="utf-8"))
        ov = yaml.safe_load((root / "cf" / "capi-overrides.yaml").read_text(encoding="utf-8"))
        stack = ov["cloudController"]["default_stack"]
    except (OSError, ValueError, KeyError, TypeError, yaml.YAMLError) as e:
        raise CheckError(f"Konfiguration nicht lesbar: {e}") from None
    if not isinstance(stack, str) or not stack:
        raise CheckError("Standard-Stack fehlt in cf/capi-overrides.yaml")
    for k in ("konten", "r4_praefixe", "r5_praefixe"):
        if not isinstance(rules.get(k), list) or not all(isinstance(x, str) and x for x in rules[k]):
            raise CheckError(f"cf/basis-regeln.json: {k} ungueltig")
    for k in ("max_tage", "warn_tage", "begruendung_max"):
        if not isinstance(rules.get(k), int) or rules[k] <= 0:
            raise CheckError(f"cf/basis-regeln.json: {k} ungueltig")
    rules["stack"] = stack
    return rules


# ------------------------------------------------------------------ Image-Referenzen

def normalize(ref: str) -> str:
    """docker:// weg, Docker-Hub-Kurzformen ausschreiben (nginx -> docker.io/library/nginx)."""
    ref = ref.strip()
    if ref.startswith("docker://"):
        ref = ref[len("docker://"):]
    first = ref.split("/", 1)[0]
    if "/" not in ref:
        return "docker.io/library/" + ref
    if "." not in first and ":" not in first and first != "localhost":
        return "docker.io/" + ref
    return ref


def repo_part(ref: str) -> str:
    """Referenz ohne Tag und Digest."""
    ref = ref.split("@", 1)[0]
    last = ref.rsplit("/", 1)
    if ":" in last[-1]:
        ref = ref[: ref.rfind(":")]
    return ref


def pinned(ref: str) -> bool:
    return "@sha256:" in ref or ":" in ref.rsplit("/", 1)[-1]


def allowed(ref: str, prefixes) -> bool:
    return any(ref.startswith(p) for p in prefixes)


# ------------------------------------------------------------------ Ausnahmedatei

def _date(v, field):
    if isinstance(v, dt.datetime):
        raise ValueError(f"{field}: nur Datum, keine Uhrzeit")
    if isinstance(v, dt.date):
        return v
    if isinstance(v, str):
        try:
            return dt.date.fromisoformat(v)
        except ValueError:
            pass
    raise ValueError(f"{field}: kein Datum JJJJ-MM-TT")


def parse_exceptions(text: str, max_days: int) -> list[dict]:
    """Ausnahmedatei pruefen; ValueError mit lesbarem Grund bei jedem Formfehler."""
    try:
        for ev in yaml.parse(text):
            if isinstance(ev, yaml.AliasEvent) or getattr(ev, "anchor", None):
                raise ValueError("YAML-Anker/Aliase nicht erlaubt")
        doc = yaml.safe_load(text)
    except yaml.YAMLError as e:
        raise ValueError(f"kein gueltiges YAML ({str(e).splitlines()[0][:80]})") from None
    if not isinstance(doc, dict) or set(doc) - {"schema", "ausnahmen"}:
        raise ValueError("oberste Ebene: nur schema und ausnahmen")
    if doc.get("schema") != 1:
        raise ValueError("schema muss 1 sein")
    items = doc.get("ausnahmen")
    if not isinstance(items, list):
        raise ValueError("ausnahmen muss eine Liste sein")
    out = []
    for n, e in enumerate(items, 1):
        if not isinstance(e, dict):
            raise ValueError(f"Eintrag {n}: kein Objekt")
        extra, missing = set(e) - FIELDS, REQUIRED - set(e)
        if extra:
            raise ValueError(f"Eintrag {n}: unbekannte Felder {sorted(extra)}")
        if missing:
            raise ValueError(f"Eintrag {n}: Pflichtfelder fehlen {sorted(missing)}")
        for k in ("app", "regel", "wert", "begruendung") + (("space",) if "space" in e else ()):
            if not isinstance(e[k], str) or not e[k].strip():
                raise ValueError(f"Eintrag {n}: {k} muss Text sein")
        if e["regel"] not in RULES:
            raise ValueError(f"Eintrag {n}: regel muss R1-R5 sein")
        made, until = _date(e["erstellt"], f"Eintrag {n}: erstellt"), _date(e["ablauf"], f"Eintrag {n}: ablauf")
        if until < made or (until - made).days > max_days:
            raise ValueError(f"Eintrag {n}: ablauf muss 0-{max_days} Tage nach erstellt liegen")
        out.append({**e, "erstellt": made, "ablauf": until})
    return out


# ------------------------------------------------------------------ Zugriffe (in Tests ersetzt)

def cf_curl(path: str) -> dict:
    try:
        r = subprocess.run(["cf", "curl", path], capture_output=True, text=True, timeout=60)
    except (OSError, subprocess.TimeoutExpired) as e:
        raise CheckError(f"cf curl {path}: {e}") from None
    try:
        d = json.loads(r.stdout)
    except ValueError:
        raise CheckError(f"keine CF-Sitzung oder keine Antwort ({path}) - vorher: make cf-login") from None
    if r.returncode != 0 or not isinstance(d, dict):
        raise CheckError(f"cf curl {path} fehlgeschlagen")
    return d


def gh_api(path: str) -> dict:
    try:
        r = subprocess.run(["gh", "api", path], capture_output=True, text=True, timeout=60)
    except (OSError, subprocess.TimeoutExpired) as e:
        raise CheckError(f"gh api: {e}") from None
    if r.returncode != 0:
        if "HTTP 404" in r.stderr:
            raise NotFound(path)
        raise CheckError(f"gh api {path}: {r.stderr.strip()[:120]}")
    try:
        return json.loads(r.stdout)
    except ValueError:
        raise CheckError(f"gh api {path}: keine JSON-Antwort") from None


# ------------------------------------------------------------------ Pruefung

def list_apps(cf) -> tuple[list[dict], dict]:
    apps, spaces, orgs = [], {}, {}
    path = "/v3/apps?per_page=200&include=space.organization"
    while path:
        d = cf(path)
        if "resources" not in d:
            raise CheckError(f"unerwartete Antwort auf {path.split('?')[0]}")
        apps += d["resources"]
        inc = d.get("included") or {}
        spaces.update({s["guid"]: s for s in inc.get("spaces", [])})
        orgs.update({o["guid"]: o["name"] for o in inc.get("organizations", [])})
        nxt = (d.get("pagination") or {}).get("next")
        if nxt and nxt.get("href"):
            u = urllib.parse.urlparse(nxt["href"])
            path = u.path + ("?" + u.query if u.query else "")
        else:
            path = None
    where = {}
    for g, s in spaces.items():
        og = (((s.get("relationships") or {}).get("organization") or {}).get("data") or {}).get("guid")
        where[g] = f"{orgs.get(og, '?')}/{s.get('name', '?')}"
    return apps, where


def droplet_image(cf, guid: str):
    d = cf(f"/v3/apps/{guid}/droplets/current")
    if d.get("errors"):
        return None
    img = d.get("image")
    return img if isinstance(img, str) and img else None


def deviations(app: dict, image, rules: dict) -> tuple[list[tuple[str, str]], list[str]]:
    """(Abweichungen [(Regel, Wert)], nicht pruefbare Punkte)."""
    lc = app.get("lifecycle") or {}
    typ, data = lc.get("type"), lc.get("data") or {}
    dev, unknown = [], []
    if typ in ("buildpack", "cnb") and data.get("stack") != rules["stack"]:
        dev.append(("R1", str(data.get("stack") or "?")))
    if typ != "cnb":
        dev.append(("R2", str(typ or "?")))
    if typ == "docker":
        if image is None:
            unknown.append("R4: kein Droplet, Image unbekannt")
        elif not allowed(normalize(image), rules["r4_praefixe"]):
            dev.append(("R4", repo_part(normalize(image))))
    if typ == "cnb":
        for bp in data.get("buildpacks") or []:
            ref = normalize(str(bp))
            if not allowed(ref, rules["r5_praefixe"]) or not pinned(ref):
                dev.append(("R5", ref))
    return dev, unknown


def _matches(e: dict, name: str, where: str, regel: str, wert: str) -> bool:
    if e["app"] != name or e["regel"] != regel or ("space" in e and e["space"] != where):
        return False
    if regel in ("R4", "R5"):  # Image- bzw. Buildpack-Praefix, beide Seiten normalisiert
        return wert.startswith(normalize(e["wert"]))
    return e["wert"] == wert


def load_repo_exceptions(gh, repo: str, rules: dict):
    """(Eintraege, None) oder (None, Grund fuer NICHT PRUEFBAR)."""
    if not REPO_RE.match(repo):
        return None, f"Annotation {ANNOT} ist kein owner/repo"
    if repo.split("/", 1)[0] not in rules["konten"]:
        return None, "Konto der Annotation nicht auf der Liste erlaubter Konten"
    try:
        meta = gh(f"repos/{repo}")
        if meta.get("private") is not False:
            return None, "privates Repo - erst mit reinem Lese-Token pruefbar"
        f = gh(f"repos/{repo}/contents/{FILE}")
    except NotFound:
        return None, f"{FILE} fehlt in {repo}"
    if not isinstance(f, dict) or f.get("type") != "file" or f.get("encoding") != "base64":
        return None, f"{FILE} ist keine Datei"
    if not isinstance(f.get("size"), int) or f["size"] > MAX_BYTES:
        return None, f"{FILE} groesser als 64 KB"
    try:
        raw = base64.b64decode(f.get("content") or "", validate=False)
        if len(raw) > MAX_BYTES:
            return None, f"{FILE} groesser als 64 KB"
        return parse_exceptions(raw.decode("utf-8"), rules["max_tage"]), None
    except (ValueError, UnicodeDecodeError) as e:
        return None, f"{FILE} ungueltig: {str(e)[:100]}"


def _clean(s: str, n: int) -> str:
    s = " ".join(str(s).split())
    return s if len(s) <= n else s[: n - 1] + "…"


def check(cf, gh, rules: dict, today: dt.date) -> tuple[list[tuple[str, str]], int]:
    """([(Status, Zeile)], Exit-Code)."""
    apps, where = list_apps(cf)
    cache: dict[str, tuple] = {}
    lines, alarm = [], False
    for app in apps:  # Reihenfolge der Ausgabe legt main fest
        name = str(app.get("name", "?"))
        sg = (((app.get("relationships") or {}).get("space") or {}).get("data") or {}).get("guid")
        loc = where.get(sg, "?/?")
        label = f"{loc}/{name}"
        typ = (app.get("lifecycle") or {}).get("type")
        image = droplet_image(cf, app["guid"]) if typ == "docker" else None
        dev, unknown = deviations(app, image, rules)
        for u in unknown:
            lines.append(("NICHT PRUEFBAR", f"{label} {u}"))
            alarm = True
        if not dev:
            if not unknown:
                lines.append(("OK", label))
            continue
        repo = ((app.get("metadata") or {}).get("annotations") or {}).get(ANNOT)
        entries, why = None, None
        if not repo:
            why = "keine Annotation " + ANNOT
        else:
            if repo not in cache:
                cache[repo] = load_repo_exceptions(gh, str(repo), rules)
            entries, why = cache[repo]
        for regel, wert in dev:
            if entries is None:
                status = "VERSTOSS" if not repo else "NICHT PRUEFBAR"
                lines.append((status, f"{label} {regel} {wert} - {why}"))
                alarm = True
                continue
            hit = next((e for e in entries if _matches(e, name, loc, regel, wert)), None)
            if hit is None:
                lines.append(("VERSTOSS", f"{label} {regel} {wert} - keine passende Ausnahme in {repo}"))
                alarm = True
            elif hit["ablauf"] < today:
                lines.append(("ABGELAUFEN", f"{label} {regel} {wert} - seit {hit['ablauf'].isoformat()}"))
                alarm = True
            else:
                soon = (hit["ablauf"] - today).days <= rules["warn_tage"]
                alarm |= soon
                lines.append(("AUSNAHME", f"{label} {regel} {wert} bis {hit['ablauf'].isoformat()}"
                              + (" (laeuft bald ab)" if soon else "")
                              + f" - {_clean(hit['begruendung'], rules['begruendung_max'])}"))
    return lines, 3 if alarm else 0


def main(argv=None) -> int:
    try:
        rules = load_rules()
        lines, rc = check(cf_curl, gh_api, rules, dt.date.today())
    except CheckError as e:
        print(f"basis-check: {e}", file=sys.stderr)
        return 1
    for status, text in sorted(lines, key=lambda x: (RANK[x[0]], x[1])):
        print(f"{status} {text}")
    if not lines:
        print("OK keine Apps")
    return rc


if __name__ == "__main__":
    sys.exit(main())
