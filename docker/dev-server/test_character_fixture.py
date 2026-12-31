import importlib.machinery
import importlib.util
import json
import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

PATH = Path(__file__).with_name("character-fixture")
loader = importlib.machinery.SourceFileLoader("character_fixture", str(PATH))
spec = importlib.util.spec_from_loader(loader.name, loader)
fixture = importlib.util.module_from_spec(spec)
loader.exec_module(fixture)


class CharacterFixtureTests(unittest.TestCase):
    base = ["dev/speed-test", "--character", "PreciseName", "--expect-job", "400"]

    def test_reject_invalid_arguments(self):
        for args in (["live/speed-test", *self.base[1:], "--job", "410"],
                     ["dev/../speed-test", *self.base[1:], "--job", "410"],
                     [*self.base, "--skill", "-1:1"],
                     [*self.base, "--skill", "4101003:1", "--skill", "4101003:2"],
                     [*self.base, "--level", "256"]):
            with self.subTest(args=args), patch("sys.stderr"), self.assertRaises(SystemExit) as exit_:
                fixture.parse_args(args)
            self.assertEqual(exit_.exception.code, 2)

    def test_preview_checks_identity_without_writes(self):
        args = fixture.parse_args([*self.base, "--job", "410", "--skill", "4101003:1"])
        sql = fixture.query(args, 123, 0, "acct123")
        self.assertTrue(sql.startswith("START TRANSACTION READ ONLY;"))
        self.assertIn("c.id=123 AND c.world=0", sql)
        self.assertIn("BINARY c.name=X'507265636973654e616d65'", sql)
        self.assertIn("BINARY a.name=X'61636374313233'", sql)
        self.assertIn("a.loggedin=0 AND c.job=400", sql)
        self.assertNotIn("UPDATE", sql)
        self.assertNotIn("INSERT", sql)

    def test_apply_guards_all_writes_and_preserves_unselected_book(self):
        args = fixture.parse_args([*self.base, "--job", "410", "--level", "35", "--skill", "4101003:1", "--apply"])
        sql = fixture.query(args, 123, 0, "acct123")
        self.assertIn("SET @fixture_cid := NULL", sql)
        self.assertIn("a.loggedin=0 AND c.job=400 FOR UPDATE;", sql)
        self.assertIn("UPDATE characters SET exp=IF(level=35,exp,0), `level`=35, `job`=410 WHERE id=@fixture_cid", sql)
        self.assertIn("SELECT 4101003,@fixture_cid,1,0,-1 WHERE @fixture_cid IS NOT NULL", sql)
        self.assertIn("'skill_after'", sql)
        self.assertNotIn("`sp`", sql)
        self.assertTrue(sql.endswith("COMMIT;\n"))

    def run_command(self, *, running=False, ports=None, rows="before\t123\n"):
        with tempfile.TemporaryDirectory() as directory:
            private = Path(directory) / "private/workbenches/dev/speed-test"
            private.mkdir(parents=True)
            account = private / "config.yml"
            account.write_text('account: {username: acct123, password: secret, character_id: 123}\n', encoding="utf-8")
            account.chmod(0o600)
            calls = []

            def command(cmd, **kwargs):
                calls.append((cmd, kwargs))
                def result(obj):
                    return type("Process", (), {"stdout": obj})()
                if cmd[0] == "git":
                    return result(f"worktree {directory}\nHEAD main\n")
                if str(cmd[0]).endswith("/workbenches/workbench"):
                    return result(json.dumps({"ok": True, "data": {"running": running}}))
                if cmd[:2] == ("docker", "ps"):
                    return result("onecontainer\n")
                if cmd[:2] == ("docker", "inspect"):
                    return result(json.dumps({"Config": {"Labels": fixture.LABELS},
                                              "HostConfig": {"PortBindings": ports, "NetworkMode": "local_default"}}))
                if cmd[:2] == ("docker", "exec"):
                    return result(rows)
                raise AssertionError(cmd)

            args = [str(PATH), *self.base, "--job", "410", "--apply"]
            with patch("sys.argv", args), patch("sys.stdout"), patch("sys.stderr"), \
                    patch.dict(os.environ, {"DOCKER_HOST": "tcp://remote:2375", "DOCKER_CONTEXT": "remote"}), \
                    patch.object(fixture.subprocess, "run", side_effect=command):
                result = fixture.main()
            return result, calls

    def test_apply_refuses_running_role_and_published_database(self):
        for conditions in ({"running": True}, {"ports": {"3306/tcp": []}}):
            with self.subTest(conditions=conditions):
                status, calls = self.run_command(**conditions)
                self.assertEqual(status, 1)
                self.assertFalse(any(cmd[:2] == ("docker", "exec") for cmd, _ in calls))

    def test_apply_uses_local_socket_and_rejects_missing_identity_rows(self):
        status, calls = self.run_command(rows="")
        self.assertEqual(status, 1)
        cmd, options = calls[-1]
        self.assertEqual(cmd[:5], ("docker", "exec", "-i", "onecontainer", "sh"))
        self.assertIn("--protocol=socket", cmd[-1])
        self.assertNotIn("secret", options["input"])
        self.assertEqual(options["env"]["DOCKER_HOST"], fixture.LOCAL_HOST)
        self.assertNotIn("DOCKER_CONTEXT", options["env"])


if __name__ == "__main__":
    unittest.main()
