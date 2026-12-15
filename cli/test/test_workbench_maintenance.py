"""在临时 Git 仓库调用真实工作台和 botctl；只有 Docker 边界使用替身。"""

import fcntl
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

from .test_workbench_environments import SERVER_DOCKER


class MaintenanceTests(unittest.TestCase):
    def setUp(self):
        source = Path(__file__).resolve().parents[2]
        temp = source / "tmp/workbench-maintenance"
        temp.mkdir(parents=True, exist_ok=True)
        directory = tempfile.TemporaryDirectory(dir=temp)
        self.addCleanup(directory.cleanup)
        self.repo = Path(directory.name)
        self.env = {**os.environ, "PATH": f"{self.repo}:{os.environ['PATH']}"}
        for name in ("GIT_DIR", "GIT_COMMON_DIR", "GIT_WORK_TREE"):
            self.env.pop(name, None)
        subprocess.run(["git", "init", "-q"], cwd=self.repo, env=self.env, check=True)
        for path in ("tools/botctl", "workbenches/workbench", "workbenches/coop-network"):
            (self.repo / path).parent.mkdir(exist_ok=True)
            shutil.copy(source / path, self.repo / path)
        self.docker = self.repo / "docker"
        self.docker.write_text(f"#!{sys.executable}\n" + SERVER_DOCKER)
        self.docker.chmod(0o700)
        self.state = self.repo / "state.json"
        self.env["BUILD_DOCKER_STATE"] = str(self.state)
        self.state.write_text(json.dumps({"calls": [], "containers": {}}))
        self.root = self.repo / "private/workbenches"
        self.role = self.root / "dev/hero"
        self.live = self.root / "live/hero"
        for role in (self.role, self.live):
            role.mkdir(parents=True)
            account = role / "account.json"
            account.write_text('{"username":"fixture","character_id":123,"password":"test-private"}')
            account.chmod(0o600)
        self.account = self.role / "account.json"
        self.settings = self.role / "workbench.json"
        self.lock = self.role / "runtime/default/lifecycle.lock"

    def call(self, command, name="dev/hero", *args, fail=False):
        result = subprocess.run(
            ["tools/botctl", command, name, *args],
            cwd=self.repo,
            env=self.env,
            capture_output=True,
            text=True,
            timeout=20,
        )
        self.assertNotIn("test-private", result.stdout + result.stderr)
        self.assertNotIn(str(self.repo), result.stdout + result.stderr)
        if fail:
            self.assertNotEqual(result.returncode, 0)
            self.assertEqual(result.stdout, "")
            self.assertTrue(result.stderr.strip())
            return result.stderr
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stderr, "")
        return json.loads(result.stdout)

    def test_archive_whole_role_and_recreate_same_name(self):
        (self.role / "scripts").mkdir()
        (self.role / "scripts/main.lua").write_text("return true")
        self.account.write_bytes(b"test-private: broken")
        result = self.call("archive")
        self.assertRegex(result["backup"], r"^\.trash/[^/]+/dev/hero$")
        self.assertTrue(result["changes"])
        archive = self.root / result["backup"]
        self.assertFalse(self.role.exists())
        self.assertEqual((archive / "account.json").read_bytes(), b"test-private: broken")
        self.assertEqual((archive / "scripts/main.lua").read_text(), "return true")
        self.assertEqual(json.loads((self.live / "account.json").read_text())["character_id"], 123)
        listed = subprocess.check_output(["workbenches/workbench", "list"], cwd=self.repo, env=self.env, text=True)
        self.assertEqual(listed.splitlines(), ["live/hero"])
        self.role.mkdir()
        self.account.write_text('{"username":"new"}')
        self.assertNotEqual(self.call("archive")["backup"], result["backup"])
        self.assertEqual((archive / "account.json").read_bytes(), b"test-private: broken")

    def test_repair_only_invalid_fields_preserving_identity_and_all_user_data(self):
        self.account.chmod(0o644)
        identity = self.account.read_bytes()
        self.settings.write_text('{"ref":"topic/test","timeout":45,"cache_dir":"relative","old":"test-private"}')
        old = self.settings.read_bytes()
        for path in ("server.json", "resources.json"):
            (self.role / path).write_text("test-private")
        bot = self.role / "bot"
        (bot / "queue/done").mkdir(parents=True)
        (bot / "queue/rejected").mkdir()
        (bot / "queue/done/receipt").write_text("keep")
        config = bot / "config.conf"
        raw = b"# keep\r\nresident_condition_enabled=0\r\nmanage_buffs=1\r\ncoordination=off\r\ntarget_job=112"
        config.write_bytes(raw)
        before = self.call("settings")
        result = self.call("repair")
        self.assertRegex(result["backup"], r"^\.backups/[^/]+/dev/hero$")
        backup = self.root / result["backup"]
        self.assertEqual((backup / "workbench.json").read_bytes(), old)
        self.assertEqual((backup / "bot/config.conf").read_bytes(), raw)
        self.assertFalse((backup / "account.json").exists())
        for path in ("server.json", "resources.json"):
            self.assertEqual((backup / path).read_text(), "test-private")
            self.assertFalse((self.role / path).exists())
        self.assertEqual(self.account.read_bytes(), identity)
        self.assertEqual(self.account.stat().st_mode & 0o777, 0o600)
        self.assertEqual(json.loads(self.settings.read_text()), {"ref": "topic/test", "timeout": 45})
        self.assertTrue((self.role / "scripts").is_dir())
        self.assertTrue((bot / "maps").is_dir())
        self.assertEqual((bot / "queue/done/receipt").read_text(), "keep")
        self.assertTrue(config.read_bytes().startswith(raw))
        self.assertIn("manage_potions=0", config.read_text())
        self.assertIn("manage_coordination=0", config.read_text())
        self.assertEqual(before, self.call("settings"))
        self.assertEqual(self.call("repair"), {"backup": None, "changes": []})

    def test_damage_is_backed_up_without_activating_bot(self):
        self.account.write_text('{"username":"login-only"}')
        (self.role / "bot").mkdir()
        config = self.role / "bot/config.conf"
        config.write_text("resident_ap_enabled=0\nidle_refuge_delay=test-private\n")
        self.settings.write_bytes(b"\xffbroken")
        result = self.call("repair")
        self.assertEqual((self.root / result["backup"] / "workbench.json").read_bytes(), b"\xffbroken")
        self.assertEqual(json.loads(self.settings.read_text()), {})
        self.assertIn("manage_ap=0", config.read_text())
        self.assertFalse((self.role / "bot/queue").exists())
        self.assertEqual(self.call("repair"), {"backup": None, "changes": []})

    def test_repair_never_reconstructs_credentials(self):
        self.settings.write_text("broken")
        for raw in ("test-private", "[]", '{"username":"test-private","character_id":false}', '{"username":""}'):
            self.account.write_text(raw)
            self.assertIn("账号", self.call("repair", fail=True))
            self.assertEqual(self.account.read_text(), raw)
            self.assertEqual(self.settings.read_text(), "broken")
            self.assertFalse((self.role / "scripts").exists())

    def test_reject_running_unknown_and_stale_containers(self):
        container = {
            "Id": "client",
            "Config": {
                "Labels": {
                    "beidou.workbench": str(self.role),
                    "beidou.client.instance": "default",
                    "beidou.task": "client-v17-maintained",
                }
            },
            "HostConfig": {"NetworkMode": "bridge", "Privileged": False, "PortBindings": {}},
        }
        for status in ("running", "restarting", "exited"):
            container["State"] = {"Running": status == "running", "Status": status}
            self.state.write_text(json.dumps({"calls": [], "containers": {"client": container}}))
            message = self.call("archive", fail=True)
            if status == "exited":
                self.assertIn("close", message)
            else:
                self.call("repair", fail=True)
        self.state.write_text(json.dumps({"calls": [], "containers": {"a": container, "b": container}}))
        for command in ("repair", "archive"):
            self.call(command, fail=True)
        self.docker.write_text("#!/bin/sh\necho test-private >&2\nexit 1\n")
        for command in ("repair", "archive"):
            self.call(command, fail=True)
        self.assertTrue(self.account.is_file())
        self.assertFalse((self.role / "scripts").exists())

    def test_maintenance_locks_before_query_and_excludes_settings_save(self):
        self.lock.parent.mkdir(parents=True)
        with self.lock.open("a") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            for command in ("archive", "repair"):
                self.assertIn("启停", self.call(command, fail=True))
            self.assertIn(
                "启停", self.call("settings", "dev/hero", "--save", '{"enabled":[],"targetJob":null}', fail=True)
            )
        self.assertEqual(json.loads(self.state.read_text())["calls"], [])
        self.assertFalse((self.role / "bot").exists())
        self.docker.write_text(f'#!/bin/sh\nflock -n "{self.lock}" true && exit 1\nexit 0\n')
        self.assertIsNone(self.call("repair")["backup"])

    def test_unknown_status_is_never_treated_as_an_absent_container(self):
        entry = self.repo / "workbenches/workbench"
        for payload in (
            {"ok": False, "error": {"message": "test-private"}},
            {"ok": True, "data": {"workbenches": []}},
            {"ok": True, "data": {"workbenches": [{"id": "dev/hero", "status": "stopped"}]}},
        ):
            entry.write_text(f"#!/bin/sh\necho '{json.dumps(payload)}'\n")
            self.assertIn("无法确认", self.call("archive", fail=True))
            self.assertTrue(self.account.exists())

    def test_lock_and_repair_backup_cannot_reach_external_directories(self):
        self.settings.write_text("broken")
        (self.root / ".backups").symlink_to(self.live)
        self.call("repair", fail=True)
        self.assertEqual(self.settings.read_text(), "broken")
        (self.live / "runtime").symlink_to(self.role)
        self.call("archive", "live/hero", fail=True)
        self.assertFalse((self.role / "default").exists())
        self.assertTrue((self.live / "account.json").is_file())

    def test_links_and_missing_roles_do_not_touch_other_partitions(self):
        (self.root / "dev/alias").symlink_to(self.live)
        for name in ("dev/alias", "dev/missing", "dev/../live/hero"):
            self.call("archive", name, fail=True)
        self.assertFalse((self.root / "dev/missing").exists())
        (self.root / ".trash").symlink_to(self.live)
        self.call("archive", fail=True)
        (self.role / "scripts").symlink_to(self.live)
        self.call("repair", fail=True)
        self.assertTrue(self.account.is_file())
        self.assertEqual(list(self.live.iterdir()), [self.live / "account.json"])
