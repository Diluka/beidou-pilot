"""宿主准备报告合同；Docker 替身仅核对装配请求，不代表真实镜像或游戏效果。"""

import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import textwrap
import unittest


DOCKER = """
import json
import os
from pathlib import Path
import sys

path = Path(os.environ["BUILD_DOCKER_STATE"])
state = json.loads(path.read_text())
args = sys.argv[1:]
state["calls"].append(args)
path.write_text(json.dumps(state))
if args[0] == "ps":
    print("client" if state["container"] else "")
elif args[0] == "inspect":
    print(json.dumps([state["container"]]))
elif args[:2] == ["image", "inspect"]:
    tag = args[2]
    if tag not in state["images"]:
        sys.exit(1)
    item = state["images"][tag]
    print(item["Id"] if "--format" in args else json.dumps([item]))
elif args[0] == "build":
    if state["fail_build"]:
        print("compiler fixture failed", file=sys.stderr)
        sys.exit(17)
    tag = args[args.index("--tag") + 1]
    backend = "beidou"
    labels = {"org.opencontainers.image.revision": tag.split(":")[-1], "beidou.backend": backend}
    manifest_path = Path(args[-1]) / "build-input/manifest.json"
    state["images"][tag] = {"Id": "sha256:" + str(len(state["images"]) + 1),
                            "Config": {"Labels": labels},
                            "manifest": json.loads(manifest_path.read_text()) if manifest_path.exists() else None}
    path.write_text(json.dumps(state))
elif args[0] == "run":
    print(json.dumps(next(image["manifest"] for image in state["images"].values() if image["Id"] == args[-2])))
else:
    print("unexpected Docker operation: " + repr(args), file=sys.stderr)
    sys.exit(99)
"""


GITHUB = """
import json
import os
from pathlib import Path
import sys

path = Path(os.environ['BUILD_GITHUB_STATE'])
state = json.loads(path.read_text())
args = sys.argv[1:]
if Path(sys.argv[0]).name == 'sleep':
    state['sleeps'].append(int(args[0]))
    path.write_text(json.dumps(state))
    sys.exit(0)
state['calls'].append(args)
if args[:2] == ['run', 'list']:
    response = state['queries'].pop(0) if len(state['queries']) > 1 else state['queries'][0]
    path.write_text(json.dumps(state))
    if response is None:
        print('GitHub HTTP 401 fixture', file=sys.stderr)
        sys.exit(1)
    print(json.dumps(response))
elif args[:2] == ['run', 'download']:
    directory = Path(args[args.index('--dir') + 1])
    with (directory / 'manifest.json').open('x') as manifest:
        json.dump(state['manifest'], manifest)
    if state['download_failures']:
        state['download_failures'] -= 1
        path.write_text(json.dumps(state))
        print('artifact download interrupted', file=sys.stderr)
        sys.exit(1)
    path.write_text(json.dumps(state))
    (directory / 'ijl15.dll').write_bytes(b'bridge DLL fixture')
else:
    sys.exit(99)
"""


class WorkbenchFixture(unittest.TestCase):
    def setUp(self) -> None:
        source = Path(__file__).resolve().parents[2]
        main_root = subprocess.check_output(
            ["git", "-C", str(source), "worktree", "list", "--porcelain"], text=True
        ).splitlines()[0].removeprefix("worktree ")
        temporary_root = Path(main_root) / "tmp/286-workbench-environments/tests"
        temporary_root.mkdir(parents=True, exist_ok=True)
        temporary = tempfile.TemporaryDirectory(dir=temporary_root)
        self.addCleanup(temporary.cleanup)
        self.directory = Path(temporary.name)
        self.repository = self.directory / "repo"
        self.repository.mkdir()
        self.entry = self.repository / "workbenches/workbench"
        self.entry.parent.mkdir(parents=True)
        shutil.copyfile(source / "workbenches/workbench", self.entry)
        shutil.copyfile(source / "workbenches/coop-network", self.entry.parent / "coop-network")
        self.native = self.repository / "shared/lua-runtime/TickRuntime.cpp"
        self.native.parent.mkdir(parents=True)
        self.native.write_text("native version one\n")
        self.dockerfile = self.repository / "docker/gui/Dockerfile"
        self.dockerfile.parent.mkdir(parents=True)
        self.dockerfile.write_text("RUN make -C shared/img CXXFLAGS=-O2\n")
        self.vnc_tunnel = self.repository / "docker/gui/vnc-tunnel.py"
        shutil.copyfile(source / "docker/gui/vnc-tunnel.py", self.vnc_tunnel)
        self.git("init", "--initial-branch=main")
        self.git("config", "user.name", "Build contract")
        self.git("config", "user.email", "build-contract@example.invalid")
        self.git("add", "workbenches", "shared/lua-runtime/TickRuntime.cpp", "docker/gui/Dockerfile", "docker/gui/vnc-tunnel.py")
        self.git("commit", "-m", "fixture source")
        self.revision = self.git("rev-parse", "HEAD")
        self.default_bridge = self.directory / "default-bridge"
        self.default_bridge.mkdir()
        (self.default_bridge / "manifest.json").write_text(json.dumps(self.bridge_manifest(self.revision, b"bridge fixture")))
        (self.default_bridge / "ijl15.dll").write_bytes(b"bridge fixture")
        self.private_root = self.repository / "private/workbenches"
        self.config = self.private_root / "config"
        self.config.mkdir(parents=True)
        self.role = "dev/fixture"
        self.workbench = self.private_root / self.role
        self.workbench.mkdir(parents=True)
        self.state_path = self.directory / "docker.json"
        self.state_path.write_text(json.dumps({"images": {}, "container": None, "calls": [], "fail_build": False}))
        binaries = self.directory / "bin"
        binaries.mkdir()
        docker = binaries / "docker"
        docker.write_text(f"#!{sys.executable}\n" + textwrap.dedent(DOCKER))
        docker.chmod(0o700)
        self.environment = dict(os.environ, PATH=f"{binaries}:{os.environ['PATH']}",
                                BUILD_DOCKER_STATE=str(self.state_path))

    def git(self, *arguments: str) -> str:
        return subprocess.check_output(["git", "-C", str(self.repository), *arguments], text=True).strip()

    def command(self, *args):
        return subprocess.run(["bash", str(self.entry), *args], env=self.environment,
                              capture_output=True, text=True, timeout=15)

    def invoke(self, *args):
        return self.command(self.role, *args)

    def bridge_manifest(self, revision: str, dll: bytes):
        return {
            "schema_version": 1,
            "source": {"commit_sha": revision, "tree_sha": self.git("rev-parse", f"{revision}^{{tree}}")},
            "artifact": {"file": "ijl15.dll", "machine": "I386", "sha256": hashlib.sha256(dll).hexdigest()},
        }

    def github(self, queries, download_failures=0) -> Path:
        state = self.directory / "github.json"
        state.write_text(json.dumps({
            "queries": queries, "calls": [], "sleeps": [], "download_failures": download_failures,
            "manifest": self.bridge_manifest(self.revision, b"bridge DLL fixture"),
        }))
        self.environment.pop("GH_TOKEN_FILE", None)
        self.environment["BUILD_GITHUB_STATE"] = str(state)
        for executable in ("gh", "sleep"):
            path = self.directory / "bin" / executable
            path.write_text(f"#!{sys.executable}\n" + GITHUB)
            path.chmod(0o700)
        return state


class WorkbenchBuildContract(WorkbenchFixture):
    def test_default_waits_for_exact_revision_and_recovers_a_failed_download(self) -> None:
        run = {"databaseId": 123, "url": "https://github.com/example/repo/actions/runs/123"}
        gh = self.github([[], [dict(run, status="in_progress", conclusion="")],
                          [dict(run, status="completed", conclusion="success")]], download_failures=1)
        bridge_cache = self.repository / "tmp/client-images/bridges" / self.revision
        bridge_cache.mkdir(parents=True)
        (bridge_cache / "manifest.json").write_text("{}")  # An incomplete cache must not block recovery.

        result = self.invoke("build", "--ref", self.revision)
        self.assertEqual(0, result.returncode, result.stderr + result.stdout)
        report = json.loads(result.stdout)["data"]
        self.assertEqual(self.revision, report["source_revision"])
        self.assertEqual("created", report["preparation"]["client_image"]["outcome"])
        self.assertEqual(("ci", 123, "downloaded"), tuple(
            report["preparation"]["bridge"][key] for key in ("source", "ci_run_id", "outcome")))
        self.assertIn("等待 GitHub 登记", result.stderr)
        self.assertIn("等待 Windows 桥 CI", result.stderr)
        self.assertIn("自动重试", result.stderr)
        self.assertIn(run["url"], result.stderr)
        state = json.loads(gh.read_text())
        self.assertEqual([10, 10, 5], state["sleeps"])
        self.assertEqual(["list", "list", "list", "download", "download"], [call[1] for call in state["calls"]])
        for call in state["calls"][:3]:
            self.assertEqual(self.revision, call[call.index("--commit") + 1])
        for call in state["calls"][3:]:
            self.assertEqual("123", call[2])
        self.assertEqual(b"bridge DLL fixture", (bridge_cache / "ijl15.dll").read_bytes())

    def test_exhausted_download_does_not_publish_a_partial_cache(self) -> None:
        run = {"databaseId": 123, "url": "https://github.com/example/repo/actions/runs/123",
               "status": "completed", "conclusion": "success"}
        gh = self.github([[run]], download_failures=3)
        result = self.invoke("build", "--ref", self.revision)
        self.assertEqual(2, result.returncode, result.stderr + result.stdout)
        self.assertEqual("bridge_download_failed", json.loads(result.stdout)["error"]["code"])
        self.assertEqual([], list((self.repository / "tmp/client-images/bridges").iterdir()))
        state = json.loads(gh.read_text())
        self.assertEqual([5, 5], state["sleeps"])
        self.assertEqual(["list", "download", "download", "download"], [call[1] for call in state["calls"]])

    def test_default_reports_why_ci_cannot_supply_the_bridge(self) -> None:
        run = {"databaseId": 123, "url": "https://github.com/example/repo/actions/runs/123"}
        for response, error, waits in (
            ([dict(run, status="completed", conclusion="failure")], "bridge_ci_failed", 0),
            ([dict(run, status="queued", conclusion="")], "bridge_ci_timeout", 29),
            ([], "bridge_ci_not_found", 29),
            (None, "bridge_ci_query_failed", 0),
        ):
            with self.subTest(error=error):
                gh = self.github([response])
                result = self.invoke("build", "--ref", self.revision)
                self.assertEqual(2, result.returncode, result.stderr + result.stdout)
                report = json.loads(result.stdout)["error"]
                self.assertEqual(("bridge", error), (report["stage"], report["code"]))
                state = json.loads(gh.read_text())
                self.assertEqual([10] * waits, state["sleeps"])
                self.assertTrue(all(call[1] == "list" for call in state["calls"]))
                self.assertNotIn("build", [call[0] for call in json.loads(self.state_path.read_text())["calls"]])

    def build(self, settings: dict[str, str | bool]):
        settings = {"bridge_artifact": str(self.default_bridge), **settings}
        (self.workbench / "workbench.json").write_text(json.dumps(settings))
        result = self.invoke("build")
        self.assertTrue(result.stdout.strip(), result.stderr)
        return result, json.loads(result.stdout)

    def test_first_and_repeat_preparation_preserve_the_running_instance(self) -> None:
        state = json.loads(self.state_path.read_text())
        state["container"] = {
            "Id": "client", "Image": "sha256:running", "State": {"Running": True},
            "Config": {"Env": ["RUN_ID=existing-run"], "Labels": {
                "beidou.workbench": str(self.workbench), "beidou.client.instance": "default",
                "beidou.task": "client-v17-maintained", "beidou.backend": "beidou",
                "org.opencontainers.image.revision": self.revision}},
            "HostConfig": {"Privileged": False, "NetworkMode": "isolated", "PortBindings": {}},
        }
        self.state_path.write_text(json.dumps(state))
        (self.repository / "README.md").write_text("Documentation update only.\n")
        self.git("add", "README.md")
        self.git("commit", "-m", "update documentation")
        prepared_revision = self.git("rev-parse", "HEAD")
        settings = {"ref": prepared_revision}
        first, created = self.build(settings)
        self.assertEqual(0, first.returncode, first.stderr)
        first_data = created["data"]
        self.assertEqual(prepared_revision, first_data["source_revision"])
        self.assertEqual(self.git("rev-parse", "HEAD^{tree}"), first_data["preparation"]["context"]["source"]["tree"])
        self.assertEqual({"context": "created", "bridge": "reused", "client_image": "created"},
                         {key: stage["outcome"] for key, stage in first_data["preparation"].items()})
        repeated, reused = self.build(settings)
        self.assertEqual(0, repeated.returncode, repeated.stderr)
        self.assertEqual(first_data["image"], reused["data"]["image"])
        self.assertEqual({"context": "reused", "bridge": "reused", "client_image": "reused"},
                         {key: stage["outcome"] for key, stage in reused["data"]["preparation"].items()})
        for stage in reused["data"]["preparation"].values():
            self.assertGreaterEqual(stage["duration_ms"], 0)
        self.assertEqual({"container_id": "client", "image": "sha256:running", "run_id": "existing-run",
                          "running": True, "source_revision": self.revision, "native_inputs_match": True,
                          "matches_prepared_image": False}, reused["data"]["current_instance"])
        calls = json.loads(self.state_path.read_text())["calls"]
        self.assertFalse({"start", "stop", "rm", "exec"} & {call[0] for call in calls})
        (self.repository / "shared/lua-runtime/TickRuntime.cpp").write_text("native version two\n")
        self.git("add", "shared/lua-runtime/TickRuntime.cpp")
        self.git("commit", "-m", "change native compilation input")
        changed_revision = self.git("rev-parse", "HEAD")
        (self.default_bridge / "manifest.json").write_text(json.dumps(self.bridge_manifest(changed_revision, b"bridge fixture")))
        changed, report = self.build({"ref": changed_revision})
        self.assertEqual(0, changed.returncode, changed.stderr)
        self.assertFalse(report["data"]["current_instance"]["native_inputs_match"])

    def test_base_image_build_precedes_and_feeds_the_application_image(self) -> None:
        result, _ = self.build({"ref": self.revision})
        self.assertEqual(0, result.returncode, result.stderr)
        builds = [call for call in json.loads(self.state_path.read_text())["calls"] if call[0] == "build"]
        self.assertEqual(2, len(builds))
        base, application = builds
        self.assertEqual("base", base[base.index("--target") + 1])
        self.assertEqual("local/beidou-pilot-gui-base:latest", base[base.index("--tag") + 1])
        self.assertIn("GUI_BASE_IMAGE=local/beidou-pilot-gui-base:latest", application)
        for build in builds:
            for variable in ("HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "NO_PROXY"):
                self.assertIn(variable, build)

    def test_command_ref_overrides_config_without_writing_private_settings(self) -> None:
        configured = {"ref": self.revision, "bridge_artifact": str(self.default_bridge)}
        (self.workbench / "workbench.json").write_text(json.dumps(configured))
        (self.repository / "README.md").write_text("new committed revision\n")
        self.git("add", "README.md")
        self.git("commit", "-m", "new build target")
        selected = self.git("rev-parse", "HEAD")

        result = self.invoke("build", "--ref", selected)
        self.assertEqual(0, result.returncode, result.stderr)
        self.assertEqual(selected, json.loads(result.stdout)["data"]["source_revision"])
        self.assertEqual(configured, json.loads((self.workbench / "workbench.json").read_text()))

    def test_rejects_invalid_command_ref_before_preparing_images(self) -> None:
        for source_ref in ("../main", "topic..other", "topic/", "topic.lock"):
            with self.subTest(source_ref=source_ref):
                result = self.invoke("build", "--ref", source_ref)
                self.assertNotEqual(0, result.returncode)
                self.assertEqual("usage", json.loads(result.stdout)["error"]["code"])
        self.assertEqual([], json.loads(self.state_path.read_text())["calls"])

    def test_rejects_obsolete_settings_before_preparing_images(self) -> None:
        for settings in (
            {"harness": True},
            {"harness": False},
            {"model_proxy": "http://192.0.2.1:1080"},
            {"backend": "beidou"},
            {"backend": "headless"},
        ):
            with self.subTest(settings=settings):
                failed, report = self.build(settings)
                self.assertNotEqual(0, failed.returncode)
                self.assertEqual("workbench_config_invalid", report["error"]["code"])
                self.assertEqual({}, report["data"]["preparation"])
        calls = json.loads(self.state_path.read_text())["calls"]
        self.assertTrue(all(call[0] == "ps" for call in calls))

    def test_gui_reports_the_selected_manifest(self) -> None:
        bridge = self.directory / "bridge"
        bridge.mkdir()
        dll = b"bridge fixture"
        manifest = self.bridge_manifest(self.revision, dll)
        (bridge / "manifest.json").write_text(json.dumps(manifest))
        (bridge / "ijl15.dll").write_bytes(dll)
        settings = {"ref": self.revision, "bridge_artifact": str(bridge)}
        result, report = self.build(settings)
        self.assertEqual(0, result.returncode, result.stderr)
        self.assertEqual(manifest, report["data"]["preparation"]["bridge"]["manifest"])
        self.assertEqual("artifact", report["data"]["preparation"]["bridge"]["source"])
        repeated, report = self.build(settings)
        self.assertEqual(0, repeated.returncode, repeated.stderr)
        self.assertEqual(manifest, report["data"]["preparation"]["bridge"]["manifest"])
        self.assertEqual("image", report["data"]["preparation"]["bridge"]["source"])

    def test_skip_ci_reuses_compatible_cache_without_querying_actions(self) -> None:
        bridge = self.repository / "tmp/client-images/bridges" / self.revision
        bridge.mkdir(parents=True)
        dll = b"bridge DLL fixture"
        manifest = self.bridge_manifest(self.revision, dll)
        (bridge / "manifest.json").write_text(json.dumps(manifest))
        (bridge / "ijl15.dll").write_bytes(dll)
        (self.repository / "README.md").write_text("non-native update\n")
        self.git("add", "README.md")
        self.git("commit", "-m", "update non-native input")
        target = self.git("rev-parse", "HEAD")
        gh = Path(self.environment["PATH"].split(":")[0]) / "gh"
        gh.write_text("#!/bin/sh\nprintf '%s\\n' 'queried GitHub Actions' >&2\n")
        gh.chmod(0o700)
        self.environment.pop("GH_TOKEN_FILE", None)

        skipped = self.invoke("build", "--ref", target, "--skip-ci")
        self.assertEqual(0, skipped.returncode, skipped.stderr)
        report = json.loads(skipped.stdout)["data"]
        self.assertEqual(target, report["source_revision"])
        self.assertEqual("local-cache", report["preparation"]["bridge"]["source"])
        self.assertEqual(manifest, report["preparation"]["bridge"]["manifest"])
        self.assertEqual(dll, (self.repository / f"tmp/client-images/{target}/build-input/ijl15.dll").read_bytes())
        self.assertNotIn("queried GitHub Actions", skipped.stderr)
        self.assertFalse((self.workbench / "workbench.json").exists())

        self.native.write_text("changed native inputs\n")
        self.git("add", str(self.native))
        self.git("commit", "-m", "change native input")
        incompatible = self.invoke("build", "--skip-ci")
        self.assertEqual(2, incompatible.returncode, incompatible.stderr)
        error = json.loads(incompatible.stdout)["error"]
        self.assertEqual(("bridge", "bridge_local_unavailable"), (error["stage"], error["code"]))
        self.assertNotIn("queried GitHub Actions", incompatible.stderr)

        (bridge / "ijl15.dll").write_bytes(b"tampered bridge")
        (self.workbench / "workbench.json").write_text(json.dumps({"bridge_artifact": str(bridge)}))
        for options in ([], ["--skip-ci"]):
            with self.subTest(options=options):
                tampered = self.invoke("build", "--ref", self.revision, *options)
                self.assertEqual(2, tampered.returncode, tampered.stderr)
                self.assertEqual("bridge_artifact_mismatch", json.loads(tampered.stdout)["error"]["code"])
                self.assertNotIn("queried GitHub Actions", tampered.stderr)
        calls = json.loads(self.state_path.read_text())["calls"]
        self.assertEqual(2, sum(call[0] == "build" for call in calls))
        self.assertFalse({"start", "stop", "rm", "exec"} & {call[0] for call in calls})

    def test_build_command_failure_keeps_diagnostics_and_reports_the_phase(self) -> None:
        state = json.loads(self.state_path.read_text())
        state["fail_build"] = True
        self.state_path.write_text(json.dumps(state))
        failed, report = self.build({"ref": self.revision})
        self.assertEqual(17, failed.returncode)
        self.assertFalse(report["ok"])
        self.assertEqual(("build_command_failed", "client_image", 17),
                         (report["error"]["code"], report["error"]["stage"], report["error"]["exit_code"]))
        self.assertIn("compiler fixture failed", failed.stderr)
        self.assertIn("context", report["data"]["preparation"])
        self.assertIsNone(report["data"]["current_instance"])


if __name__ == "__main__":
    unittest.main()
