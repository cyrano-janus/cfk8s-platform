"""B3: make cnb-samples (ops/cnb-samples.sh) - Pins gegen R5 und Ablauf mit Attrappen, ohne Cluster und Netz."""
import importlib.util
import json
import os
import pathlib
import re
import subprocess
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "ops" / "cnb-samples.sh"
spec = importlib.util.spec_from_file_location("basis_check", ROOT / "ops" / "basis_check.py")
bc = importlib.util.module_from_spec(spec)
spec.loader.exec_module(bc)


def versions():
    out = {}
    for line in (ROOT / "versions.env").read_text().splitlines():
        m = re.match(r"^([A-Z0-9_]+)=(.*)$", line)
        if m:
            out[m.group(1)] = m.group(2)
    return out


def table():
    """app -> Variable aus bp_var() (CNB), app -> Systembuildpack (klassisch), und die Standard-Auswahl."""
    src = SCRIPT.read_text()
    pairs = dict(re.findall(r"^\s+([a-z-]+-hello)\)\s+echo cnb (CNB_[A-Z_]+) ;;", src, re.M))
    classic = dict(re.findall(r"^\s+([a-z-]+-hello)\)\s+echo buildpack ([a-z_]+_buildpack) ;;", src, re.M))
    auswahl = re.search(r'AUSWAHL="\$\{CNB_SAMPLES:-([^}]*)\}"', src).group(1).split()
    return pairs, classic, auswahl


class PinsTest(unittest.TestCase):
    def test_every_default_app_has_a_pinned_allowed_buildpack(self):
        pairs, classic, auswahl = table()
        env = versions()
        rules = bc.load_rules()
        self.assertEqual(sorted(auswahl), sorted(list(pairs) + list(classic)))
        for app in pairs:
            ref = env.get(pairs[app])
            self.assertTrue(ref, f"{pairs[app]} fehlt in versions.env")
            norm = bc.normalize(ref)
            self.assertTrue(bc.allowed(norm, rules["r5_praefixe"]), ref)
            self.assertRegex(ref, r":[0-9][^@/]*@sha256:[0-9a-f]{64}$", "Tag und Digest")
            self.assertTrue(bc.pinned(norm))

    def test_classic_samples_use_an_installed_pinned_buildpack(self):
        _, classic, auswahl = table()
        env = versions()
        self.assertEqual(classic, {"static-hello": "nginx_buildpack", "ruby-hello": "ruby_buildpack",
                                   "php-hello": "php_buildpack", "dotnet-hello": "dotnet_core_buildpack"})
        mk = (ROOT / "Makefile").read_text()
        for app, bp in classic.items():
            self.assertIn(app, auswahl)
            name = bp[: -len("_buildpack")]
            # Version gepinnt in versions.env (wie buildpack-check.sh den Namen ableitet) ...
            self.assertRegex(env.get(name.upper() + "_BUILDPACK_TAG", ""), r"^[0-9]+\.[0-9]+\.[0-9]+$", bp)
            # ... und von make cf-buildpacks geladen (Image-Name mit Bindestrich).
            self.assertIn(f"{name.replace('_', '-')}:$({name.upper()}_BUILDPACK_TAG)", mk)

    def test_make_target(self):
        mk = (ROOT / "Makefile").read_text()
        self.assertIn("cnb-samples: cf-tools\n\t@bash ops/cnb-samples.sh", mk)
        self.assertEqual(subprocess.run(["bash", "-n", str(SCRIPT)]).returncode, 0)


class FlowTest(unittest.TestCase):
    """Ablauf mit Attrappen: cf (Zustand in Dateien), yq, curl."""

    def run_script(self, *, body="paketo-buildpacks/go", lifecycle=None, push_rc=0, smoke=True, routes=None,
                   droplet_bp=None, apps="go-hello", classic_bp=None):
        with tempfile.TemporaryDirectory() as d:
            t = pathlib.Path(d)
            app = apps.split()[0]
            samples = t / "samples" / app
            samples.mkdir(parents=True)
            (samples / "manifest.yml").write_text(f"applications:\n- name: {app}\n")
            if smoke:
                (samples / "smoke.env").write_text('APP="go-hello"\nEXPECT_BODY="paketo-buildpacks/go"\n'
                                                   '$(touch ' + str(t / "ausgefuehrt") + ')\n')
            env = versions()
            ref = env["CNB_GO_BUILDPACK"]
            bp = classic_bp or f"docker://{ref}"
            lc = lifecycle or {"type": "buildpack" if classic_bp else "cnb",
                               "data": {"stack": "cflinuxfs5", "buildpacks": [bp]}}
            (t / "app.json").write_text(json.dumps({"lifecycle": lc}))
            (t / "routes.json").write_text(json.dumps(
                {"resources": [{"url": f"{app}.apps.example"}] if routes is None else routes}))
            (t / "droplet.json").write_text(json.dumps(
                {"buildpacks": [{"name": droplet_bp or classic_bp or f"docker://{ref}", "version": "1.2.44"}]}))
            stubs = {
                "cf": f"""#!/bin/sh
echo "cf $*" >> "{t}/log"
case "$1" in
  push) exit {push_rc} ;;
  app) echo G1 ;;
  curl) case "$2" in */routes) cat "{t}/routes.json" ;; */droplets/current) cat "{t}/droplet.json" ;;
          *) cat "{t}/app.json" ;; esac ;;
esac
exit 0
""",
                "yq": "#!/bin/sh\necho cflinuxfs5\n",
                # nur die erwartete Adresse antwortet
                "curl": f"#!/bin/sh\nfor a; do u=$a; done\n[ \"$u\" = http://{app}.apps.example/ ] || "
                        f"{{ printf '\\n404'; exit 0; }}\nprintf '%s\\n200' '{body}'\n",
                "sleep": "#!/bin/sh\nexit 0\n",
            }
            for name, text in stubs.items():
                (t / name).write_text(text)
                (t / name).chmod(0o755)
            r = subprocess.run(["bash", str(SCRIPT)], capture_output=True, text=True,
                               env={"PATH": f"{t}:/usr/bin:/bin", "HOME": d, "CNB_SAMPLES": apps,
                                    "SAMPLES_DIR": str(t / "samples")})
            log = (t / "log").read_text() if (t / "log").exists() else ""
            return r, log, (t / "ausgefuehrt").exists(), ref

    def test_green_and_push_arguments(self):
        r, log, executed, ref = self.run_script()
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertIn("go-hello: cnb, cflinuxfs5", r.stdout)
        self.assertIn(f"push go-hello", log)
        self.assertIn(f"--lifecycle cnb -b docker://{ref} -s cflinuxfs5", log)
        self.assertIn("create-space basis-samples -o system", log)
        self.assertFalse(executed, "smoke.env darf nicht ausgefuehrt werden")
        self.assertEqual(log.strip().splitlines()[-1], "cf target -o system -s spike")   # zurueck zum alten Space

    def test_classic_app_green_with_buildpack_lifecycle(self):
        r, log, _, _ = self.run_script(apps="static-hello", classic_bp="nginx_buildpack")
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertIn("static-hello: buildpack, cflinuxfs5, nginx_buildpack 1.2.44", r.stdout)
        self.assertIn("push static-hello", log)
        self.assertIn("--lifecycle buildpack -b nginx_buildpack -s cflinuxfs5", log)

    def test_classic_app_with_cnb_lifecycle_fails(self):
        r, _, _, _ = self.run_script(apps="static-hello", classic_bp="nginx_buildpack",
                                     lifecycle={"type": "cnb", "data": {"stack": "cflinuxfs5",
                                                                        "buildpacks": ["nginx_buildpack"]}})
        self.assertEqual(r.returncode, 1)
        self.assertIn("erwartet 'buildpack cflinuxfs5 nginx_buildpack nginx_buildpack'", r.stdout)

    def test_wrong_body_fails(self):
        r, _, _, _ = self.run_script(body="etwas anderes")
        self.assertEqual(r.returncode, 1)
        self.assertIn("Antwort von http://go-hello.apps.example/", r.stdout)

    def test_wrong_lifecycle_fails(self):
        r, _, _, _ = self.run_script(lifecycle={"type": "buildpack", "data": {"stack": "cflinuxfs4", "buildpacks": []}})
        self.assertEqual(r.returncode, 1)
        self.assertIn("Lifecycle/Stack/Buildpack", r.stdout)

    def test_droplet_built_with_other_buildpack_fails(self):
        r, _, _, _ = self.run_script(droplet_bp="docker://docker.io/paketobuildpacks/go:1.0.0")
        self.assertEqual(r.returncode, 1)
        self.assertIn("(App, Droplet)", r.stdout)

    def test_no_route_and_unknown_app(self):
        r, _, _, _ = self.run_script(routes=[])
        self.assertEqual(r.returncode, 1)
        self.assertIn("go-hello: keine Route", r.stdout)
        r, log, _, _ = self.run_script(apps="elixir-hello")
        self.assertEqual(r.returncode, 1)
        self.assertIn("elixir-hello: unbekannte App", r.stdout)
        self.assertNotIn("push", log)

    def test_timeout_is_named(self):
        r, _, _, _ = self.run_script(push_rc=124)
        self.assertEqual(r.returncode, 1)
        self.assertIn("Timeout nach 1200 s", r.stdout)

    def test_push_failure_and_missing_smoke(self):
        r, _, _, _ = self.run_script(push_rc=1)
        self.assertEqual(r.returncode, 1)
        self.assertIn("go-hello: cf push", r.stdout)
        r, log, _, _ = self.run_script(smoke=False)
        self.assertEqual(r.returncode, 1)
        self.assertIn("EXPECT_BODY fehlt", r.stdout)
        self.assertNotIn("push", log)


if __name__ == "__main__":
    unittest.main()
