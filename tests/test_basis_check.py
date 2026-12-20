"""B2: make basis-check (ops/basis_check.py) ohne Cluster und ohne Netz."""
import base64
import datetime as dt
import importlib.util
import json
import pathlib
import subprocess
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("basis_check", ROOT / "ops" / "basis_check.py")
bc = importlib.util.module_from_spec(spec)
spec.loader.exec_module(bc)

TODAY = dt.date(2026, 12, 21)
RULES = bc.load_rules()


def app(name, typ="cnb", stack="cflinuxfs5", buildpacks=None, repo=None, space="s1", guid=None):
    data = {} if typ == "docker" else {"stack": stack, "buildpacks": buildpacks or []}
    return {"guid": guid or f"g-{name}", "name": name, "lifecycle": {"type": typ, "data": data},
            "metadata": {"annotations": {bc.ANNOT: repo} if repo else {}},
            "relationships": {"space": {"data": {"guid": space}}}}


class FakeCF:
    def __init__(self, apps, droplets=None, pages=1):
        self.apps, self.droplets, self.pages = apps, droplets or {}, pages

    def __call__(self, path):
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
            g = path.split("/")[3]
            return {"image": self.droplets[g]} if g in self.droplets else {"errors": [{"code": 10010}]}
        raise AssertionError(path)


def yfile(text, private=False, size=None):
    raw = text.encode()
    files = {"repos/cyrano-janus/app": {"private": private},
             "repos/cyrano-janus/app/contents/.cfk8s/ausnahmen.yaml":
                 {"type": "file", "encoding": "base64", "size": size or len(raw),
                  "content": base64.b64encode(raw).decode()}}

    def gh(path):
        if path in files:
            return files[path]
        raise bc.NotFound(path)
    return gh


def entry(app="legacy", regel="R2", wert="buildpack", erstellt="2026-12-20", ablauf="2027-06-18", extra=""):
    return (f"  - app: {app}\n    regel: {regel}\n    wert: {wert}\n    begruendung: Umstieg in B3 geplant\n"
            f"    erstellt: {erstellt}\n    ablauf: {ablauf}\n{extra}")


def doc(*entries):
    return "schema: 1\nausnahmen:\n" + "".join(entries)


def no_gh(path):
    raise AssertionError("gh darf nicht gefragt werden: " + path)


def run(apps, gh=no_gh, **kw):
    return bc.check(FakeCF(apps, **kw), gh, RULES, TODAY)


class RulesTest(unittest.TestCase):
    def test_stack_from_overrides_and_lists(self):
        self.assertEqual(RULES["stack"], "cflinuxfs5")
        self.assertIn("cyrano-janus", RULES["konten"])
        self.assertEqual(RULES["max_tage"], 180)

    def test_normalize_and_pin(self):
        self.assertEqual(bc.normalize("docker://gcr.io/paketo-buildpacks/nodejs:1.2"), "gcr.io/paketo-buildpacks/nodejs:1.2")
        self.assertEqual(bc.normalize("paketobuildpacks/nodejs:1"), "docker.io/paketobuildpacks/nodejs:1")
        self.assertEqual(bc.normalize("nginx"), "docker.io/library/nginx")
        self.assertEqual(bc.repo_part("localhost:5000/a/b:1"), "localhost:5000/a/b")
        self.assertFalse(bc.pinned("docker.io/paketobuildpacks/nodejs"))
        self.assertTrue(bc.pinned("docker.io/paketobuildpacks/nodejs@sha256:" + "a" * 64))


class CheckTest(unittest.TestCase):
    def test_cnb_ok(self):
        lines, rc = run([app("neu", buildpacks=["docker://gcr.io/paketo-buildpacks/nodejs:7.1.0"])])
        self.assertEqual((lines, rc), ([("OK", "team/dev/neu")], 0))

    def test_classic_fs4_without_annotation(self):
        lines, rc = run([app("legacy", typ="buildpack", stack="cflinuxfs4", buildpacks=["nodejs_buildpack"])])
        self.assertEqual(rc, 3)
        self.assertEqual([l[0] for l in lines], ["VERSTOSS", "VERSTOSS"])
        self.assertIn("R1 cflinuxfs4 - keine Annotation", lines[0][1])
        self.assertIn("R2 buildpack", lines[1][1])

    def test_exceptions_valid_soon_expired_other_app(self):
        a = [app("legacy", typ="buildpack", stack="cflinuxfs4", repo="cyrano-janus/app")]
        gh = yfile(doc(entry(), entry(regel="R1", wert="cflinuxfs4")))
        lines, rc = run(a, gh)
        self.assertEqual(rc, 0)
        self.assertTrue(all(s == "AUSNAHME" for s, _ in lines))
        self.assertIn("bis 2027-06-18 - Umstieg in B3 geplant", lines[0][1])
        lines, rc = run(a, yfile(doc(entry(ablauf="2027-01-02"), entry(regel="R1", wert="cflinuxfs4"))))
        self.assertEqual(rc, 3)
        self.assertTrue(any("laeuft bald ab" in t for _, t in lines))
        lines, rc = run(a, yfile(doc(entry(erstellt="2026-06-10", ablauf="2026-12-01"), entry(regel="R1", wert="cflinuxfs4"))))
        self.assertIn("ABGELAUFEN", [s for s, _ in lines])
        lines, rc = run(a, yfile(doc(entry(app="andere"), entry(app="andere", regel="R1", wert="cflinuxfs4"))))
        self.assertEqual([s for s, _ in lines], ["VERSTOSS", "VERSTOSS"])

    def test_space_must_match(self):
        a = [app("legacy", typ="cnb", stack="cflinuxfs4", repo="cyrano-janus/app")]
        lines, _ = run(a, yfile(doc(entry(regel="R1", wert="cflinuxfs4", extra="    space: team/dev\n"))))
        self.assertEqual(lines[0][0], "AUSNAHME")
        lines, _ = run(a, yfile(doc(entry(regel="R1", wert="cflinuxfs4", extra="    space: team/prod\n"))))
        self.assertEqual(lines[0][0], "VERSTOSS")

    def test_unreadable_exception_sources(self):
        a = lambda repo: [app("legacy", typ="buildpack", repo=repo)]  # noqa: E731
        cases = [("https://github.com/cyrano-janus/app", "kein owner/repo"),
                 ("fremd/app", "nicht auf der Liste"),
                 ("cyrano-janus/fehlt", "fehlt in cyrano-janus/fehlt")]
        for repo, why in cases:
            gh = yfile(doc(entry())) if "fehlt" not in repo else (lambda p: (_ for _ in ()).throw(bc.NotFound(p)) if "contents" in p else {"private": False})
            lines, rc = run(a(repo), gh)
            self.assertEqual((lines[0][0], rc), ("NICHT PRUEFBAR", 3), repo)
            self.assertIn(why, lines[0][1])
        lines, _ = run(a("cyrano-janus/app"), yfile(doc(entry()), private=True))
        self.assertIn("privates Repo", lines[0][1])
        lines, _ = run(a("cyrano-janus/app"), yfile(doc(entry()), size=70000))
        self.assertIn("64 KB", lines[0][1])

    def test_docker_r4(self):
        apps = [app("dl", typ="docker", repo="cyrano-janus/app", guid="d1"),
                app("alt", typ="docker", guid="d2"), app("ohne", typ="docker", guid="d3")]
        drops = {"d1": "gcr.io/distroless/static-debian12:nonroot", "d2": "cloudfoundry/diego-docker-app:latest"}
        lines, rc = run(apps, yfile(doc(entry(app="dl", wert="docker"))), droplets=drops)
        got = {t.split(" ")[0] + " " + " ".join(t.split(" ")[1:3]): s for s, t in lines}
        self.assertEqual(got["team/dev/dl R2 docker"], "AUSNAHME")
        self.assertNotIn("team/dev/dl R4 gcr.io/distroless/static-debian12", got)
        self.assertEqual(got["team/dev/alt R4 docker.io/cloudfoundry/diego-docker-app"], "VERSTOSS")
        self.assertTrue(any(s == "NICHT PRUEFBAR" and "ohne R4: kein Droplet" in t for s, t in lines))
        self.assertEqual(rc, 3)

    def test_r4_exception_by_prefix(self):
        a = [app("alt", typ="docker", repo="cyrano-janus/app", guid="d2")]
        gh = yfile(doc(entry(app="alt", wert="docker"), entry(app="alt", regel="R4", wert="cloudfoundry/diego-docker-app")))
        lines, rc = run(a, gh, droplets={"d2": "cloudfoundry/diego-docker-app:latest"})
        self.assertEqual(([s for s, _ in lines], rc), (["AUSNAHME", "AUSNAHME"], 0))

    def test_r5_sources_and_pin(self):
        lines, rc = run([app("x", buildpacks=["paketobuildpacks/nodejs", "docker://quay.io/fremd/bp:1",
                                              "nodejs_buildpack", "gcr.io/paketo-buildpacks/go:4.1"])])
        r5 = [t for _, t in lines]
        self.assertEqual(len(r5), 3)
        self.assertTrue(any("docker.io/paketobuildpacks/nodejs " in t for t in r5))  # ohne Tag
        self.assertTrue(any("quay.io/fremd/bp:1" in t for t in r5))
        self.assertTrue(any("docker.io/library/nodejs_buildpack" in t for t in r5))
        self.assertEqual(rc, 3)

    def test_pagination_and_system_org(self):
        apps = [app("a", buildpacks=["gcr.io/paketo-buildpacks/go:4.1"]),
                app("b", buildpacks=["gcr.io/paketo-buildpacks/go:4.1"], space="s2")]
        lines, rc = run(apps, pages=2)
        self.assertEqual(sorted(t for _, t in lines), ["system/probe/b", "team/dev/a"])
        self.assertEqual(rc, 0)

    def test_cf_failure_is_exit_1(self):
        def cf(path):
            return {"errors": [{"detail": "invalid token"}]}
        with self.assertRaises(bc.CheckError):
            bc.check(cf, no_gh, RULES, TODAY)


class ParseTest(unittest.TestCase):
    def ok(self, text):
        return bc.parse_exceptions(text, 180)

    def bad(self, text, why):
        with self.assertRaises(ValueError) as c:
            self.ok(text)
        self.assertIn(why, str(c.exception))

    def test_valid(self):
        e = self.ok(doc(entry()))[0]
        self.assertEqual(e["ablauf"], dt.date(2027, 6, 18))

    def test_rejections(self):
        self.bad(doc(entry(ablauf="2027-06-19")), "0-180 Tage")
        self.bad(doc(entry(ablauf="2026-12-01")), "0-180 Tage")
        self.bad(doc(entry(extra="    wer: Person\n")), "unbekannte Felder")
        self.bad("schema: 1\nausnahmen:\n  - app: a\n    regel: R2\n", "Pflichtfelder fehlen")
        self.bad(doc(entry(regel="R9")), "R1-R5")
        self.bad(doc(entry()).replace("schema: 1", "schema: 2"), "schema muss 1")
        self.bad("schema: 1\nausnahmen:\n  - &a\n" + entry()[4:] + "  - *a\n", "Anker")
        self.bad("schema: 1\nausnahmen: !!python/object:os.system {}\n", "kein gueltiges YAML")
        self.bad(doc(entry(erstellt="2026-12-20T10:00:00")), "keine Uhrzeit")
        self.bad("- a\n", "oberste Ebene")


class WiringTest(unittest.TestCase):
    def test_make_target_and_wrapper(self):
        mk = (ROOT / "Makefile").read_text()
        self.assertIn("basis-check:\n\t@bash ops/basis-check.sh", mk)
        r = subprocess.run(["bash", "-n", str(ROOT / "ops" / "basis-check.sh")])
        self.assertEqual(r.returncode, 0)


if __name__ == "__main__":
    unittest.main()
