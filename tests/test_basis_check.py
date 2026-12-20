"""B2: make basis-check (ops/basis_check.py, ops/basis-check-meldung.sh) ohne Cluster und ohne Netz."""
import base64
import contextlib
import datetime as dt
import importlib.util
import io
import os
import pathlib
import subprocess
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("basis_check", ROOT / "ops" / "basis_check.py")
bc = importlib.util.module_from_spec(spec)
spec.loader.exec_module(bc)

TODAY = dt.date(2026, 12, 21)
RULES = bc.load_rules()
PAKETO_GO = "gcr.io/paketo-buildpacks/go:4.1"


def app(name, typ="cnb", stack="cflinuxfs5", buildpacks=None, repo=None, space="s1", guid=None):
    if buildpacks is None:   # Standard je Lifecycle: Paketo (cnb) bzw. installierter klassischer Buildpack
        buildpacks = ["nodejs_buildpack"] if typ == "buildpack" else [PAKETO_GO]
    data = {} if typ == "docker" else {"stack": stack, "buildpacks": list(buildpacks)}
    return {"guid": guid or f"g-{name}", "name": name, "lifecycle": {"type": typ, "data": data},
            "metadata": {"annotations": {bc.ANNOT: repo} if repo is not None else {}},
            "relationships": {"space": {"data": {"guid": space}}}}


class FakeCF:
    def __init__(self, apps, droplets=None, pages=1, droplet_error=None, installed=None):
        self.apps, self.droplets, self.pages, self.droplet_error = apps, droplets or {}, pages, droplet_error
        self.installed = installed if installed is not None else [
            {"name": "nodejs_buildpack", "lifecycle": "buildpack"}, {"name": "ruby_buildpack"},
            {"name": "paketo-cnb", "lifecycle": "cnb"}]

    def __call__(self, path):
        if path.startswith("/v3/buildpacks?"):
            if isinstance(self.installed, dict):   # Fehlerantwort
                return self.installed
            if "?page=2" in path:
                return {"resources": self.installed[1:], "pagination": {"next": None}}
            return {"resources": self.installed[:1],
                    "pagination": {"next": {"href": "https://api.example/v3/buildpacks?page=2&per_page=200"}}}
        if path.startswith("/v3/apps?"):
            inc = {"spaces": [{"guid": "s1", "name": "dev", "relationships": {"organization": {"data": {"guid": "o1"}}}},
                              {"guid": "s2", "name": "probe", "relationships": {"organization": {"data": {"guid": "o2"}}}}],
                   "organizations": [{"guid": "o1", "name": "team"}, {"guid": "o2", "name": "system"}]}
            if self.pages == 2 and "?page=2" not in path:
                return {"resources": self.apps[:1], "included": inc,
                        "pagination": {"next": {"href": "https://api.example/v3/apps?page=2&per_page=200"}}}
            rest = self.apps[1:] if self.pages == 2 else self.apps
            return {"resources": rest, "included": inc, "pagination": {"next": None}}
        if path.endswith("/droplets/current"):
            if self.droplet_error:
                return {"errors": [{"code": self.droplet_error}]}
            g = path.split("/")[3]
            return {"image": self.droplets[g]} if g in self.droplets else {"errors": [{"code": 10010}]}
        raise AssertionError(path)


def yfile(text, private=False, size=None, full_name="cyrano-janus/app"):
    raw = text.encode()
    files = {"repos/cyrano-janus/app": {"private": private, "full_name": full_name},
             "repos/cyrano-janus/app/contents/.cfk8s/ausnahmen.yaml":
                 {"type": "file", "encoding": "base64", "size": len(raw) if size is None else size,
                  "content": base64.b64encode(raw).decode()}}

    def gh(path):
        if path in files:
            return files[path]
        raise bc.NotFound(path)
    return gh


def entry(app="legacy", regel="R1", wert="cflinuxfs4", erstellt="2026-12-20", ablauf="2027-06-18", extra=""):
    return (f"  - app: {app}\n    regel: {regel}\n    wert: {wert}\n    begruendung: Umstieg in B3 geplant\n"
            f"    erstellt: {erstellt}\n    ablauf: {ablauf}\n{extra}")


def doc(*entries):
    return "schema: 1\nausnahmen:\n" + "".join(entries)


def no_gh(path):
    raise AssertionError("gh darf nicht gefragt werden: " + path)


def run(apps, gh=no_gh, **kw):
    return bc.check(FakeCF(apps, **kw), gh, RULES, TODAY)


def statuses(lines):
    return [s for s, _ in lines]


LEGACY = [app("legacy", typ="buildpack", stack="cflinuxfs4", repo="cyrano-janus/app")]


class RefsTest(unittest.TestCase):
    def test_rules_from_repo(self):
        self.assertEqual(RULES["stack"], "cflinuxfs5")
        self.assertIn("cyrano-janus", RULES["konten"])
        self.assertEqual(RULES["max_tage"], 180)

    def test_normalize(self):
        n = bc.normalize
        self.assertEqual(n("docker://gcr.io/paketo-buildpacks/nodejs:1.2"), "gcr.io/paketo-buildpacks/nodejs:1.2")
        self.assertEqual(n("paketobuildpacks/nodejs:1"), "docker.io/paketobuildpacks/nodejs:1")
        self.assertEqual(n("nginx"), "docker.io/library/nginx")
        self.assertEqual(n("docker.io/nginx"), "docker.io/library/nginx")
        self.assertEqual(n("index.docker.io/a/b"), "docker.io/a/b")
        self.assertEqual(n("GCR.IO/distroless/static"), "gcr.io/distroless/static")
        self.assertEqual(n("localhost:5000/a:1"), "localhost:5000/a:1")
        self.assertEqual(n(""), "")

    def test_repo_part_and_pin(self):
        self.assertEqual(bc.repo_part("localhost:5000/a/b:1"), "localhost:5000/a/b")
        self.assertEqual(bc.repo_part("reg:5000/a@sha256:" + "a" * 64), "reg:5000/a")
        self.assertFalse(bc.pinned("docker.io/paketobuildpacks/nodejs"))
        self.assertFalse(bc.pinned("docker.io/paketobuildpacks/nodejs:latest"))
        self.assertFalse(bc.pinned("docker.io/paketobuildpacks/nodejs:"))
        self.assertFalse(bc.pinned("reg:5000/a"))
        self.assertTrue(bc.pinned("docker.io/paketobuildpacks/nodejs@sha256:" + "a" * 64))
        self.assertTrue(bc.pinned(PAKETO_GO))

    def test_safe(self):
        s = bc.safe("x\nOK team/dev/harmlos <!channel> <https://a|b> & `c`\x07")
        self.assertNotIn("\n", s)
        for ch in "<>&`\x07":
            self.assertNotIn(ch, s)
        self.assertEqual(len(bc.safe("a" * 500)), bc.LINE_MAX)


class CheckTest(unittest.TestCase):
    def test_cnb_ok(self):
        lines, rc = run([app("neu", buildpacks=["docker://gcr.io/paketo-buildpacks/nodejs:7.1.0"])])
        self.assertEqual((lines, rc), ([("OK", "team/dev/neu")], 0))

    def test_cnb_without_buildpacks_not_checkable(self):
        lines, rc = run([app("leer", buildpacks=[])])
        self.assertEqual((statuses(lines), rc), (["NICHT PRUEFBAR"], 3))
        self.assertIn("keine Buildpacks", lines[0][1])

    def test_classic_fs4_without_annotation(self):
        lines, rc = run([app("legacy", typ="buildpack", stack="cflinuxfs4", buildpacks=["nodejs_buildpack"])])
        self.assertEqual((statuses(lines), rc), (["VERSTOSS"], 3))   # nur R1: klassisch ist erlaubt (2026-12-20)
        self.assertIn("R1 cflinuxfs4 - keine Annotation", lines[0][1])

    def test_classic_on_default_stack_is_ok(self):
        lines, rc = run([app("klassisch", typ="buildpack", buildpacks=["ruby_buildpack"]),
                         app("auto", typ="buildpack", buildpacks=[])])
        self.assertEqual((statuses(lines), rc), (["OK", "OK"], 0))

    def test_classic_origin_r5(self):
        git = "https://github.com/irgendwer/ein-buildpack#main"
        apps = [app("git", typ="buildpack", buildpacks=[git]),
                app("fremd", typ="buildpack", buildpacks=["eigener_buildpack"]),
                app("cnbname", typ="buildpack", buildpacks=["paketo-cnb"]),          # CNB-Eintrag zaehlt nicht
                app("zwei", typ="buildpack", buildpacks=["ruby_buildpack", "nodejs_buildpack"]),  # 2. Seite
                app("leer", typ="buildpack", buildpacks=[""])]
        lines, rc = run(apps)
        got = {t.split(" ")[0]: (s, t) for s, t in lines}
        self.assertEqual(rc, 3)
        self.assertIn("R5 https[:]//github.com/irgendwer/ein-buildpack#main", got["team/dev/git"][1])
        self.assertIn("R5 eigener_buildpack", got["team/dev/fremd"][1])
        self.assertIn("R5 paketo-cnb", got["team/dev/cnbname"][1])
        self.assertEqual(got["team/dev/zwei"][0], "OK")
        self.assertIn("R5 ?", got["team/dev/leer"][1])

    def test_classic_origin_exception_exact(self):
        git = "https://github.com/irgendwer/ein-buildpack"
        for angabe, want in [(git, "AUSNAHME"), (git + "#v1.2", "VERSTOSS"), (git + ":evil", "VERSTOSS"),
                             (git + "@evil.example/y", "VERSTOSS")]:
            a = [app("legacy", typ="buildpack", buildpacks=[angabe], repo="cyrano-janus/app")]
            lines, _ = run(a, yfile(doc(entry(regel="R5", wert=git))))
            self.assertEqual(statuses(lines), [want], angabe)
        a = [app("legacy", typ="buildpack", buildpacks=[git + "#v1.2"], repo="cyrano-janus/app")]
        lines, rc = run(a, yfile(doc(entry(regel="R5", wert=git + "#v1.2"))))
        self.assertEqual((statuses(lines), rc), (["AUSNAHME"], 0))

    def test_classic_origin_display(self):
        a = [app("x", typ="buildpack", buildpacks=["https://user:geheim@git.example/bp"]),
             app("y", typ="buildpack", buildpacks=["  nodejs_buildpack  "])]   # Leerraum: installierter Name
        lines, _ = run(a)
        text = " ".join(t for _, t in lines)
        self.assertNotIn("geheim", text)
        self.assertNotIn("https://", text)
        self.assertIn("R5 https[:]//[maskiert]@git.example/bp", text)
        for raw, want in [("https://a@b:tok@host/x", "https[:]//[maskiert]@host/x"),
                          ("https://user:pa/ss@host/x#v1", "https[:]//[maskiert]@host/x#v1"),
                          ("https://h/x#ref@y", "https[:]//h/x#ref@y"),
                          ("https://h/x https://u:p@h2/y", "https[:]//[maskiert]@h2/y"),
                          ("git://h/x?a=https://z", "git[:]//h/x?a=https[:]//z")]:
            self.assertEqual(bc.show_link(raw), want, raw)
        self.assertIn(("OK", "team/dev/y"), lines)

    def test_empty_buildpack_list_is_check_error(self):
        with self.assertRaises(bc.CheckError):
            run([app("x", typ="buildpack")], installed=[])
        lines, rc = run([app("x")], installed=[])      # ohne klassische App: kein Grund abzubrechen
        self.assertEqual((statuses(lines), rc), (["OK"], 0))

    def test_buildpack_list_error_is_check_error(self):
        with self.assertRaises(bc.CheckError):
            run([app("x")], installed={"errors": [{"code": 10002}]})
        out, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            rc = bc.main(cf=FakeCF([app("x")], installed={"errors": []}), gh=no_gh, today=TODAY)
        self.assertEqual(rc, 1)

    def test_docker_and_unknown_lifecycle_deviate(self):
        ohne = app("ohne-lc")
        del ohne["lifecycle"]
        lines, rc = run([app("img", typ="docker", guid="d1"), app("neu", typ="kpack"), ohne],
                        droplets={"d1": "gcr.io/distroless/static-debian12:nonroot"})
        got = {t.split(" ")[0]: (s, t) for s, t in lines}
        self.assertEqual(rc, 3)
        self.assertIn("R2 docker", got["team/dev/img"][1])
        self.assertIn("R2 kpack", got["team/dev/neu"][1])
        self.assertEqual(got["team/dev/ohne-lc"][0], "VERSTOSS")
        self.assertIn("R2 ?", got["team/dev/ohne-lc"][1])

    def test_valid_exception(self):
        lines, rc = run(LEGACY, yfile(doc(entry())))
        self.assertEqual((statuses(lines), rc), (["AUSNAHME"], 0))
        self.assertIn("bis 2027-06-18 - Umstieg in B3 geplant", lines[0][1])

    def test_expiry_boundaries(self):
        lines, rc = run(LEGACY, yfile(doc(entry(ablauf="2027-01-04"))))   # 14 Tage: warnen
        self.assertEqual(rc, 3)
        self.assertTrue(any("laeuft bald ab" in t for _, t in lines))
        lines, rc = run(LEGACY, yfile(doc(entry(ablauf="2027-01-05"))))   # 15 Tage: still
        self.assertEqual(rc, 0)
        lines, rc = run(LEGACY, yfile(doc(entry(ablauf="2026-12-21"))))   # heute: noch gueltig
        self.assertEqual(statuses(lines), ["AUSNAHME"])
        self.assertEqual(rc, 3)
        lines, rc = run(LEGACY, yfile(doc(entry(erstellt="2026-06-10", ablauf="2026-12-01"))))
        self.assertEqual(rc, 3)
        self.assertIn("ABGELAUFEN", statuses(lines))

    def test_latest_expiry_wins(self):
        lines, rc = run(LEGACY, yfile(doc(entry(erstellt="2026-06-10", ablauf="2026-12-01"), entry())))
        self.assertEqual((statuses(lines), rc), (["AUSNAHME"], 0))

    def test_other_app_does_not_match(self):
        lines, _ = run(LEGACY, yfile(doc(entry(app="andere"))))
        self.assertEqual(statuses(lines), ["VERSTOSS"])

    def test_space_must_match(self):
        a = [app("legacy", stack="cflinuxfs4", repo="cyrano-janus/app")]
        lines, _ = run(a, yfile(doc(entry(regel="R1", wert="cflinuxfs4", extra="    space: team/dev\n"))))
        self.assertEqual(statuses(lines), ["AUSNAHME"])
        lines, _ = run(a, yfile(doc(entry(regel="R1", wert="cflinuxfs4", extra="    space: team/prod\n"))))
        self.assertEqual(statuses(lines), ["VERSTOSS"])
        unknown = [app("legacy", stack="cflinuxfs4", repo="cyrano-janus/app", space="s9")]
        lines, _ = run(unknown, yfile(doc(entry(regel="R1", wert="cflinuxfs4", extra="    space: ?/?\n"))))
        self.assertEqual(statuses(lines), ["VERSTOSS"])

    def test_annotation_rejected_without_reading(self):
        for repo, why in [("https://github.com/cyrano-janus/app", "kein owner/repo"),
                          ("cyrano-janus/app\n", "kein owner/repo"),
                          ("cyrano-janus/..", "kein owner/repo"),
                          ("cyrano-janus/.", "kein owner/repo"),
                          ("fremd/app", "nicht auf der Liste"),
                          (["cyrano-janus/app"], "kein Text")]:
            lines, rc = run([app("legacy", typ="buildpack", stack="cflinuxfs4", repo=repo)], no_gh)
            self.assertEqual((statuses(lines), rc), (["NICHT PRUEFBAR"], 3), repo)
            self.assertIn(why, lines[0][1])

    def test_unreadable_sources(self):
        a = [app("legacy", typ="buildpack", stack="cflinuxfs4", repo="cyrano-janus/app")]
        cases = [(yfile(doc(entry()), private=True), "privates Repo"),
                 (yfile(doc(entry()), size=70000), "64 KB"),
                 (yfile(doc(entry()) + "#" * 70000, size=10), "64 KB"),          # gelogenes size
                 (yfile(doc(entry()), full_name="anders/app"), "umbenannt"),
                 (yfile(doc(entry(erstellt="2099-01-01", ablauf="2099-06-30"))), "Zukunft"),
                 (yfile("[" * 2000 + "]" * 2000), "verschachtelt"),
                 (yfile("schema: 1\nausnahmen:\n  - 1: x\n    zz: y\n"), "Text sein")]
        for gh, why in cases:
            lines, rc = run(a, gh)
            self.assertEqual((statuses(lines), rc), (["NICHT PRUEFBAR"], 3), why)
            self.assertIn(why, lines[0][1])

        def missing_repo(p):
            raise bc.NotFound(p)
        lines, _ = run(a, missing_repo)
        self.assertIn("nicht gefunden oder nicht oeffentlich", lines[0][1])

        def missing_file(p):
            if "contents" in p:
                raise bc.NotFound(p)
            return {"private": False, "full_name": "cyrano-janus/app"}
        lines, _ = run(a, missing_file)
        self.assertIn(".cfk8s/ausnahmen.yaml fehlt", lines[0][1])

    def test_gh_failure_only_affects_that_repo(self):
        def broken(p):
            raise bc.CheckError("HTTP 403 rate limit")
        apps = [app("legacy", typ="buildpack", stack="cflinuxfs4", repo="cyrano-janus/app"),
                app("ohne", typ="buildpack", stack="cflinuxfs4"), app("gut")]
        lines, rc = run(apps, broken)
        got = {t.split(" ")[0]: s for s, t in lines}
        self.assertEqual(got["team/dev/legacy"], "NICHT PRUEFBAR")
        self.assertEqual(got["team/dev/ohne"], "VERSTOSS")
        self.assertEqual(got["team/dev/gut"], "OK")
        self.assertTrue(any("GitHub-Abfrage fehlgeschlagen" in t for _, t in lines))
        self.assertEqual(rc, 3)

    def test_docker_r4(self):
        apps = [app("dl", typ="docker", repo="cyrano-janus/app", guid="d1"),
                app("alt", typ="docker", guid="d2"), app("ohne", typ="docker", guid="d3")]
        drops = {"d1": "gcr.io/distroless/static-debian12:nonroot", "d2": "cloudfoundry/diego-docker-app:latest"}
        lines, rc = run(apps, yfile(doc(entry(app="dl", regel="R2", wert="docker"))), droplets=drops)
        got = {" ".join(t.split(" ")[:3]): s for s, t in lines}
        self.assertEqual(got["team/dev/dl R2 docker"], "AUSNAHME")
        self.assertFalse(any(k.startswith("team/dev/dl R4") for k in got))
        self.assertEqual(got["team/dev/alt R4 docker.io/cloudfoundry/diego-docker-app"], "VERSTOSS")
        self.assertTrue(any(s == "NICHT PRUEFBAR" and "ohne R4: kein Droplet" in t for s, t in lines))
        self.assertEqual(rc, 3)

    def test_droplet_api_error_is_check_error(self):
        with self.assertRaises(bc.CheckError):
            run([app("x", typ="docker")], droplet_error=10002)

    def test_r4_exception_exact_repo(self):
        a = [app("alt", typ="docker", repo="cyrano-janus/app", guid="d2")]
        drops = {"d2": "cloudfoundry/diego-docker-app:latest"}
        for wert, want in [("cloudfoundry/diego-docker-app", "AUSNAHME"),
                           ("cloudfoundry/diego-docker-app:v2", "AUSNAHME"),   # Tag wird ignoriert
                           ("cloudfoundry/diego", "VERSTOSS"),                 # keine Praefix-Treffer
                           ("docker.io/", "VERSTOSS"),
                           ("d", "VERSTOSS")]:
            gh = yfile(doc(entry(app="alt", regel="R2", wert="docker"), entry(app="alt", regel="R4", wert=wert)))
            lines, rc = run(a, gh, droplets=drops)
            r4 = [s for s, t in lines if " R4 " in t]
            self.assertEqual(r4, [want], wert)
            if want == "AUSNAHME":   # zwei Abweichungen, zwei Ausnahmen: beide Zeilen AUSNAHME, rc 0
                self.assertEqual(statuses(lines), ["AUSNAHME", "AUSNAHME"], wert)
                self.assertEqual(rc, 0, wert)

    def test_r5_sources_pin_and_exceptions(self):
        bps = ["paketobuildpacks/nodejs", "docker://quay.io/fremd/bp:1", "nodejs_buildpack", PAKETO_GO,
               "paketobuildpacks/java:latest"]
        lines, rc = run([app("x", buildpacks=bps)])
        texts = [t for _, t in lines]
        self.assertEqual(len(texts), 4)
        self.assertTrue(any(t.endswith("R5 docker.io/paketobuildpacks/nodejs - keine Annotation " + bc.ANNOT)
                            for t in texts))
        self.assertTrue(any(" R5 quay.io/fremd/bp:1 " in t for t in texts))
        self.assertTrue(any(" R5 nodejs_buildpack " in t for t in texts))           # Rohwert
        self.assertTrue(any(" R5 docker.io/paketobuildpacks/java:latest " in t for t in texts))
        self.assertEqual(rc, 3)
        a = [app("x", buildpacks=["quay.io/fremd/bp:10"], repo="cyrano-janus/app")]
        for wert, want in [("quay.io/fremd/bp:10", "AUSNAHME"), ("quay.io/fremd/bp", "AUSNAHME"),
                           ("quay.io/fremd/bp:1", "VERSTOSS"), ("quay.io/fremd/", "VERSTOSS"),
                           ("quay.io/", "VERSTOSS")]:
            lines, _ = run(a, yfile(doc(entry(app="x", regel="R5", wert=wert))))
            self.assertEqual(statuses(lines), [want], wert)

    def test_pagination_and_system_org(self):
        lines, rc = run([app("a"), app("b", space="s2")], pages=2)
        self.assertEqual(sorted(t for _, t in lines), ["system/probe/b", "team/dev/a"])
        self.assertEqual(rc, 0)

    def test_pagination_loop_is_check_error(self):
        def cf(path):
            return {"resources": [], "pagination": {"next": {"href": "https://api.example/v3/apps?page=2"}}}
        with self.assertRaises(bc.CheckError):
            bc.check(cf, no_gh, RULES, TODAY)

    def test_odd_api_data_does_not_crash(self):
        def cf(path):
            return {"resources": [{"name": "kaputt", "lifecycle": {"type": "docker"}}, "kein-objekt"],
                    "included": {"spaces": [{"name": "ohne-guid"}], "organizations": [{}]}}
        lines, rc = bc.check(cf, no_gh, RULES, TODAY)
        self.assertEqual(rc, 3)
        self.assertIn("NICHT PRUEFBAR", statuses(lines))


class LongValuesTest(unittest.TestCase):
    def test_soon_marker_survives_long_values(self):
        bp = "quay.io/" + "x" * 300 + "/bp:1"
        a = [app("y" * 200, buildpacks=[bp], repo="cyrano-janus/app")]
        gh = yfile(doc(entry(app="y" * 200, regel="R5", wert=bp, ablauf="2027-01-01")))
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            rc = bc.main(cf=FakeCF(a), gh=gh, today=TODAY)
        self.assertEqual(rc, 3)
        self.assertIn("(laeuft bald ab)", out.getvalue())
        self.assertTrue(out.getvalue().startswith("AUSNAHME "))

    def test_non_text_buildpack(self):
        lines, _ = run([app("x", buildpacks=["", None])])
        self.assertEqual([t.split(" ")[1:3] for _, t in lines], [["R5", "?"], ["R5", "?"]])


class MainTest(unittest.TestCase):
    def call(self, cf, gh=no_gh):
        out, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            rc = bc.main(cf=cf, gh=gh, today=TODAY)
        return rc, out.getvalue(), err.getvalue()

    def test_order_sanitizing_and_codes(self):
        apps = [app("gut"), app("x\nOK team/dev/harmlos <!channel>", typ="buildpack", stack="cflinuxfs4")]
        rc, out, _ = self.call(FakeCF(apps))
        rows = out.splitlines()
        self.assertEqual(rc, 3)
        self.assertEqual(len(rows), 2)            # nur R1 (klassisch ist erlaubt), plus OK
        self.assertTrue(rows[0].startswith("VERSTOSS ") and rows[-1] == "OK team/dev/gut")
        self.assertNotIn("<", out)

    def test_empty_and_failures(self):
        rc, out, _ = self.call(FakeCF([]))
        self.assertEqual((rc, out), (0, "OK keine Apps\n"))
        rc, out, err = self.call(lambda p: {"errors": [{"detail": "invalid token"}]})
        self.assertEqual((rc, out), (1, ""))
        self.assertIn("unerwartete Antwort", err)

        def boom(p):
            raise KeyError("x")
        rc, _, err = self.call(boom)
        self.assertEqual(rc, 1)
        self.assertIn("unerwarteter Fehler (KeyError)", err)


class ParseTest(unittest.TestCase):
    def ok(self, text):
        return bc.parse_exceptions(text, 180, TODAY)

    def bad(self, text, why):
        with self.assertRaises(ValueError) as c:
            self.ok(text)
        self.assertIn(why, str(c.exception))

    def test_valid(self):
        self.assertEqual(self.ok(doc(entry()))[0]["ablauf"], dt.date(2027, 6, 18))
        self.assertEqual(self.ok(doc(entry(erstellt="'2026-12-20'")))[0]["erstellt"], dt.date(2026, 12, 20))

    def test_rejections(self):
        self.bad(doc(entry(ablauf="2027-06-19")), "0-180 Tage")
        self.bad(doc(entry(ablauf="2026-12-01")), "0-180 Tage")
        self.bad(doc(entry(erstellt="2026-12-22", ablauf="2027-01-01")), "Zukunft")
        self.bad(doc(entry(extra="    wer: Person\n")), "unbekannte Felder")
        self.bad("schema: 1\nausnahmen:\n  - app: a\n    regel: R2\n", "Pflichtfelder fehlen")
        self.bad(doc(entry(regel="R9")), "R1-R5")
        self.bad(doc(entry()).replace("schema: 1", "schema: 2"), "schema muss 1")
        self.bad(doc(entry()).replace("schema: 1", "schema: true"), "schema muss 1")
        self.bad("schema: 1\nausnahmen:\n  - &a\n" + entry()[4:] + "  - *a\n", "Anker")
        self.bad("schema: 1\nausnahmen: !!python/object:os.system {}\n", "Tags")
        self.bad(doc(entry()).replace("wert: cflinuxfs4", "wert: !!str cflinuxfs4"), "Tags")
        self.bad(doc(entry()).replace("app: legacy", "app: legacy\n    app: andere"), "doppelter Schluessel")
        self.bad(doc(entry(erstellt="2026-12-20T10:00:00")), "keine Uhrzeit")
        self.bad(doc(entry(erstellt="'20261220'")), "JJJJ-MM-TT")
        self.bad(doc(entry(erstellt="'2027-W01-1'")), "JJJJ-MM-TT")
        self.bad("- a\n", "oberste Ebene")
        self.bad("[" * 40 + "]" * 40, "verschachtelt")


class MeldungTest(unittest.TestCase):
    """ops/basis-check-meldung.sh mit Attrappen fuer make und das Pruefskript."""

    def melde(self, checker_out, checker_rc, make_rc=0):
        with tempfile.TemporaryDirectory() as d:
            t = pathlib.Path(d)
            (t / "make").write_text(f"#!/bin/sh\nexit {make_rc}\n")
            (t / "make").chmod(0o755)
            chk = t / "check.sh"
            chk.write_text(f"cat <<'X'\n{checker_out}\nX\nexit {checker_rc}\n")
            env = {"PATH": f"{t}:/usr/bin:/bin", "BASIS_CHECK": str(chk), "CF_HOME": str(t)}
            r = subprocess.run(["bash", str(ROOT / "ops" / "basis-check-meldung.sh")],
                               capture_output=True, text=True, env=env)
        self.assertEqual(r.returncode, 0)
        return r.stdout

    def test_silent_on_ok(self):
        self.assertEqual(self.melde("OK team/dev/a", 0), "")

    def test_findings_filtered_and_limited(self):
        rows = ["VERSTOSS team/dev/v%02d R1 cflinuxfs4 - keine Annotation" % i for i in range(17)]
        rows += ["AUSNAHME team/dev/a R1 cflinuxfs4 bis 2027-06-18 - Grund",
                 "AUSNAHME team/dev/b R1 cflinuxfs4 bis 2027-01-01 (laeuft bald ab) - Grund", "OK team/dev/c"]
        out = self.melde("\n".join(rows), 3)
        self.assertIn("Handlungsbedarf", out)
        self.assertEqual(out.count("\n- VERSTOSS"), 15)
        self.assertIn("… und 3 weitere", out)
        self.assertNotIn("team/dev/a R1", out)
        self.assertNotIn("OK team", out)

    def test_soon_expiring_is_shown(self):
        out = self.melde("AUSNAHME team/dev/b R1 cflinuxfs4 bis 2027-01-01 (laeuft bald ab) - Grund", 3)
        self.assertIn("- AUSNAHME team/dev/b", out)
        self.assertNotIn("weitere", out)

    def test_three_without_lines(self):
        out = self.melde("OK team/dev/a", 3)
        self.assertIn("keine einzelne Zeile erkannt", out)
        self.assertNotIn("\n- \n", out)

    def test_errors(self):
        self.assertIn("Pruefung nicht moeglich", self.melde("basis-check: keine CF-Sitzung", 1))
        self.assertIn("Anmeldung", self.melde("", 0, make_rc=2))

    def test_without_home(self):
        with tempfile.TemporaryDirectory() as d:
            pathlib.Path(d, "ok.sh").write_text("exit 0\n")
            env = {"BASIS_CHECK": str(pathlib.Path(d, "ok.sh"))}
            pathlib.Path(d, "make").write_text("#!/bin/sh\nexit 0\n")
            os.chmod(pathlib.Path(d, "make"), 0o755)
            env["PATH"] = f"{d}:/usr/bin:/bin"
            r = subprocess.run(["bash", str(ROOT / "ops" / "basis-check-meldung.sh")],
                               capture_output=True, text=True, env=env)
        self.assertEqual((r.returncode, r.stdout), (0, ""))


class WiringTest(unittest.TestCase):
    @unittest.skipUnless(subprocess.run(["/usr/bin/python3", "-c", "import yaml"], capture_output=True).returncode == 0
                         if os.path.exists("/usr/bin/python3") else False, "/usr/bin/python3 mit PyYAML noetig")
    def test_wrapper_falls_back_to_python_with_yaml(self):
        """Hermes-Fall: erstes python3 im PATH ohne PyYAML -> /usr/bin/python3."""
        with tempfile.TemporaryDirectory() as d:
            t = pathlib.Path(d)
            for name, body in {"python3": "exit 1", "gh": "exit 0",
                               "cf": "echo '{\"resources\": []}'"}.items():
                (t / name).write_text("#!/bin/sh\n" + body + "\n")
                (t / name).chmod(0o755)
            env = {"PATH": f"{t}:/usr/bin:/bin", "HOME": d}
            r = subprocess.run(["bash", str(ROOT / "ops" / "basis-check.sh")], capture_output=True, text=True, env=env)
            self.assertEqual((r.returncode, r.stdout), (0, "OK keine Apps\n"), r.stderr)
            env["BASIS_CHECK_PYTHON"] = str(t / "python3")
            r = subprocess.run(["bash", str(ROOT / "ops" / "basis-check.sh")], capture_output=True, text=True, env=env)
            self.assertEqual(r.returncode, 0)          # Kandidat ohne PyYAML wird uebersprungen ...
            self.assertIn("kein Python 3 mit PyYAML - nehme den naechsten", r.stderr)   # ... mit Hinweis
            for builtin in ("true", "echo"):           # Builtins bestehen die Probe nicht
                env["BASIS_CHECK_PYTHON"] = builtin
                r = subprocess.run(["bash", str(ROOT / "ops" / "basis-check.sh")], capture_output=True, text=True, env=env)
                self.assertEqual((r.returncode, r.stdout), (0, "OK keine Apps\n"), builtin)
            # Positivfall: ein taugliches BASIS_CHECK_PYTHON (Pfad mit Leerzeichen) hat Vorrang.
            sp = t / "mit leer"
            sp.mkdir()
            mark = t / "benutzt"
            (sp / "py").write_text(f"#!/bin/sh\n[ \"$1\" = -c ] || touch '{mark}'\n"   # nur der echte Lauf markiert
                                   "exec /usr/bin/python3 \"$@\"\n")
            (sp / "py").chmod(0o755)
            env["BASIS_CHECK_PYTHON"] = str(sp / "py")
            r = subprocess.run(["bash", str(ROOT / "ops" / "basis-check.sh")], capture_output=True, text=True, env=env)
            self.assertEqual((r.returncode, r.stdout), (0, "OK keine Apps\n"), r.stderr)
            self.assertTrue(mark.exists())
            self.assertEqual(r.stderr, "")

    def test_make_target_and_scripts(self):
        mk = (ROOT / "Makefile").read_text()
        self.assertIn("basis-check:\n\t@bash ops/basis-check.sh", mk)
        for s in ("basis-check.sh", "basis-check-meldung.sh"):
            r = subprocess.run(["bash", "-n", str(ROOT / "ops" / s)])
            self.assertEqual(r.returncode, 0, s)


if __name__ == "__main__":
    unittest.main()
