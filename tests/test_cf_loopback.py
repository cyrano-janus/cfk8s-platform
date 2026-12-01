import os
import json
import pathlib
import re
import shutil
import subprocess
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[1]


class CfLoopbackSafety(unittest.TestCase):
    def test_upstream_pin_matches_validated_release_commit(self):
        pins = (ROOT / 'versions.env').read_text()
        self.assertRegex(pins, r'(?m)^CF_KIND_COMMIT=b42a88a35756595bd4108d2b525ded5b014a9515$')

    def test_cf_up_refuses_existing_cluster_before_any_write(self):
        with tempfile.TemporaryDirectory() as d:
            tmp = pathlib.Path(d)
            log = tmp / 'commands'
            for cmd in ('kind', 'docker', 'git', 'kubectl', 'helmfile', 'curl', 'sudo'):
                stub = tmp / cmd
                stub.write_text(
                    '#!/bin/sh\n'
                    f'printf "%s\\n" "{cmd} $*" >> "$TEST_LOG"\n'
                    f'if [ "{cmd} $*" = "kind get clusters" ]; then '
                    'printf "other\\ncfk8s\\n"; exit 0; fi\n'
                    'exit 96\n'
                )
                stub.chmod(0o700)
            env = dict(os.environ, PATH=f'{tmp}:{os.environ["PATH"]}', TEST_LOG=str(log))
            args = ['make', '--no-print-directory', 'cf-up', f'CF_DIR={tmp / "empty-upstream"}',
                    f'CF_STATE_DIR={tmp / "state"}']
            run = subprocess.run(args, cwd=ROOT, env=env, capture_output=True, text=True, timeout=15)
            self.assertNotEqual(run.returncode, 0)
            self.assertRegex(run.stdout + run.stderr, re.compile(r'cfk8s.*(existiert|already exists)', re.I))
            self.assertEqual(log.read_text().splitlines(), ['kind get clusters'])
            self.assertFalse((tmp / 'state').exists())

    def test_down_requires_an_interactive_terminal(self):
        with tempfile.TemporaryDirectory() as d:
            tmp = pathlib.Path(d)
            marker = tmp / 'kind-was-called'
            kind = tmp / 'kind'
            kind.write_text('#!/bin/sh\ntouch "$TEST_MARKER"\nexit 96\n')
            kind.chmod(0o700)
            env = dict(os.environ, PATH=f'{tmp}:{os.environ["PATH"]}', TEST_MARKER=str(marker))
            run = subprocess.run(['make', '--no-print-directory', 'down'], cwd=ROOT, stdin=subprocess.DEVNULL,
                                 env=env, capture_output=True, text=True, timeout=10)
            self.assertNotEqual(run.returncode, 0)
            self.assertIn('interaktive Bestätigung', run.stderr)
            self.assertFalse(marker.exists())
            run = subprocess.run(['make', '-i', '--no-print-directory', 'down'], cwd=ROOT, stdin=subprocess.DEVNULL,
                                 env=env, capture_output=True, text=True, timeout=10)
            self.assertIn('interaktive Bestätigung', run.stderr)
            self.assertFalse(marker.exists())

    @unittest.skipUnless(shutil.which('yq') and shutil.which('jq'), 'requires yq and jq')
    def test_kind_and_service_share_ports_without_inheriting_external_mappings(self):
        script = ['bash', str(ROOT / 'ops/cf-render.sh')]
        with tempfile.TemporaryDirectory() as d:
            path = pathlib.Path(d) / 'upstream.json'
            path.write_text(json.dumps({
                'kind': 'Cluster', 'apiVersion': 'kind.x-k8s.io/v1alpha4',
                'networking': {'apiServerAddress': '0.0.0.0', 'apiServerPort': 6443, 'kubeProxyMode': 'none'},
                'nodes': [{'role': role, 'extraPortMappings': [{'containerPort': 8888, 'hostPort': 8888}]}
                          for role in ('control-plane', 'worker', 'worker')],
            }))
            def rendered(*args):
                raw = subprocess.check_output(script + list(args), text=True, timeout=8)
                return json.loads(subprocess.check_output(['yq', '-o=json', '.'], input=raw, text=True, timeout=8))

            kind = rendered('kind', str(path))
            service = rendered('service')
            self.assertEqual(kind['networking']['apiServerAddress'], '127.0.0.1')
            self.assertNotIn('kubeProxyMode', kind['networking'])
            self.assertNotIn('apiServerPort', kind['networking'])
            ports = [p for node in kind['nodes'] for p in node.get('extraPortMappings', [])]
            self.assertEqual(len(ports), 23)
            self.assertEqual({p['listenAddress'] for p in ports}, {'127.0.0.1'})
            self.assertEqual([(p['hostPort'], p['containerPort']) for p in ports],
                             [(p['port'], p['nodePort']) for p in service['spec']['ports']])


if __name__ == '__main__':
    unittest.main()
