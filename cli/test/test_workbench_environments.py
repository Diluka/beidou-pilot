"""通过公开入口检查角色分区、选服和开发服管理。Docker 仅使用临时仓库内的替身。"""

import hashlib
import json
import sys

from .test_workbench_build import WorkbenchFixture


SERVER_DOCKER = r"""
import json, os, re, sys
from pathlib import Path
p = Path(os.environ['BUILD_DOCKER_STATE'])
s = json.loads(p.read_text())
a = sys.argv[1:]
s['calls'].append(a)
p.write_text(json.dumps(s))
if a[0] == 'ps':
    filters = [a[i+1] for i, v in enumerate(a[:-1]) if v == '--filter']
    for name, item in s['containers'].items():
        labels = item['Config']['Labels']
        def matches(value):
            if value.startswith('name='):
                return re.search(value[5:], '/' + name) is not None
            if not value.startswith('label='):
                return False
            label = value[6:]
            if '=' not in label:
                return label in labels
            key, expected = label.split('=', 1)
            return labels.get(key) == expected
        if all(matches(value) for value in filters):
            print(name)
elif a[0] == 'inspect':
    print(json.dumps([s['containers'][key] for key in a[1:]]))
elif a[:2] == ['volume','ls']:
    key, pattern = a[a.index('--filter') + 1].split('=', 1)
    if key != 'name' or a[a.index('--format') + 1] != '{{.Name}}':
        sys.exit('unexpected volume listing: ' + repr(a))
    for name in s['volumes']:
        if re.search(pattern, name):
            print(name)
elif a[:2] == ['volume','inspect']:
    print(json.dumps([s['volumes'][a[2]]]))
elif a[0] in ('compose', 'exec'):
    pass
else:
    sys.exit('unexpected Docker operation: ' + repr(a))
"""


class WorkbenchEnvironmentContract(WorkbenchFixture):
    def setUp(self):
        super().setUp()
        self.live = self.private_root / "live/fixture"
        self.live.mkdir(parents=True)
        self.targets = {}
        self.state = {"calls": [], "containers": {}, "volumes": {}}
        for env, digit in (("live", "1"), ("dev", "2")):
            # 同名角色、不同项目、镜像和网络；结果必须由所选分区决定。
            project = "fixture-" + env
            network = project + "_default"
            image_id = "sha256:" + digit * 64
            server_id = env + "-game"
            labels = {"com.docker.compose.project": project, "com.docker.compose.service": "beidou-server-all"}
            if env == "dev":
                labels["beidou.workbench.environment"] = "dev"
            self.state["containers"][server_id] = {
                "Id": server_id,
                "Image": image_id,
                "State": {"Running": True},
                "Config": {"Labels": labels},
                "HostConfig": {"NetworkMode": network, "PortBindings": {}},
                "NetworkSettings": {"Networks": {network: {"IPAddress": "192.0.2." + digit}}},
            }
            self.targets[env] = {
                "project": project,
                "service": "beidou-server-all",
            }
            (self.config / (env + ".server.json")).write_text(json.dumps(self.targets[env]))
        env_file = self.config / "dev-server.env"
        env_file.write_text("FIXTURE_ONLY=1\n")
        env_file.chmod(0o600)
        self.state_path.write_text(json.dumps(self.state))
        (self.directory / "bin/docker").write_text(f"#!{sys.executable}\n" + SERVER_DOCKER)

    def assert_error(self, result, code=None):
        self.assertNotEqual(0, result.returncode, result.stdout + result.stderr)
        self.assertTrue(result.stdout.strip(), result.stderr)
        error = json.loads(result.stdout)["error"]
        if code is not None:
            self.assertEqual(code, error["code"], error)

    def calls(self):
        return json.loads(self.state_path.read_text())["calls"]

    def test_list_and_notes_do_not_mix_roles_with_the_same_name(self):
        for env, role in (("live", self.live), ("dev", self.workbench)):
            (role / "account.json").write_text("{}")
            (role / "STATE.md").write_text(env + " sample conditions")
            (role / "PLAN.md").write_text(env + " growth plan")
        (self.private_root / "dev/not-a-role").mkdir()
        self.assertEqual({"live/fixture", "dev/fixture"}, set(self.command("list").stdout.splitlines()))
        for env in ("live", "dev"):
            self.assertEqual([env + "/fixture"], self.command("list", env).stdout.splitlines())
        for env, expected, unexpected in (
            ("live", "live growth plan", "sample conditions"),
            ("dev", "dev sample conditions", "growth plan"),
        ):
            result = self.command(env + "/fixture", "notes")
            self.assertEqual(0, result.returncode, result.stderr)
            self.assertIn(expected, result.stdout)
            self.assertNotIn(unexpected, result.stdout)
        self.assertEqual([], self.calls())

    def test_status_json_reads_all_client_states_with_one_ps_and_one_inspect(self):
        for role in (self.live, self.workbench):
            (role / "account.json").write_text("{}")
        for name, role, running in (
            ("live-client", self.live, False),
            ("dev-client", self.workbench, True),
        ):
            self.state["containers"][name] = {
                "Id": name,
                "State": {"Running": running, "Status": "running" if running else "exited"},
                "Config": {
                    "Labels": {
                        "beidou.workbench": str(role),
                        "beidou.client.instance": "default",
                        "beidou.task": "client-v17-maintained",
                    }
                },
                "HostConfig": {"Privileged": False, "NetworkMode": "bridge", "PortBindings": {}},
            }
        self.state["calls"] = []
        self.state_path.write_text(json.dumps(self.state))

        result = self.command("list", "--status-json")

        self.assertEqual(0, result.returncode, result.stderr + result.stdout)
        summaries = {item["id"]: item for item in json.loads(result.stdout)["data"]["workbenches"]}
        self.assertEqual("stopped", summaries["live/fixture"]["status"])
        self.assertFalse(summaries["live/fixture"]["running"])
        self.assertEqual("exited", summaries["live/fixture"]["docker_state"])
        self.assertEqual("running", summaries["dev/fixture"]["status"])
        self.assertTrue(summaries["dev/fixture"]["running"])
        self.assertEqual("running", summaries["dev/fixture"]["docker_state"])
        calls = self.calls()
        self.assertEqual(1, len([call for call in calls if call[0] == "ps"]), calls)
        self.assertEqual(1, len([call for call in calls if call[0] == "inspect"]), calls)
        self.assertFalse(any(call[0] == "exec" for call in calls), calls)

    def test_status_json_streams_inspect_payload_larger_than_single_argument_limit(self):
        (self.workbench / "account.json").write_text("{}")
        self.state["containers"]["large-client"] = {
            "Id": "large-client",
            "State": {"Running": True, "Status": "running"},
            "Config": {
                "Env": [f"FIXTURE_{index:03d}=" + "x" * 1024 for index in range(140)],
                "Labels": {
                    "beidou.workbench": str(self.workbench),
                    "beidou.client.instance": "default",
                    "beidou.task": "client-v17-maintained",
                },
            },
            "HostConfig": {"Privileged": False, "NetworkMode": "bridge", "PortBindings": {}},
        }
        inspect_payload = json.dumps([self.state["containers"]["large-client"]])
        self.assertGreater(len(inspect_payload.encode()), 128 * 1024)
        self.state["calls"] = []
        self.state_path.write_text(json.dumps(self.state))

        result = self.command("list", "dev", "--status-json")

        self.assertEqual(0, result.returncode, result.stderr + result.stdout)
        summary = json.loads(result.stdout)["data"]["workbenches"][0]
        self.assertEqual("running", summary["status"])
        self.assertTrue(summary["running"])
        calls = self.calls()
        self.assertEqual(1, len([call for call in calls if call[0] == "ps"]), calls)
        self.assertEqual(1, len([call for call in calls if call[0] == "inspect"]), calls)

    def test_status_json_marks_a_mismatched_client_boundary_as_error(self):
        (self.workbench / "account.json").write_text("{}")
        self.state["containers"]["invalid-client"] = {
            "Id": "invalid-client",
            "State": {"Running": True, "Status": "running"},
            "Config": {
                "Labels": {
                    "beidou.workbench": str(self.workbench),
                    "beidou.client.instance": "other",
                    "beidou.task": "client-v17-maintained",
                }
            },
            "HostConfig": {"Privileged": False, "NetworkMode": "bridge", "PortBindings": {}},
        }
        self.state_path.write_text(json.dumps(self.state))

        result = self.command("list", "dev", "--status-json")

        self.assertEqual(0, result.returncode, result.stderr + result.stdout)
        summary = json.loads(result.stdout)["data"]["workbenches"][0]
        self.assertEqual("error", summary["status"])
        self.assertFalse(summary["running"])
        self.assertIn("运行边界不符", summary["error"])

    def test_roles_cannot_use_external_paths_or_alias_another_partition(self):
        (self.private_root / "dev/alias").symlink_to(self.live, target_is_directory=True)
        for candidate in (str(self.workbench), "fixture", "dev/../live/fixture", "dev/alias"):
            with self.subTest(candidate=candidate):
                self.assert_error(self.command(candidate, "notes"), "invalid_workbench")
        self.assertEqual([], self.calls())

    def test_role_inputs_cannot_link_to_another_role(self):
        (self.live / "account.json").write_text("{}")
        (self.live / "scripts").mkdir()
        (self.live / "runtime/default").mkdir(parents=True)
        (self.workbench / "runtime").mkdir()
        for relative in ("account.json", "scripts", "runtime/default"):
            with self.subTest(relative=relative):
                target = self.live / relative
                link = self.workbench / relative
                link.symlink_to(target, target_is_directory=target.is_dir())
                self.assert_error(self.invoke("open"), "invalid_workbench")
                link.unlink()
        self.assertEqual([], self.calls())

    def test_plan_reports_actual_server_image_without_expected_hash(self):
        for env in ("dev", "live"):
            with self.subTest(env=env):
                result = self.command(env + "/fixture", "plan")
                self.assertEqual(0, result.returncode, result.stderr + result.stdout)
                data = json.loads(result.stdout)["data"]
                self.assertEqual(env + "-game", data["container_id"])
                self.assertEqual(self.targets[env]["project"], data["project"])
                if env == "dev":
                    self.assertEqual(self.targets[env]["project"] + "_default", data["network"])
                    self.assertEqual(self.targets[env]["service"], data["host"])
                else:
                    self.assertEqual("bridge", data["network"])
                    self.assertEqual("host.docker.internal", data["host"])
                self.assertEqual(self.state["containers"][data["container_id"]]["Image"], data["image"])
        self.assertFalse(any(c[0] in ("compose", "image") or "connect" in c for c in self.calls()))

    def test_missing_config_or_role_override_never_selects_other_target(self):
        (self.config / "dev.server.json").unlink()
        self.assert_error(self.invoke("plan"), "server_config_required")
        (self.workbench / "workbench.json").write_text(json.dumps({"server": self.targets["live"]}))
        self.assert_error(self.invoke("plan"), "workbench_config_invalid")
        (self.workbench / "workbench.json").unlink()
        (self.workbench / "server.json").write_text(json.dumps(self.targets["live"]))
        self.assert_error(self.invoke("plan"), "workbench_migration_required")
        self.assertFalse(any("label=com.docker.compose.project=" in " ".join(c) for c in self.calls()))

    def test_dev_cannot_use_live_project_even_if_container_is_marked_dev(self):
        (self.config / "dev.server.json").write_text(json.dumps(self.targets["live"]))
        self.state["containers"]["live-game"]["Config"]["Labels"]["beidou.workbench.environment"] = "dev"
        self.state_path.write_text(json.dumps(self.state))
        self.assert_error(self.invoke("plan"), "target_invalid")
        self.assert_error(self.command("server", "dev", "stop"), "target_invalid")
        self.assertFalse(any(c[0] == "compose" for c in self.calls()))

    def test_live_cannot_use_a_dev_container(self):
        self.state["containers"]["live-game"]["Config"]["Labels"]["beidou.workbench.environment"] = "dev"
        self.state_path.write_text(json.dumps(self.state))
        self.assert_error(self.command("live/fixture", "plan"), "target_invalid")

    def test_dev_requires_its_marked_server_and_a_docker_network(self):
        container = self.state["containers"]["dev-game"]
        for obj, field, wrong in (
            (container["Config"]["Labels"], "beidou.workbench.environment", "live"),
            (container["HostConfig"], "PortBindings", {"8282/tcp": [{}]}),
            (container["NetworkSettings"], "Networks", {}),
        ):
            with self.subTest(field=field):
                previous = obj[field]
                obj[field] = wrong
                self.state_path.write_text(json.dumps(self.state))
                self.assert_error(self.invoke("plan"), "target_invalid")
                obj[field] = previous
        self.state_path.write_text(json.dumps(self.state))
        target = {**self.targets["dev"], "network": "fixture-dev_default"}
        (self.config / "dev.server.json").write_text(json.dumps(target))
        self.assert_error(self.invoke("plan"), "server_config_invalid")

    def test_dev_config_cannot_route_to_database_service_or_network(self):
        for override in ({"network": "fixture-dev_backend"}, {"service": "beidou-db"}):
            with self.subTest(override=override):
                target = {**self.targets["dev"], **override}
                (self.config / "dev.server.json").write_text(json.dumps(target))
                self.assert_error(self.invoke("plan"), "server_config_invalid")
                self.assert_error(self.command("server", "dev", "up"), "server_config_invalid")
        self.assertFalse(any(c[0] == "compose" for c in self.calls()))

    def test_server_config_rejects_removed_expected_image(self):
        target = {**self.targets["dev"], "expected_image": "fixture.invalid/server:latest"}
        (self.config / "dev.server.json").write_text(json.dumps(target))
        self.assert_error(self.invoke("plan"), "server_config_invalid")
        self.assert_error(self.command("server", "dev", "up"), "server_config_invalid")
        self.assertFalse(any(c[0] == "compose" for c in self.calls()))

    def test_server_management_only_targets_dev_and_stop_preserves_volumes(self):
        for op in ("status", "up", "stop", "cli"):
            self.assert_error(self.command("server", "live", op), "usage")
        self.assert_error(self.command("server", "dev", "stop", "-v"), "usage")
        self.assertEqual([], self.calls())
        for args in (("up",), ("status",), ("cli", "--help"), ("stop",)):
            with self.subTest(args=args):
                result = self.command("server", "dev", *args)
                self.assertEqual(0, result.returncode, result.stderr + result.stdout)
        composed = [c for c in self.calls() if c[0] == "compose"]
        self.assertEqual(3, len(composed))
        for c in composed:
            self.assertEqual(self.targets["dev"]["project"], c[c.index("-p") + 1])
            self.assertEqual(str(self.repository / "docker/dev-server/compose.yaml"), c[c.index("-f") + 1])
            self.assertNotIn("down", c)
            self.assertNotIn("-v", c)
        self.assertIn("up", composed[0])
        self.assertIn("ps", composed[1])
        self.assertEqual("stop", composed[2][-1])
        executions = [c for c in self.calls() if c[0] == "exec"]
        self.assertEqual(1, len(executions))
        self.assertIn("dev-game", executions[0])
        self.assertEqual("--help", executions[0][-1])

    def test_dev_up_accepts_only_an_absent_or_owned_database_volume(self):
        project = self.targets["dev"]["project"]
        name = project + "_workbench-db"
        owned = {
            "com.docker.compose.project": project,
            "com.docker.compose.volume": "workbench-db",
            "beidou.workbench.environment": "dev",
        }
        for labels, allowed in (
            (None, True),
            (owned, True),
            ({}, False),
            ({**owned, "com.docker.compose.project": self.targets["live"]["project"]}, False),
            ({**owned, "com.docker.compose.volume": "other-db"}, False),
            ({**owned, "beidou.workbench.environment": "live"}, False),
        ):
            with self.subTest(labels=labels):
                volumes = {name + "-backup": {"Labels": {}}}
                if labels is not None:
                    volumes[name] = {"Labels": labels}
                self.state["volumes"] = volumes
                self.state_path.write_text(json.dumps(self.state))
                result = self.command("server", "dev", "up")
                calls = self.calls()
                self.assertEqual(
                    [["volume", "inspect", name]] if labels is not None else [],
                    [c for c in calls if c[:2] == ["volume", "inspect"]],
                )
                composed = [c for c in calls if c[0] == "compose"]
                if allowed:
                    self.assertEqual(0, result.returncode, result.stderr + result.stdout)
                    self.assertEqual(1, len(composed))
                    self.assertIn("up", composed[0])
                else:
                    self.assert_error(result, "target_invalid")
                    self.assertEqual([], composed)

    def test_foreign_member_of_dev_project_blocks_management(self):
        self.state["containers"]["unrelated-db"] = {
            "Config": {
                "Labels": {
                    "com.docker.compose.project": self.targets["dev"]["project"],
                    "com.docker.compose.service": "db",
                }
            }
        }
        self.state_path.write_text(json.dumps(self.state))
        for op in ("up", "stop", "cli"):
            self.assert_error(self.command("server", "dev", op), "target_invalid")
        self.assertFalse(any(c[0] == "compose" for c in self.calls()))

    def test_archived_logs_are_bounded_without_touching_servers(self):
        state = self.workbench / "runtime/default"
        state.mkdir(parents=True)
        (state / "container.log").write_text("one\ntwo\nthree\n")
        result = self.invoke("logs", "--tail", "2")
        self.assertEqual(0, result.returncode, result.stderr)
        self.assertEqual("two\nthree\n", result.stdout)
        self.assertEqual({"ps"}, {call[0] for call in self.calls()})

    def test_preview_requires_an_active_owned_instance(self):
        self.assert_error(self.invoke("preview"), "client_not_running")
        self.assertEqual({"ps"}, {call[0] for call in self.calls()})

    def test_remote_uses_owned_container_and_fixed_tunnel_command(self):
        workbench_id = hashlib.sha256(str(self.workbench).encode()).hexdigest()[:10]
        container = f"beidou-pilot-{workbench_id}-default"
        self.state["containers"][container] = {
            "Id": "client-id",
            "Image": "sha256:client",
            "State": {"Running": True, "Status": "running"},
            "Config": {
                "Labels": {
                    "beidou.workbench": str(self.workbench),
                    "beidou.client.instance": "default",
                    "beidou.task": "client-v17-maintained",
                }
            },
            "HostConfig": {"Privileged": False, "NetworkMode": "bridge", "PortBindings": {}},
        }
        self.state_path.write_text(json.dumps(self.state))

        result = self.invoke("remote")

        self.assertEqual(0, result.returncode, result.stderr)
        self.assertEqual("", result.stdout)
        call = self.calls()[-1]
        self.assertEqual(["exec", "-i", "--user", "1000:1000", "--env", "DISPLAY=:97", "--env"], call[:7])
        self.assertEqual((self.repository / "docker/gui/vnc-tunnel.py").read_text().rstrip("\n"), call[7].removeprefix("BEIDOU_VNC_TUNNEL_SOURCE="))
        self.assertEqual([
            "client-id", "python3", "-c",
            'import os; source = os.environ.pop("BEIDOU_VNC_TUNNEL_SOURCE"); exec(compile(source, "/opt/beidou/vnc-tunnel.py", "exec"))',
        ], call[8:])

    def test_closing_stopped_role_does_not_touch_servers(self):
        result = self.invoke("close")
        self.assertEqual(0, result.returncode, result.stderr + result.stdout)
        self.assertEqual("closed", json.loads(result.stdout)["data"]["status"])
        self.assertEqual({"ps"}, {c[0] for c in self.calls()})
