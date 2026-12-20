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
    """app -> Variable aus bp_var(), und die Standard-Auswahl."""
    src = SCRIPT.read_text()
    pairs = dict(re.findall(r"^\s+([a-z-]+-hello)\)\s+echo (CNB_[A-Z_]+) ;;", src, re.M))
    auswahl = re.search(r'AUSWAHL="\$\{CNB_SAMPLES:-([^}]*)\}"', src).group(1).split()
    return pairs, auswahl


class PinsTest(unittest.TestCase):
    def test_every_default_app_has_a_pinned_allowed_buildpack(self):
        pairs, auswahl = table()
        env = versions()
        rules = bc.load_rules()
        self.assertEqual(sorted(auswahl), sorted(pairs))
        for app in auswahl:
            ref = env.get(pairs[app])
            self.assertTrue(ref, f"{pairs[app]} fehlt in versions.env")
            norm = bc.normalize(ref)
            self.assertTrue(bc.allowed(norm, rules["r5_praefixe"]), ref)
            self.assertRegex(ref, r":[0-9][^@/]*@sha256:[0-9a-f]{64}$", "Tag und Digest")
            self.assertTrue(bc.pinned(norm))

    def test_unsupported_samples_stay_out(self):
        _, auswahl = table()
        for app in ("static-hello", "ruby-hello", "php-hello", "dotnet-hello"):
            self.assertNotIn(app, auswahl)

    def test_make_target(self):
        mk = (ROOT / "Makefile").read_text()
        self.assertIn("cnb-samples: cf-tools\n\t@bash ops/cnb-samples.sh", mk)
        self.assertEqual(subprocess.run(["bash", "-n", str(SCRIPT)]).returncode, 0)


class FlowTest(unittest.TestCase):
    """Ablauf mit Attrappen: cf (Zustand in Dateien), yq, curl."""

    def run_script(self, *, body="paketo-buildpacks/go", lifecycle=None, push_rc=0, smoke=True):
        with tempfile.TemporaryDirectory() as d:
            t = pathlib.Path(d)
            samples = t / "samples" / "go-hello"
            samples.mkdir(parents=True)
            (samples / "manifest.yml").write_text("applications:\n- name: go-hello\n")
            if smoke:
                (samples / "smoke.env").write_text('APP="go-hello"\nEXPECT_BODY="paketo-buildpacks/go"\n'
                                                   '$(touch ' + str(t / "ausgefuehrt") + ')\n')
            env = versions()
            ref = env["CNB_GO_BUILDPACK"]
            lc = lifecycle or {"type": "cnb", "data": {"stack": "cflinuxfs5", "buildpacks": [f"docker://{ref}"]}}
            (t / "app.json").write_text(json.dumps({"lifecycle": lc}))
            (t / "routes.json").write_text(json.dumps({"resources": [{"url": "go-hello.apps.example"}]}))
            stubs = {
                "cf": f"""#!/bin/sh
echo "cf $*" >> "{t}/log"
case "$1" in
  push) exit {push_rc} ;;
  app) echo G1 ;;
  curl) case "$2" in */routes) cat "{t}/routes.json" ;; *) cat "{t}/app.json" ;; esac ;;
esac
exit 0
""",
                "yq": "#!/bin/sh\necho cflinuxfs5\n",
                "curl": f"#!/bin/sh\nprintf '%s\\n200' '{body}'\n",
            }
            for name, text in stubs.items():
                (t / name).write_text(text)
                (t / name).chmod(0o755)
            r = subprocess.run(["bash", str(SCRIPT)], capture_output=True, text=True,
                               env={"PATH": f"{t}:/usr/bin:/bin", "HOME": d, "CNB_SAMPLES": "go-hello",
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

    def test_wrong_body_fails(self):
        r, _, _, _ = self.run_script(body="etwas anderes")
        self.assertEqual(r.returncode, 1)
        self.assertIn("Antwort von http://go-hello.apps.example/", r.stdout)

    def test_wrong_lifecycle_fails(self):
        r, _, _, _ = self.run_script(lifecycle={"type": "buildpack", "data": {"stack": "cflinuxfs4", "buildpacks": []}})
        self.assertEqual(r.returncode, 1)
        self.assertIn("Lifecycle/Stack/Buildpack", r.stdout)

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
