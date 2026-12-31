"""以容器进程的实际工作目录核对脚本转发，不依赖 CLI 补齐工作台路径。"""

import argparse
from contextlib import chdir
import json
from pathlib import Path
import sys

from .test_workbench_build import DOCKER, WorkbenchFixture


class ScriptForwardingContract(WorkbenchFixture):
    def setUp(self) -> None:
        super().setUp()
        self.container = self.directory / "container"
        self.container.mkdir()
        (self.container / "work").symlink_to(self.workbench, target_is_directory=True)
        state = json.loads(self.state_path.read_text())
        state["container"] = {
            "Id": "client",
            "State": {"Running": True},
            "Config": {
                "User": "1000:1000",
                "Labels": {
                    "beidou.workbench": str(self.workbench),
                    "beidou.workbench.config": "1",
                    "beidou.client.instance": "default",
                    "beidou.task": "client-v17-maintained",
                    "beidou.backend": "beidou",
                },
            },
            "HostConfig": {"Privileged": False, "NetworkMode": "isolated", "PortBindings": {}},
        }
        self.state_path.write_text(json.dumps(state))
        (self.directory / "bin/docker").write_text(
            f"#!{sys.executable}\nimport json, sys\n"
            'if sys.argv[1] == "exec":\n    print(json.dumps(sys.argv[2:]))\n    sys.exit(0)\n' + DOCKER
        )

    def read_from_workdir(self, *arguments: str) -> str:
        result = self.invoke("script", *arguments)
        self.assertEqual(0, result.returncode, result.stderr + result.stdout)
        execution = json.loads(result.stdout)
        split = execution.index("client")
        self.assertEqual(["beidou-pilot", "--json", "script", *arguments], execution[split + 1 :])
        docker = argparse.ArgumentParser(allow_abbrev=False)
        docker.add_argument("-w", "--workdir", type=Path, default=Path("/work"))
        options, _ = docker.parse_known_args(execution[:split])

        parser = argparse.ArgumentParser(allow_abbrev=False)
        parser.add_argument("--debug", action="store_true")
        parser.add_argument("--seconds")
        parser.add_argument("action", choices=("describe", "run", "start"))
        parser.add_argument("file", type=Path, nargs="?")
        request, _ = parser.parse_known_args(execution[split + 4 :])
        with chdir(self.container / options.workdir.relative_to("/")):
            path = request.file
            if path.is_absolute():
                path = self.container / path.relative_to("/")
            return (path / "main.lua" if path.is_dir() else path).read_text()

    def test_selects_named_file_or_package_even_with_leading_options(self) -> None:
        for directory, marker in ((self.workbench, "wrong root"), (self.workbench / "scripts", "role scripts")):
            package = directory / "nested/policy"
            package.mkdir(parents=True)
            (directory / "sample.lua").write_text(marker)
            (package / "main.lua").write_text(marker)
        for arguments in (
            ("--debug", "describe", "sample.lua"),
            ("--debug", "run", "nested/policy", "--steps", "7"),
            ("--seconds=8", "start", "sample.lua", "--steps=9"),
        ):
            with self.subTest(arguments=arguments):
                self.assertEqual("role scripts", self.read_from_workdir(*arguments))

    def test_absolute_image_example_works_before_the_role_has_any_scripts(self) -> None:
        example = Path("/opt/beidou-pilot/shared/scripts/examples/sample.lua")
        image_file = self.container / example.relative_to("/")
        image_file.parent.mkdir(parents=True)
        image_file.write_text("image example")
        self.assertEqual("image example", self.read_from_workdir("describe", str(example)))
