"""用临时主检出和服务替身核对 plan；只渲染 Compose，不启动服务。"""

import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[2]


class ShopMountTest(unittest.TestCase):
    def test_plan_selects_official_tag_or_explicit_version_without_preparing_data(self):
        main = Path(self.enterContext(tempfile.TemporaryDirectory())).resolve()
        private = main / "private/workbenches"
        (private / "live/fixture").mkdir(parents=True)
        (private / "config").mkdir()
        (private / "config/live.server.json").write_text('{"project":"fixture","service":"game"}')
        git = main / "git"
        git.write_text('#!/bin/sh\ncase "$3" in rev-parse) echo "$PWD";; worktree) echo "worktree $MAIN";; esac\n')
        git.chmod(0o700)
        docker = main / "docker"
        docker.write_text(
            """#!/bin/sh
case "$*" in
    'ps '*name=*) exit 0;;
    'ps '*) echo server;;
    'inspect server') echo "[$SERVER]";;
    *) exit 1;;
esac
"""
        )
        docker.chmod(0o700)
        server = {"Id": "server", "Image": "sha256:fixture", "State": {"Running": True}, "HostConfig": {}}
        for tag, explicit, expected in (
            ("v1.12", "beidou-server-1.11", "beidou-server-1.12"),
            ("v1.13.2", "", "beidou-server-1.13.2"),
            ("latest", "beidou-server-1.12", "beidou-server-1.12"),
            ("latest", "", ""),
            ("latest", "../other", ""),
        ):
            with self.subTest(tag=tag, explicit=explicit):
                server["Config"] = {"Image": f"ghcr.io/beidoums/beidou-server-all:{tag}"}
                result = subprocess.run(
                    [ROOT / "workbenches/workbench", "live/fixture", "plan"],
                    cwd=ROOT,
                    env={
                        "PATH": f"{main}:{os.environ['PATH']}",
                        "MAIN": str(main),
                        "SERVER": json.dumps(server),
                        "BEIDOU_SHOP_SERVER_VERSION": explicit,
                    },
                    text=True,
                    capture_output=True,
                    check=True,
                )
                self.assertEqual(json.loads(result.stdout)["data"]["shop_server_version"], expected)
        self.assertFalse((main / "private/bot-data").exists())

    @unittest.skipUnless(shutil.which("docker"), "需要 Compose 离线渲染清单")
    def test_compose_mount_is_read_only_and_version_selects_file(self):
        if subprocess.run(["docker", "compose", "version"], capture_output=True).returncode:
            self.skipTest("未安装 Compose")
        env = dict.fromkeys(
            "CLIENT_CONTAINER_NAME CLIENT_IMAGE TARGET_IP TARGET_CONTAINER_ID CLIENT_IMAGE_ID RUN_ID TARGET_NETWORK".split(),
            "fixture",
        )
        env.update(
            dict.fromkeys(
                "CLIENT_RUNTIME_ROOT CLIENT_ROOT WORKBENCH_ROOT BEIDOU_CLIENT_DIR GAME_DATA_DIR "
                "BEIDOU_CHAT_CONFIG_DIR BEIDOU_CACHE_DIR_HOST BEIDOU_WINEPREFIX_HOST".split(),
                "/fixture",
            ),
            PATH=os.environ["PATH"],
            WORLD_ID="0",
            RENDER_GID="1000",
            BEIDOU_SHOP_DIR_HOST="/fixture/private/bot-data/shops",
        )
        for zone, version in (("dev", "beidou-server-1.12"), ("live", "beidou-server-1.12"), ("live", "")):
            with self.subTest(zone=zone, version=version):
                output = subprocess.check_output(
                    ["docker", "compose", "-f", "docker/compose.yaml", "config", "--format", "json"],
                    cwd=ROOT,
                    env=dict(env, BEIDOU_WORKBENCH_ENV=zone, BEIDOU_SHOP_SERVER_VERSION=version),
                )
                client = json.loads(output)["services"]["client"]
                mount = next(volume for volume in client["volumes"] if volume["target"] == "/bot-data/shops")
                self.assertEqual(mount["source"], env["BEIDOU_SHOP_DIR_HOST"])
                self.assertTrue(mount["read_only"])
                self.assertEqual(client["environment"]["BEIDOU_SHOP_SERVER_VERSION"], version)
                expected = f"/bot-data/shops/{version}.json" if version else ""
                self.assertEqual(client["environment"]["BEIDOU_SHOP_INDEX"], expected)
