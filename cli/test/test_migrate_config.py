"""只在临时仓库迁移合成角色，Docker 替身不查询实际容器。"""

import fcntl
import json
import os
from pathlib import Path
import shutil
import stat
import subprocess
import sys
import tempfile
import unittest

from beidou_pilot.workbench_config import load


class MigrateConfig(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.repo = Path(temp.name).resolve()
        self.root = self.repo / "private/workbenches"
        self.role = self.create_role("dev/one")
        self.bot = self.role / "bot"
        self.bot.mkdir()
        self.settings = self.bot / "config.conf"
        self.supply = self.bot / "supply_host.json"
        self.guard = self.bot / "trade-guard.state"
        source = Path(__file__).resolve().parents[2]
        self.script = self.repo / "workbenches/migrate-config"
        for name in ("workbenches/migrate-config", "cli/beidou_pilot/workbench_config.py"):
            (self.repo / name).parent.mkdir(parents=True)
            shutil.copy(source / name, self.repo / name)
        self.env = {k: v for k, v in os.environ.items() if not k.startswith("GIT_")}
        self.env["PATH"] = f"{self.repo}:{os.environ['PATH']}"
        subprocess.run(["git", "init", "-q", self.repo], check=True, env=self.env)
        docker = self.repo / "docker"
        docker.write_text("""#!/bin/sh
[ "$1 $2 $3" = "ps -aq --filter" ] || exit 91
printf '%s\\n' "$4" >> docker.calls
[ "$4" != "label=beidou.workbench=$PWD/private/workbenches/$ONLINE" ] || echo client
if [ "$UNAVAILABLE" = 1 ]; then echo secret-name >&2; exit 2; fi
""")
        docker.chmod(0o700)

    def create_role(self, scope):
        path = self.root / scope
        path.mkdir(parents=True)
        account = path / "account.json"
        account.write_text(
            '{"username":"secret-name","password":"secret-pass","character_id":42,"world":0,"channel":0}'
        )
        account.chmod(0o600)
        return path

    def install(self):
        for name in ("done", "rejected"):
            (self.bot / "queue" / name).mkdir(parents=True)

    def command(self, *args, code=0):
        result = subprocess.run(
            [sys.executable, "-B", self.script, *args],
            cwd=self.repo,
            env=self.env,
            capture_output=True,
            text=True,
            timeout=10,
        )
        output = result.stdout + result.stderr
        for secret in ("secret-name", "secret-pass"):
            self.assertNotIn(secret, output)
        self.assertEqual(result.returncode, code, output)
        return output

    def test_preview_backup_restore_and_rerun(self):
        self.install()
        (self.role / "workbench.json").write_bytes(b"{broken:secret-pass}")
        self.settings.write_bytes(
            b"target_job=112\r\nresident_condition_enabled=0\r\nmanage_revive=1\n"
            b"manage_cash=1\nmanage_cash=0\nmanage_chat=invalid\nresident_equipment_enabled=0\n"
            b"coordination=off\nidle_refuge_delay=0.0\nfollow_distance=18\n"
        )
        self.supply.write_text('{"equipment_enabled":false,"cleanup":{"max_count":12}}')
        snapshot = self.role / "runtime/default/old/account.json"
        snapshot.parent.mkdir(parents=True)
        snapshot.write_text("unrelated")
        names = ["account.json", "workbench.json", "bot/config.conf", "bot/supply_host.json"]
        before = {name: (self.role / name).read_bytes() for name in names}
        paths = set(self.root.rglob("*"))
        output = self.command("dev/one")
        self.assertIn("mode=dry-run", output)
        self.assertIn("退役", output)
        self.assertIn("manage_chat", output)
        self.assertEqual(set(self.root.rglob("*")), paths)
        self.assertFalse((self.repo / "docker.calls").exists())
        applied = self.command("dev/one", "--apply")
        self.assertIn("恢复", applied)
        self.assertEqual((self.repo / "docker.calls").read_text().strip(), f"label=beidou.workbench={self.role}")
        [batch] = (self.root / ".backups").iterdir()
        self.assertEqual(stat.S_IMODE(batch.stat().st_mode), 0o700)
        for name in names:
            copy = batch / "dev/one" / name
            self.assertEqual(copy.read_bytes(), before[name])
            self.assertEqual(stat.S_IMODE(copy.stat().st_mode), 0o600)
            self.assertFalse((self.role / name).exists())
        self.assertEqual(snapshot.read_text(), "unrelated")
        config = load(self.role)
        self.assertEqual(config.account.fields(), dict(username="secret-name", password="secret-pass", character_id=42))
        self.assertEqual(config.target_job, 112)
        self.assertEqual(
            config.management,
            (
                "hunt",
                "restock",
                "sell_items",
                "ap",
                "sp",
                "advance",
                "revive",
                "return_trip",
                "pet",
                "pet_buy",
                "rewards",
                "travel",
                "paid_travel",
                "scroll",
                "party",
                "quest",
                "metrics",
                "map_heat",
                "manuals",
                "expand",
            ),
        )
        self.assertIn("已有 config.yml", self.command("dev/one", "--apply", code=2))
        self.assertIn("跳过", self.command("dev", "--apply"))
        self.assertEqual(list((self.root / ".backups").iterdir()), [batch])

    def test_missing_mailbox_means_empty_management_and_no_purchase(self):
        (self.bot / "queue/done").mkdir(parents=True)
        self.settings.write_text("manage_cash=1\nmanage_buy_equipment=1\ntarget_job=999\n")
        self.supply.write_text(
            '{"equipment_max_cost":200,"equipment_shops":[{"map_id":1,"npc_id":11,"items":[1322007]}]}'
        )
        output = self.command("--apply", "dev/one")
        self.assertIn("空授权", output)
        self.assertIn("未生效", output)
        [batch] = (self.root / ".backups").iterdir()
        recovery = (batch / "RESTORE.txt").read_text()
        self.assertIn("dev/one/bot/queue/rejected", recovery)
        self.assertNotIn("dev/one/bot/queue/done", recovery)
        self.assertNotIn("secret-pass", recovery)
        self.assertFalse(self.guard.exists())
        self.assertEqual(load(self.role).management, ())
        self.assertIsNone(load(self.role).target_job)

    def test_restrictive_trade_state_and_explicit_purchase_override(self):
        self.install()
        self.settings.write_text("manage_buy_equipment=1\nmanage_sp=0\nmanage_advance=0\n")
        self.supply.write_text(
            json.dumps(
                {
                    "cleanup": {"max_count": 3000, "max_proceeds": 500, "item_ids": [4000011, 4000011]},
                    "equipment_enabled": False,
                    "equipment_max_cost": 200,
                    "equipment_mesos_reserve": 100,
                    "equipment_shops": [{"map_id": 1, "npc_id": 11, "items": [1322007]}],
                }
            )
        )
        self.command("dev/one", "--apply")
        self.assertIn("buy_equipment", load(self.role).management)
        self.assertEqual(stat.S_IMODE(self.guard.stat().st_mode), 0o600)
        self.assertEqual(
            json.loads(self.guard.read_text()),
            {
                "version": 1,
                "sale_count": 2000,
                "sale_mesos": 500,
                "sale_ids": [4000011],
                "buy_mesos": 200,
                "keep_mesos": 100,
                "offers": [[1, 11, 1322007]],
            },
        )

    def test_explicit_old_defaults_remain_sale_limits(self):
        self.supply.write_text('{"cleanup":{"max_count":2000,"max_proceeds":100000}}')
        self.command("dev/one", "--apply")
        guard = json.loads(self.guard.read_text())
        self.assertEqual((guard["sale_count"], guard["sale_mesos"]), (2000, 100000))

    def test_disabled_purchase_drops_offers_but_keeps_sale_limits(self):
        self.install()
        self.settings.write_text("target_job=112\nmanage_buy_equipment=0\n")
        self.supply.write_text(
            '{"cleanup":{"max_count":2},"equipment_max_cost":100,"equipment_mesos_reserve":80,'
            '"equipment_shops":[{"map_id":1,"npc_id":11,"items":[1322007]}]}'
        )
        self.assertIn("不保留未生效", self.command("dev/one"))
        self.command("dev/one", "--apply")
        guard = json.loads(self.guard.read_text())
        self.assertEqual(guard["sale_count"], 2)
        self.assertEqual((guard["buy_mesos"], guard["keep_mesos"], guard["offers"]), (0, 0, []))
        self.assertNotIn("buy_equipment", load(self.role).management)

    def test_trade_invalid_does_not_remove_restrictions(self):
        for value in (
            '{"cleanup":{"item_ids":[0]}}',
            '{"cleanup":{"max_count":false}}',
            '{"equipment_enabled":true}',
            '{"equipment_max_cost":-1}',
            '{"secret-pass":1}',
            '{"cleanup":{},"cleanup":{}}',
            "secret-pass",
        ):
            with self.subTest(value=value):
                self.supply.write_text(value)
                self.assertIn("supply_host.json", self.command("dev/one", "--apply", code=2))
                self.assertEqual(self.supply.read_text(), value)
                self.assertFalse((self.role / "config.yml").exists())

    def test_batch_rejects_unrepresentable_targets_before_writing(self):
        self.install()
        peer = self.create_role("dev/two")
        other = self.root / "dev/unrelated"
        other.mkdir()
        (other / "workbench.json").write_text("unrelated")
        empty = self.root / "dev/empty"
        empty.mkdir()
        for value in ("", "target_job=999", "target_job=112\ntarget_job=112"):
            self.settings.write_text(value)
            output = self.command("dev", "--apply", code=2)
            self.assertIn("target_job", output)
            self.assertIn("manage_advance=0", output)
            self.assertIn("dev/two", output)
            self.assertFalse((peer / "config.yml").exists())
            self.assertFalse((self.root / ".backups").exists())
        self.settings.write_text("resident_sp_enabled=0\nmanage_advance=0\n")
        self.command("--apply", "dev")
        self.assertEqual(len(load(self.role).management), 28)
        self.assertEqual(load(peer).management, ())
        self.assertEqual(list(other.iterdir()), [other / "workbench.json"])
        self.assertEqual(list(empty.iterdir()), [])

    def test_live_requires_explicit_role_and_no_default_account_materialized(self):
        live = self.create_role("live/two")
        (live / "account.json").write_text('{"username":"secret-name"}')
        for scope in ("live", "live/..", "dev/../live/two", "dev/one/", "dev/one/bot"):
            self.command(scope, "--apply", code=2)
        self.command("dev", "--apply")
        self.assertTrue((live / "account.json").is_file())
        self.command("live/two", "--apply")
        self.assertEqual(load(live).account.fields(), {"username": "secret-name"})

    def test_refuse_link_and_destination_conflicts(self):
        peer = self.create_role("dev/two")
        self.settings.symlink_to(peer / "account.json")
        self.assertIn("链接", self.command("dev/one", "--apply", code=2))
        self.settings.unlink()
        for name in ("bot/trade-guard.state", "config.yml"):
            path = self.role / name
            path.write_text("keep")
            self.command("dev/one", "--apply", code=2)
            self.assertEqual(path.read_text(), "keep")
            path.unlink()
        self.assertTrue((self.role / "account.json").exists())

    def test_offline_and_locks_are_mandatory(self):
        for lock in (self.root / ".start.lock", self.role / "runtime/default/lifecycle.lock"):
            lock.parent.mkdir(parents=True, exist_ok=True)
            with lock.open("a") as file:
                fcntl.flock(file, fcntl.LOCK_EX)
                self.assertIn("启停", self.command("dev/one", "--apply", code=2))
        self.env["ONLINE"] = "dev/one"
        self.assertIn("close", self.command("dev/one", "--apply", code=2))
        self.env["UNAVAILABLE"] = "1"
        self.assertIn("Docker", self.command("dev/one", "--apply", code=2))
        self.assertFalse((self.root / ".backups").exists())
        self.assertTrue((self.role / "account.json").exists())

    def test_nondefault_channel_requires_visible_preview_not_manual_edit(self):
        account = self.role / "account.json"
        for channel in (1, 19):
            account.write_text(json.dumps({"username": "secret-name", "channel": channel}))
            output = self.command("dev/one")
            self.assertIn(f"第 {channel + 1} 频道", output)
            self.assertIn("默认第 1 频道", output)
            self.assertIn("--apply", output)
        self.assertIn("默认第 1 频道", self.command("--apply", "dev/one"))
        self.assertEqual(load(self.role).account.fields(), {"username": "secret-name"})

    def test_account_errors_and_nondefault_world_do_not_leak_credentials(self):
        account = self.role / "account.json"
        account.chmod(0o644)
        self.assertIn("0600", self.command("dev/one", code=2))
        account.chmod(0o600)
        for value in (
            '{"username":"secret-name","channel":20}',
            '{"username":"secret-name","channel":-1}',
            '{"username":"secret-name","channel":true}',
            '{"username":"secret-name","world":1}',
            '{"username":"secret-name","password":123}',
            '{"password":"secret-pass"',
            '{"username":false}',
        ):
            account.write_text(value)
            self.command("dev/one", "--apply", code=2)
            self.assertEqual(account.read_text(), value)
        self.assertFalse((self.role / "config.yml").exists())
