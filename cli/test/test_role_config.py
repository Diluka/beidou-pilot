"""Cross-process contracts for role identity and deny-by-default module access."""

import contextlib
import io
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

from beidou_pilot import workbench_config as wc
from beidou_pilot.bot_management import require_management
from beidou_pilot.errors import ClientError
from beidou_pilot.management_sync import ManagementSync, project


class RoleConfigTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.role = Path(temp.name)
        self.file = self.role / "config.yml"
        self.bot = self.role / "bot"
        self.state = self.bot / "management.state"
        self.account = {"username": "007", "password": "secret: #Example", "character_id": 123}

    def invoke(self, command, *args, data=None, expected=0):
        result = subprocess.run(
            [sys.executable, "-B", wc.__file__, command, self.role, *args],
            input=json.dumps(data),
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertEqual(result.returncode, expected, result.stderr)
        self.assertNotIn(self.account["password"], result.stderr)
        if command != "snapshot":
            self.assertNotIn(self.account["password"], result.stdout)
        return json.loads(result.stdout) if result.stdout else None

    def test_create_round_trip_and_save_without_leaking_identity(self):
        created = self.invoke("create", data=self.account)
        self.assertEqual(self.file.stat().st_mode & 0o777, 0o600)
        self.assertEqual(created["enabled"], [])
        self.assertNotIn("username", created)
        self.invoke("create", data={"username": "replacement"}, expected=2)
        settings = {"enabled": ["party", "advance"], "targetJob": 112, "revision": created["revision"]}
        saved = self.invoke("save", data=settings)
        self.assertEqual(saved["enabled"], ["advance", "party"])
        self.assertEqual(saved, self.invoke("show"))
        self.assertEqual(self.invoke("snapshot"), self.account)
        self.assertEqual(self.invoke("bindings", self.role / "missing"), [123, None])
        previous = self.file.read_bytes()
        self.invoke("save", data={"enabled": ["sp"], "targetJob": None, "revision": saved["revision"]}, expected=2)
        self.invoke("save", data=settings, expected=2)
        self.assertEqual(self.file.read_bytes(), previous)
        settings["revision"] = saved["revision"]
        self.assertNotEqual(self.invoke("save", data=settings)["revision"], saved["revision"])
        self.assertEqual(list(self.role.iterdir()), [self.file])

    def test_first_character_writes_only_cid_and_refuses_other_binding(self):
        self.file.write_text('account: {username: "007"}\nbot:\n  management:\n    - hunt\n')
        self.file.chmod(0o600)
        snapshot = self.role / "snapshot"
        snapshot.write_text(json.dumps(self.invoke("snapshot")))
        snapshot.chmod(0o600)
        self.invoke("matches", snapshot)
        self.invoke("bind", snapshot, "123")
        self.invoke("bind", snapshot, "123")
        self.invoke("bind", snapshot, "456", expected=2)
        self.invoke("matches", snapshot, expected=2)
        config = wc.load(self.role)
        self.assertEqual(config.account.character_id, 123)
        self.assertIsNone(config.account.password)
        self.assertEqual(config.management, ("hunt",))

    def test_invalid_unknown_and_duplicate_fields_are_not_ignored(self):
        for fields in (
            "extra: true",
            "account: {}",
            "bot: {extra: true}",
            "bot: {management: [hunt, hunt]}",
            "bot: {management: [unknown]}",
            "bot: {management: [advance]}",
            "bot: {target_job: true}",
            "bot: {management: [], management: [cash]}",
            "bot: {management: hunt}",
            "bot: {target_job: 0160}",
        ):
            with self.subTest(fields=fields), self.assertRaises(ValueError):
                self.file.write_text("account: {username: test}\n" + fields)
                self.file.chmod(0o600)
                wc.load(self.role)
        self.file.write_text("account: {username: test, character_id: 0123}")
        self.invoke("snapshot", expected=2)
        self.file.write_text('account: {username: test, password: "secret: #Example"')
        self.invoke("show", expected=2)

    def test_private_regular_file_only(self):
        self.file.write_text("account: {username: test}")
        self.file.chmod(0o644)
        with self.assertRaises(ValueError):
            wc.load(self.role)
        source = self.file.rename(self.role / "other")
        source.chmod(0o600)
        self.file.symlink_to(source)
        with self.assertRaises(ValueError):
            wc.load(self.role)

    def test_client_service_refreshes_only_after_a_change(self):
        initial = self.invoke("create", data=self.account)
        run = self.role / "runtime"
        run.mkdir()
        (run / "account.json").write_text(json.dumps(self.account))
        with patch.dict(os.environ, BEIDOU_BOT_ROOT=str(self.bot)):
            sync = ManagementSync(run)
        with patch("beidou_pilot.management_sync.project", wraps=project) as publish:
            sync.refresh()
            sync.refresh()
            self.assertEqual(publish.call_count, 1)
            self.invoke("save", data={"enabled": ["party"], "targetJob": None, "revision": initial["revision"]})
            sync.refresh()
            require_management(self.bot, "party")
            self.file.chmod(0o644)
            with contextlib.redirect_stderr(io.StringIO()):
                sync.refresh()
            with self.assertRaises(ClientError):
                require_management(self.bot, "party")
            self.file.chmod(0o600)
            sync.refresh()
            require_management(self.bot, "party")
            self.assertEqual(publish.call_count, 4)

    def test_authorization_projection_follows_saved_settings_and_revokes_on_error(self):
        created = self.invoke("create", data=self.account)
        project(self.role, self.account)
        with self.assertRaises(ClientError):
            require_management(self.bot, "party")
        saved = self.invoke(
            "save", data={"enabled": ["party", "sp"], "targetJob": 112, "revision": created["revision"]}
        )
        project(self.role, self.account)
        require_management(self.bot, "party", "sp")
        lines = self.state.read_text().splitlines()
        self.assertEqual(
            lines,
            [
                "manage_sp=1",
                "manage_party=1",
                "target_job=112",
                "management_generation=" + saved["revision"].split(":")[-1],
            ],
        )
        with contextlib.redirect_stderr(io.StringIO()):
            project(self.role, {**self.account, "character_id": 456})
            self.assertEqual(self.state.read_text(), "")
            project(self.role, self.account)
            self.file.write_text("account: [")
            project(self.role, self.account)
            self.assertEqual(self.state.read_text(), "")
            self.file.unlink()
            project(self.role, self.account)
            self.assertEqual(self.state.read_text(), "")
