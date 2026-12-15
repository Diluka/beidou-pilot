"""Exercise the launcher's optional attachment without a Docker daemon or real credentials."""

import hashlib
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
SCRIPT = r'''
set -euo pipefail
umask 077
main_root=$PWD
workbench=$PWD/private/workbenches/dev/A
environment=dev network=game id=gui character_id=7 run_id=$1
source "$REPO/workbenches/coop-network"
docker() {
    printf '%s\n' "$*" >> calls
    case "$1 $2" in
        'network inspect') [ -f network ] && printf '%s\n' "$INSPECT" ;;
        'network create') touch network ;;
        'network connect') [ "$run_id" != offline ] ;;
        'inspect gui') echo '[{"NetworkSettings":{"Networks":{"game":{"IPAddress":"172.20.0.2"},"fixture-dev":{"IPAddress":"10.251.240.128"}}}}]' ;;
        *) return 100 ;;
    esac
}
coop_revoke
if [ "$run_id" != close ] && coop_prepare; then coop_connect || coop_revoke; fi
'''


class CoopNetworkTest(unittest.TestCase):
    def test_cold_start_rebuild_and_close(self):
        with tempfile.TemporaryDirectory(dir=ROOT) as directory:
            base = Path(directory)
            binding = base / 'private/coop-bindings/dev/A'
            registration = binding / 'registration.json'
            credential = binding / 'client/client.json'
            network = {'Driver': 'bridge', 'Internal': True, 'Labels': {'com.docker.compose.network': 'coop-dev'},
                       'IPAM': {'Config': [{'Subnet': '10.251.240.0/24', 'IPRange': '10.251.240.128/25'}]}}

            def launch(run):
                return subprocess.run(
                    ['bash', '-c', SCRIPT, 'launch', run], cwd=base, capture_output=True, text=True, check=True,
                    env={'PATH': os.environ['PATH'], 'REPO': str(ROOT), 'BEIDOU_COOP_PREFIX': 'fixture',
                         'INSPECT': json.dumps([network])},
                )

            first = launch('first')
            auth = json.loads(credential.read_text())
            self.assertEqual(auth['url'], 'http://10.251.240.2:3000')
            self.assertEqual(credential.stat().st_mode & 0o777, 0o600)
            self.assertEqual(json.loads(registration.read_text())['tokenHash'], hashlib.sha256(auth['token'].encode()).hexdigest())
            calls = (base / 'calls').read_text()
            self.assertIn('network create --internal --subnet 10.251.240.0/24 --ip-range 10.251.240.128/25', calls)
            self.assertIn('network connect --gw-priority -1 --driver-opt com.docker.network.endpoint.ifname=coop0 fixture-dev gui', calls)
            self.assertNotIn(auth['token'], first.stdout + first.stderr + calls + registration.read_text())
            launch('second')
            self.assertNotEqual(json.loads(credential.read_text())['token'], auth['token'])
            self.assertEqual(json.loads(registration.read_text())['runId'], 'second')
            for run in ('close', 'offline', 'wrong_zone'):
                if run == 'wrong_zone':
                    network['Labels']['com.docker.compose.network'] = 'coop-live'
                launch(run)
                self.assertFalse(credential.exists())
                self.assertFalse(registration.exists())

    def test_firewall_only_allows_the_private_interface_and_one_endpoint(self):
        result = subprocess.run(['bash', '-c', 'iptables() { echo "$*"; }; source docker/gui/network/coop.sh'],
                                cwd=ROOT, text=True, capture_output=True, check=True,
                                env={'BEIDOU_COOP_GATEWAY': '10.251.240.2'})
        self.assertEqual(result.stdout.strip(), '-A OUTPUT -o coop0 -p tcp -d 10.251.240.2 --dport 3000 -j ACCEPT')
