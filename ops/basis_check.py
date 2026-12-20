#!/usr/bin/env python3
"""basis-check (Stufe B2): CF-Apps gegen die Basis-Image-Regeln pruefen - nur lesend.

Regeln und Ausnahmeformat: docs/basis-images-entwurf.md, docs/ausnahmen-format.md.
Geprueft werden alle Apps aller Orgs (auch `system`, auch gestoppte, E10):

  R1  Stack (nur buildpack/cnb)          erlaubt: Standard-Stack aus cf/capi-overrides.yaml
  R2  Lifecycle                          erlaubt: cnb und buildpack (klassisch); docker nur mit Ausnahme
  R4  Image einer Docker-App (Droplet)   erlaubt: Praefixe aus cf/basis-regeln.json
  R5  Quelle der Buildpacks              CNB: Praefixe aus cf/basis-regeln.json, gepinnt (Tag ausser `latest`,
                                         oder Digest); keine Angabe = NICHT PRUEFBAR.
                                         Klassisch (seit 2026-12-20): nur Namen der auf der Plattform installierten
                                         Buildpacks (/v3/buildpacks, Lifecycle buildpack); Git-/HTTP-Links und
                                         unbekannte Namen weichen ab. Keine Angabe (Auto-Erkennung) = OK, denn
                                         erkannt wird nur unter den installierten.

Abweichungen sind erlaubt, wenn das Repo aus der Annotation `cfk8s.io/ausnahmen-repo` (nur owner/repo,
Konto auf der Liste, oeffentlich) unter `.cfk8s/ausnahmen.yaml` eine passende, nicht abgelaufene Ausnahme
fuehrt. Private Repos sind erst mit einem reinen Lese-Token pruefbar (bis dahin NICHT PRUEFBAR). Scheitert
die GitHub-Abfrage fuer ein Repo, gelten nur dessen Abweichungen als NICHT PRUEFBAR; der Rest wird gemeldet.

Eine Zeile je Befund: OK | AUSNAHME | VERSTOSS | ABGELAUFEN | NICHT PRUEFBAR. Alle Fremdwerte (Namen,
Images, Begruendungen, Fehlertexte) werden vor der Ausgabe entschaerft (eine Zeile, keine Steuerzeichen,
kein Slack-Markup ueber < > & und Backticks, Laenge begrenzt).

Exit-Codes von ops/basis-check.sh bzw. diesem Skript (`make` selbst endet bei jedem Fehler mit 2):
  0  alles OK oder gueltige Ausnahmen.
  3  mindestens ein VERSTOSS, ABGELAUFEN oder NICHT PRUEFBAR, oder eine Ausnahme laeuft binnen `warn_tage` ab.
  1  Pruefung selbst nicht moeglich (keine CF-Sitzung, CF-API-Fehler, Konfiguration). Vorrang vor 3.

Gemessen 2026-12-20 (B3, FINDINGS #39): CF fuehrt die Buildpacks einer CNB-App als
`docker://docker.io/paketobuildpacks/<name>:<tag>[@sha256:...]`. Andere Formen werden normalisiert;
unbekannte gelten als Abweichung von R5 und erscheinen im Rohwert.
"""
from __future__ import annotations

import base64
import datetime as dt
import json
import os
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
MAX_DEPTH = 32          # Klammertiefe in der Ausnahmedatei (Schutz gegen langsames Parsen)
MAX_PAGES = 1000
LINE_MAX = 420         # Zeile gesamt; Fremdwerte zusaetzlich einzeln auf FIELD_MAX
FIELD_MAX = 120
REPO_RE = re.compile(r"[A-Za-z0-9][A-Za-z0-9-]{0,38}/[A-Za-z0-9._-]{1,100}")
DATE_RE = re.compile(r"\d{4}-\d{2}-\d{2}")
CF_NOT_FOUND = 10010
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
        if type(rules.get(k)) is not int or rules[k] <= 0:
            raise CheckError(f"cf/basis-regeln.json: {k} ungueltig")
    rules["stack"] = stack
    return rules


# ------------------------------------------------------------------ Ausgabe

_CTRL = re.compile(r"[\x00-\x1f\x7f-\x9f\u200b-\u200f\u2028-\u202e\u2060-\u2064\ufeff]")  # auch Bidi/Zero-Width


def safe(s, n: int = LINE_MAX) -> str:
    """Fremdwert fuer Terminal und Slack: eine Zeile, ohne Steuerzeichen und Markup-Zeichen, begrenzt."""
    s = _CTRL.sub(" ", str(s))
    s = s.replace("<", "‹").replace(">", "›").replace("&", "+").replace("`", "'")
    s = " ".join(s.split())
    return s if len(s) <= n else s[: n - 1] + "…"


# ------------------------------------------------------------------ Image-Referenzen

def show_link(v: str) -> str:
    """Anzeige einer Buildpack-Angabe: Zugangsdaten vor dem @ maskieren, Schema entschaerft (kein Auto-Link)."""
    m = re.match(r"^([A-Za-z][A-Za-z0-9+.-]*)://(.*)$", v, re.S)
    if not m:
        return v
    rest = m.group(2)
    at = re.split(r"[?#]", rest, maxsplit=1)[0].rfind("@")   # Userinfo bis zum letzten @ vor ?/# (auch mit / darin)
    if at >= 0:
        rest = "[maskiert]@" + rest[at + 1:]
    return (f"{m.group(1)}[:]//" + rest).replace("://", "[:]//")


def normalize(ref: str) -> str:
    """docker:// weg, Registry klein, Docker Hub ausgeschrieben (nginx -> docker.io/library/nginx)."""
    ref = ref.strip()
    if ref.startswith("docker://"):
        ref = ref[len("docker://"):]
    if not ref:
        return ref
    first, _, rest = ref.partition("/")
    if rest and ("." in first or ":" in first or first.lower() == "localhost"):
        host = first.lower()
        if host in ("index.docker.io", "registry-1.docker.io"):
            host = "docker.io"
    else:
        host, rest = "docker.io", ref
    if host == "docker.io" and "/" not in rest:
        rest = "library/" + rest
    return f"{host}/{rest}"


def repo_part(ref: str) -> str:
    """Referenz ohne Tag und Digest."""
    ref = ref.split("@", 1)[0]
    head, _, last = ref.rpartition("/")
    if ":" in last:
        last = last.split(":", 1)[0]
    return f"{head}/{last}" if head else last


def pinned(ref: str) -> bool:
    """Digest, oder Tag, der weder leer noch `latest` ist."""
    if re.search(r"@sha256:[0-9a-f]{64}$", ref):
        return True
    last = ref.split("@", 1)[0].rpartition("/")[2]
    tag = last.split(":", 1)[1] if ":" in last else ""
    return bool(tag) and tag != "latest"


def allowed(ref: str, prefixes) -> bool:
    return any(ref.startswith(p) for p in prefixes)


# ------------------------------------------------------------------ Ausnahmedatei

class _StrictLoader(yaml.SafeLoader):
    """safe_load mit Text-Schluesseln ohne Dubletten."""


def _strict_mapping(loader, node):
    seen = set()
    for k, _ in node.value:
        key = loader.construct_object(k, deep=True)
        if not isinstance(key, str):
            raise ValueError("Schluessel muessen Text sein")
        if key in seen:
            raise ValueError(f"doppelter Schluessel {key}")
        seen.add(key)
    return loader.construct_mapping(node, deep=True)


_StrictLoader.add_constructor(yaml.resolver.BaseResolver.DEFAULT_MAPPING_TAG, _strict_mapping)


def _date(v, field):
    if isinstance(v, dt.datetime):
        raise ValueError(f"{field}: nur Datum, keine Uhrzeit")
    if isinstance(v, dt.date):
        return v
    if isinstance(v, str) and DATE_RE.fullmatch(v):
        try:
            return dt.date.fromisoformat(v)
        except ValueError:
            pass
    raise ValueError(f"{field}: kein Datum JJJJ-MM-TT")


def _depth_ok(text: str) -> bool:
    depth = 0
    for ch in text:
        if ch in "[{":
            depth += 1
            if depth > MAX_DEPTH:
                return False
        elif ch in "]}":
            depth = max(0, depth - 1)
    return True


def parse_exceptions(text: str, max_days: int, today: dt.date) -> list[dict]:
    """Ausnahmedatei pruefen; ValueError mit lesbarem Grund bei jedem Formfehler."""
    if not _depth_ok(text):
        raise ValueError(f"zu tief verschachtelt (mehr als {MAX_DEPTH} Ebenen)")
    try:
        for ev in yaml.parse(text):
            if isinstance(ev, yaml.AliasEvent) or getattr(ev, "anchor", None):
                raise ValueError("YAML-Anker/Aliase nicht erlaubt")
            if getattr(ev, "tag", None):
                raise ValueError("YAML-Tags nicht erlaubt")
        doc = yaml.load(text, Loader=_StrictLoader)  # noqa: S506 - SafeLoader-Unterklasse
    except yaml.YAMLError as e:
        raise ValueError(f"kein gueltiges YAML ({str(e).splitlines()[0][:80]})") from None
    if not isinstance(doc, dict) or set(doc) - {"schema", "ausnahmen"}:
        raise ValueError("oberste Ebene: nur schema und ausnahmen")
    if type(doc.get("schema")) is not int or doc["schema"] != 1:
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
        if made > today:
            raise ValueError(f"Eintrag {n}: erstellt liegt in der Zukunft")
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
        raise CheckError(f"gh api: {r.stderr.strip()[:120]}")
    try:
        return json.loads(r.stdout)
    except ValueError:
        raise CheckError("gh api: keine JSON-Antwort") from None


# ------------------------------------------------------------------ Pruefung

def _guid(obj, *path):
    for p in path:
        obj = obj.get(p) if isinstance(obj, dict) else None
    return obj if isinstance(obj, str) else None


def _pages(cf, path: str):
    """Alle Seiten einer CF-Liste, je Seite die Antwort. Endlose oder kaputte Folgen: CheckError."""
    seen = set()
    while path:
        if path in seen or len(seen) >= MAX_PAGES:
            raise CheckError("Seitenfolge der CF-API endet nicht")
        seen.add(path)
        d = cf(path)
        if not isinstance(d.get("resources"), list):
            raise CheckError(f"unerwartete Antwort auf {path.split('?')[0]}")
        yield d
        href = _guid(d, "pagination", "next", "href")
        if href:
            u = urllib.parse.urlparse(href)
            path = u.path + ("?" + u.query if u.query else "")
        else:
            path = None


def installed_buildpacks(cf) -> set[str]:
    """Namen der auf der Plattform installierten klassischen Buildpacks (alle Stacks, auch deaktivierte)."""
    names = set()
    for d in _pages(cf, "/v3/buildpacks?per_page=200"):
        for b in d["resources"]:
            if isinstance(b, dict) and isinstance(b.get("name"), str) and b.get("lifecycle", "buildpack") == "buildpack":
                names.add(b["name"])
    return names


def list_apps(cf) -> tuple[list[dict], dict]:
    apps, spaces, orgs = [], {}, {}
    for d in _pages(cf, "/v3/apps?per_page=200&include=space.organization"):
        apps += [a for a in d["resources"] if isinstance(a, dict)]
        inc = d.get("included") or {}
        for s in inc.get("spaces") or []:
            if isinstance(s, dict) and isinstance(s.get("guid"), str):
                spaces[s["guid"]] = s
        for o in inc.get("organizations") or []:
            if isinstance(o, dict) and isinstance(o.get("guid"), str):
                orgs[o["guid"]] = str(o.get("name", "?"))
    where = {}
    for g, s in spaces.items():
        og = _guid(s, "relationships", "organization", "data", "guid")
        if og in orgs and isinstance(s.get("name"), str):
            where[g] = f"{orgs[og]}/{s['name']}"
    return apps, where


def droplet_image(cf, guid: str):
    """Image des aktuellen Droplets; None nur, wenn es keines gibt. Andere API-Fehler: CheckError."""
    d = cf(f"/v3/apps/{guid}/droplets/current")
    errs = d.get("errors")
    if errs:
        if all(isinstance(e, dict) and e.get("code") == CF_NOT_FOUND for e in errs):
            return None
        raise CheckError("CF-API-Fehler beim Lesen eines Droplets")
    img = d.get("image")
    return img if isinstance(img, str) and img else None


def deviations(app: dict, image, rules: dict, installed=None) -> tuple[list[tuple[str, str]], list[str]]:
    """(Abweichungen [(Regel, Wert)], nicht pruefbare Punkte). installed: Namen klassischer Buildpacks
    der Plattform; None = Herkunft klassischer Buildpacks nicht pruefen."""
    lc = app.get("lifecycle") if isinstance(app.get("lifecycle"), dict) else {}
    typ = lc.get("type")
    data = lc.get("data") if isinstance(lc.get("data"), dict) else {}
    dev, unknown = [], []
    if typ in ("buildpack", "cnb") and data.get("stack") != rules["stack"]:
        dev.append(("R1", str(data.get("stack") or "?")))
    if typ not in ("buildpack", "cnb"):   # Regel seit 2026-12-20: nur docker (oder Unbekanntes) weicht ab
        dev.append(("R2", str(typ or "?")))
    if typ == "docker":
        if image is None:
            unknown.append("R4: kein Droplet, Image unbekannt")
        elif not allowed(normalize(image), rules["r4_praefixe"]):
            dev.append(("R4", repo_part(normalize(image))))
    if typ == "buildpack" and installed is not None:
        bps = data.get("buildpacks") if isinstance(data.get("buildpacks"), list) else []
        for bp in bps:
            raw = bp.strip() if isinstance(bp, str) else ""
            if raw not in installed:
                dev.append(("R5", raw or "?"))
    if typ == "cnb":
        bps = data.get("buildpacks") if isinstance(data.get("buildpacks"), list) else []
        if not bps:
            unknown.append("R5: keine Buildpacks angegeben, Herkunft unbekannt")
        for bp in bps:
            raw = bp.strip() if isinstance(bp, str) else ""
            if not raw:
                dev.append(("R5", "?"))
                continue
            ref = normalize(raw)
            if not allowed(ref, rules["r5_praefixe"]) or not pinned(ref):
                dev.append(("R5", ref if "/" in raw else raw))
    return dev, unknown


def _matches(e: dict, name: str, where, regel: str, wert: str, klassisch: bool = False) -> bool:
    if e["app"] != name or e["regel"] != regel:
        return False
    if "space" in e and (where is None or e["space"] != where):
        return False
    if regel == "R5" and klassisch:   # klassischer Buildpack: Angabe exakt (inkl. #ref), keine Image-Normalisierung
        return e["wert"].strip() == wert
    if regel == "R4":   # Image-Repo ohne Tag, exakt
        return repo_part(normalize(e["wert"])) == wert
    if regel == "R5":   # exakte Referenz, oder Repo ohne Tag/Digest deckt alle Versionen dieses Repos
        ew, rv = normalize(e["wert"]), normalize(wert)
        return ew == rv or (repo_part(ew) == ew and repo_part(rv) == ew)
    return e["wert"] == wert


def load_repo_exceptions(gh, repo, rules: dict, today: dt.date):
    """(Eintraege, None) oder (None, Grund fuer NICHT PRUEFBAR). Wirft nie."""
    if not isinstance(repo, str):
        return None, f"Annotation {ANNOT} ist kein Text"
    if not REPO_RE.fullmatch(repo) or repo.split("/", 1)[1] in (".", ".."):
        return None, f"Annotation {ANNOT} ist kein owner/repo"
    if repo.split("/", 1)[0].lower() not in {k.lower() for k in rules["konten"]}:
        return None, "Konto der Annotation nicht auf der Liste erlaubter Konten"
    try:
        try:
            meta = gh(f"repos/{repo}")
        except NotFound:
            return None, f"Repo {repo} nicht gefunden oder nicht oeffentlich"
        if not isinstance(meta, dict) or str(meta.get("full_name", "")).lower() != repo.lower():
            return None, f"Repo {repo} wurde umbenannt oder verschoben - Annotation anpassen"
        if meta.get("private") is not False:
            return None, "privates Repo - erst mit reinem Lese-Token pruefbar"
        try:
            f = gh(f"repos/{repo}/contents/{FILE}")
        except NotFound:
            return None, f"{FILE} fehlt in {repo}"
    except CheckError as e:
        return None, f"GitHub-Abfrage fehlgeschlagen ({e})"
    if not isinstance(f, dict) or f.get("type") != "file" or f.get("encoding") != "base64":
        return None, f"{FILE} ist keine Datei"
    if type(f.get("size")) is not int or f["size"] > MAX_BYTES:
        return None, f"{FILE} groesser als 64 KB"
    try:
        raw = base64.b64decode(str(f.get("content") or ""), validate=False)
        if len(raw) > MAX_BYTES:
            return None, f"{FILE} groesser als 64 KB"
        return parse_exceptions(raw.decode("utf-8"), rules["max_tage"], today), None
    except RecursionError:
        return None, f"{FILE} ungueltig: zu tief verschachtelt"
    except (ValueError, UnicodeDecodeError, TypeError) as e:
        return None, f"{FILE} ungueltig: {str(e)[:100]}"


def _classic_with_buildpacks(app: dict) -> bool:
    lc = app.get("lifecycle") if isinstance(app.get("lifecycle"), dict) else {}
    data = lc.get("data") if isinstance(lc.get("data"), dict) else {}
    return lc.get("type") == "buildpack" and bool(data.get("buildpacks"))


def check(cf, gh, rules: dict, today: dt.date) -> tuple[list[tuple[str, str]], int]:
    """([(Status, Zeile)], Exit-Code). Zeilen noch nicht entschaerft (macht main)."""
    apps, where = list_apps(cf)
    installed = installed_buildpacks(cf)
    if not installed and any(_classic_with_buildpacks(a) for a in apps):
        # Klassische Apps mit Angabe, aber kein installierter Buildpack lesbar: unplausibel -> Pruefung nicht moeglich
        raise CheckError("keine klassischen Buildpacks in /v3/buildpacks")
    cache: dict[str, tuple] = {}
    lines, alarm = [], False
    for app in apps:  # Reihenfolge der Ausgabe legt main fest
        name = str(app.get("name", "?"))
        sg = _guid(app, "relationships", "space", "data", "guid")
        loc = where.get(sg)
        label = safe(f"{loc or '?/?'}/{name}", FIELD_MAX)
        typ = _guid(app, "lifecycle", "type")
        guid = app.get("guid") if isinstance(app.get("guid"), str) else None
        image = droplet_image(cf, guid) if typ == "docker" and guid else None
        dev, unknown = deviations(app, image, rules, installed)
        for u in unknown:
            lines.append(("NICHT PRUEFBAR", f"{label} {u}"))
            alarm = True
        if not dev:
            if not unknown:
                lines.append(("OK", label))
            continue
        annots = (app.get("metadata") or {}).get("annotations") if isinstance(app.get("metadata"), dict) else None
        repo = annots.get(ANNOT) if isinstance(annots, dict) else None
        entries, why = None, "keine Annotation " + ANNOT
        if repo is not None:
            key = repo if isinstance(repo, str) else repr(repo)
            if key not in cache:
                cache[key] = load_repo_exceptions(gh, repo, rules, today)
            entries, why = cache[key]
        why = safe(why, FIELD_MAX) if why else why
        for regel, wert_roh in dev:
            klassisch = regel == "R5" and typ == "buildpack"
            wert = safe(show_link(wert_roh) if klassisch else wert_roh, FIELD_MAX)
            if entries is None:
                status = "VERSTOSS" if repo is None else "NICHT PRUEFBAR"
                lines.append((status, f"{label} {regel} {wert} - {why}"))
                alarm = True
                continue
            hits = [e for e in entries if _matches(e, name, loc, regel, wert_roh, klassisch)]
            hit = max(hits, key=lambda e: e["ablauf"]) if hits else None
            if hit is None:
                lines.append(("VERSTOSS", f"{label} {regel} {wert} - keine passende Ausnahme in {safe(repo, FIELD_MAX)}"))
                alarm = True
            elif hit["ablauf"] < today:
                lines.append(("ABGELAUFEN", f"{label} {regel} {wert} - seit {hit['ablauf'].isoformat()}"))
                alarm = True
            else:
                soon = (hit["ablauf"] - today).days <= rules["warn_tage"]
                alarm |= soon
                lines.append(("AUSNAHME", f"{label} {regel} {wert} bis {hit['ablauf'].isoformat()}"
                              + (" (laeuft bald ab)" if soon else "")
                              + f" - {safe(hit['begruendung'], rules['begruendung_max'])}"))
    return lines, 3 if alarm else 0


def main(argv=None, cf=cf_curl, gh=gh_api, today=None) -> int:
    try:
        rules = load_rules()
        lines, rc = check(cf, gh, rules, today or dt.date.today())
    except CheckError as e:
        print(f"basis-check: {safe(e)}", file=sys.stderr)
        return 1
    except Exception as e:  # noqa: BLE001 - lieber eine lesbare Zeile als ein Traceback in Slack
        if os.environ.get("BASIS_CHECK_DEBUG"):
            raise
        print(f"basis-check: unerwarteter Fehler ({type(e).__name__})", file=sys.stderr)
        return 1
    for status, text in sorted(lines, key=lambda x: (RANK[x[0]], x[1])):
        print(f"{status} {safe(text)}")
    if not lines:
        print("OK keine Apps")
    return rc


if __name__ == "__main__":
    sys.exit(main())
