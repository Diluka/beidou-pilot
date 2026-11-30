"""转职抢占与恢复编排的离线合同。"""

import fcntl
import json
from pathlib import Path
from types import SimpleNamespace
import tempfile
import unittest
from unittest.mock import patch

from beidou_pilot import quest_supervisor


def response(command: str, data: dict[str, object]) -> dict[str, object]:
    return {"ok": True, "command": command, "backend": "beidou", "instance": "default", "data": data}


def handover_text(
    *,
    handover_id: str = "adv-handover-1",
    session_id: str = "a" * 32,
    character_id: int = 7,
    from_job: int = 200,
    from_level: int = 30,
    mode: str = "hunt",
    target: str | None = None,
    map_id: int = 101010000,
    created_ms: int = 12345,
    blocked_reason: str | None = None,
    route_fingerprint: str | None = None,
    skill_template: str = "bishop",
    target_job: int | None = 230,
    hunt_plan_fingerprint: str | None = "absent",
    config_fingerprint: str = "absent",
) -> str:
    text = (
        f"schema=1\nid={handover_id}\nsession_id={session_id}\ncharacter_id={character_id}\n"
        f"from_job={from_job}\nfrom_level={from_level}\nmode={mode}\n"
    )
    if target is not None:
        text += f"target={target}\n"
    text += (
        f"map_id={map_id}\ncreated_ms={created_ms}\nskill_template={skill_template}\n"
        f"config_fingerprint={config_fingerprint}\n"
    )
    if target_job is not None:
        text += f"target_job={target_job}\n"
    if mode == "hunt" and hunt_plan_fingerprint is not None:
        text += f"hunt_plan_fingerprint={hunt_plan_fingerprint}\n"
    if blocked_reason is not None:
        text += f"blocked_reason={blocked_reason}\n"
    if route_fingerprint is not None:
        text += f"route_fingerprint={route_fingerprint}\n"
    return text


class ReleaseRunner:
    def __init__(
        self,
        ack_path: Path,
        *,
        handover_id: str,
        session_id: str,
        character_id: int = 7,
        job: int = 200,
        level: int = 30,
        release_after: int = 1,
        events: list[str] | None = None,
    ) -> None:
        self.ack_path = ack_path
        self.handover_id = handover_id
        self.session_id = session_id
        self.character_id = character_id
        self.job = job
        self.level = level
        self.release_after = release_after
        self.events = events if events is not None else []
        self.status_reads = 0
        self.calls: list[list[str]] = []

    def __call__(self, arguments: list[str], _timeout: float) -> dict[str, object]:
        self.calls.append(arguments)
        if arguments == ["status"]:
            return response(
                "status",
                {
                    "run_id": "test-run",
                    "character": {"id": self.character_id, "job": self.job, "level": self.level},
                    "advancement": {"due": True, "job": self.job},
                },
            )
        if arguments == ["script", "status"]:
            expected = f"id={self.handover_id}\nsession_id={self.session_id}\n"
            if not self.ack_path.is_file() or self.ack_path.read_text(encoding="utf-8") != expected:
                script = {"id": self.session_id, "status": "running", "control_released": False}
                return response(
                    "script",
                    {
                        "script": script,
                        "scripts": [script],
                        "held_keys": ["RIGHT"],
                        "last_state": {"held_keys": ["RIGHT"]},
                    },
                )
            self.status_reads += 1
            running = self.status_reads < self.release_after
            script = {
                "id": self.session_id,
                "status": "running" if running else "completed",
                "control_released": not running,
            }
            if not running:
                self.events.append("release-confirmed")
            return response(
                "script",
                {
                    "script": script,
                    "scripts": [script],
                    "held_keys": [] if not running else ["RIGHT"],
                    "last_state": {"held_keys": [] if not running else ["RIGHT"]},
                },
            )
        raise AssertionError(f"unexpected CLI call: {arguments}")

    def assert_ack_identity(self) -> None:
        expected = f"id={self.handover_id}\nsession_id={self.session_id}\n"
        actual = self.ack_path.read_text(encoding="utf-8")
        if actual != expected:
            raise AssertionError(f"ack identity mismatch: {actual!r}")


class ResumeRunner:
    def __init__(self, script_id: str, advancement_root: Path | None = None) -> None:
        self.script_id = script_id
        self.advancement_root = advancement_root
        self.calls: list[list[str]] = []
        self.cancelled = False

    def __call__(self, arguments: list[str], _timeout: float) -> dict[str, object]:
        self.calls.append(arguments)
        if arguments == ["script", "start", "bot", "--continuous"]:
            if self.advancement_root is not None:
                assert not (self.advancement_root / "handover.conf").exists()
                assert not (self.advancement_root / "ack.conf").exists()
                assert (self.advancement_root / "resume-gate.conf").is_file()
            return response("script", {"script_id": self.script_id, "status": "running"})
        if arguments == ["script", "cancel", "--session", self.script_id]:
            self.cancelled = True
            return response(
                "script",
                {
                    "script": {
                        "id": self.script_id,
                        "status": "cancelled",
                        "control_released": True,
                    },
                    "held_keys": [],
                },
            )
        if arguments == ["script", "status"] and self.cancelled:
            script = {"id": self.script_id, "status": "cancelled", "control_released": True}
            return response("script", {"script": script, "scripts": [script], "held_keys": []})
        raise AssertionError(f"unexpected CLI call: {arguments}")


class FlowRunner:
    def __init__(self, session_id: str, *, final_level: int = 30) -> None:
        self.session_id = session_id
        self.final_level = final_level
        self.status_reads = 0
        self.script_status_reads = 0

    def __call__(self, arguments: list[str], _timeout: float) -> dict[str, object]:
        if arguments == ["status"]:
            self.status_reads += 1
            if self.status_reads == 1:
                character = {"id": 7, "job": 200, "level": 30}
                advancement = {"due": True, "job": 200}
            else:
                character = {"id": 7, "job": 230, "level": self.final_level}
                advancement = {"due": False, "job": 230}
            return response(
                "status",
                {"run_id": "test-run", "character": character, "advancement": advancement},
            )
        if arguments == ["script", "status"]:
            self.script_status_reads += 1
            running = self.script_status_reads == 1
            script = {
                "id": self.session_id,
                "status": "running" if running else "completed",
                "control_released": not running,
            }
            return response("script", {"script": script, "scripts": [script], "held_keys": []})
        raise AssertionError(f"unexpected CLI call: {arguments}")


class AdvancementSupervisorContract(unittest.TestCase):
    def make_supervisor(
        self, root: Path, runner: quest_supervisor.Runner, *, sleep=lambda _seconds: None
    ) -> quest_supervisor.QuestSupervisor:
        return quest_supervisor.QuestSupervisor(root, runner, root / "bot/quest", sleep)

    def write_handover(self, supervisor: quest_supervisor.QuestSupervisor, **values: object) -> None:
        if "config_fingerprint" not in values:
            path = supervisor.bot_root / "config.conf"
            if path.exists():
                route_hash = 2166136261
                for byte in path.read_bytes():
                    route_hash = ((route_hash ^ byte) * 16777619) & 0xFFFFFFFF
                values["config_fingerprint"] = f"{route_hash:08x}"
        supervisor.advancement_handover_path.write_text(handover_text(**values), encoding="utf-8")

    def test_parse_advancement_handover_accepts_valid_identity_and_target(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            path = Path(temporary) / "handover.conf"
            path.write_text(
                handover_text(mode="follow", target="玩家甲", blocked_reason="等待手工确认"),
                encoding="utf-8",
            )
            handover = quest_supervisor.parse_advancement_handover(path)
        self.assertEqual("adv-handover-1", handover.handover_id)
        self.assertEqual("a" * 32, handover.session_id)
        self.assertEqual((7, 200, 30), (handover.character_id, handover.from_job, handover.from_level))
        self.assertEqual(("follow", "玩家甲", 101010000), (handover.mode, handover.target, handover.map_id))
        self.assertEqual("等待手工确认", handover.blocked_reason)
        with tempfile.TemporaryDirectory() as temporary:
            path = Path(temporary) / "handover.conf"
            path.write_text(
                handover_text(mode="travel", target="Owner", route_fingerprint="4f9f2cab"),
                encoding="utf-8",
            )
            travel = quest_supervisor.parse_advancement_handover(path)
        self.assertEqual("4f9f2cab", travel.route_fingerprint)

    def test_parse_advancement_handover_rejects_missing_fields_and_targetless_directed_modes(self) -> None:
        invalid = {
            "missing_session": handover_text().replace("session_id=" + "a" * 32 + "\n", ""),
            "follow_without_target": handover_text(mode="follow"),
            "travel_without_target": handover_text(mode="travel"),
            "travel_without_fingerprint": handover_text(mode="travel", target="Owner"),
            "invalid_fingerprint": handover_text(mode="travel", target="Owner", route_fingerprint="4F9F2CAB"),
        }
        for name, text in invalid.items():
            with self.subTest(name=name), tempfile.TemporaryDirectory() as temporary:
                path = Path(temporary) / "handover.conf"
                path.write_text(text, encoding="utf-8")
                with self.assertRaises(quest_supervisor.SupervisorError) as raised:
                    quest_supervisor.parse_advancement_handover(path)
                self.assertTrue(raised.exception.uncertain)

    def test_auto_route_acks_exact_source_waits_for_release_then_blocks_without_content_or_resume(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            ack = root / "bot/advancement/ack.conf"
            events: list[str] = []
            runner = ReleaseRunner(
                ack,
                handover_id="auto-route",
                session_id="b" * 32,
                release_after=2,
                events=events,
            )
            supervisor = self.make_supervisor(root, runner)
            try:
                self.write_handover(
                    supervisor,
                    handover_id="auto-route",
                    session_id="b" * 32,
                    skill_template="auto",
                    target_job=None,
                )
                ack.write_text("id=stale\nsession_id=stale\n", encoding="utf-8")
                original = supervisor._write_advancement_state

                def record_state(*args: object, **kwargs: object) -> None:
                    events.append(f"state:{args[2]}:{args[3]}")
                    original(*args, **kwargs)

                with patch.object(supervisor, "_write_advancement_state", side_effect=record_state):
                    self.assertEqual(1, supervisor.poll_advancement_once())
                state = json.loads(supervisor.advancement_state_path.read_text(encoding="utf-8"))
                exact_ack = ack.read_text(encoding="utf-8")
            finally:
                supervisor.close()
        self.assertEqual("id=auto-route\nsession_id=" + "b" * 32 + "\n", exact_ack)
        self.assertEqual(("blocked", "route:required"), (state["status"], state["step"]))
        self.assertLess(events.index("release-confirmed"), events.index("state:blocked:route:required"))
        self.assertEqual(2, runner.status_reads)
        self.assertFalse(any(call[:2] == ["world-map", "route"] for call in runner.calls))
        self.assertFalse(any(call[:2] == ["script", "start"] for call in runner.calls))

    def test_unsupported_package_releases_source_before_blocking(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            events: list[str] = []
            runner = ReleaseRunner(
                root / "bot/advancement/ack.conf",
                handover_id="warrior-route",
                session_id="c" * 32,
                job=100,
                release_after=1,
                events=events,
            )
            supervisor = self.make_supervisor(root, runner)
            try:
                (root / "bot/config.conf").write_text("skill_template=hero\n", encoding="utf-8")
                self.write_handover(
                    supervisor,
                    handover_id="warrior-route",
                    session_id="c" * 32,
                    from_job=100,
                    from_level=30,
                    skill_template="hero",
                    target_job=110,
                )
                original = supervisor._write_advancement_state

                def record_state(*args: object, **kwargs: object) -> None:
                    events.append(f"state:{args[2]}:{args[3]}")
                    original(*args, **kwargs)

                with patch.object(supervisor, "_write_advancement_state", side_effect=record_state):
                    self.assertEqual(1, supervisor.poll_advancement_once())
                state = json.loads(supervisor.advancement_state_path.read_text(encoding="utf-8"))
            finally:
                supervisor.close()
        self.assertEqual(("blocked", "package:unsupported", 110), (state["status"], state["step"], state["target_job"]))
        self.assertLess(events.index("release-confirmed"), events.index("state:blocked:package:unsupported"))
        self.assertFalse(any(call[:2] == ["world-map", "route"] for call in runner.calls))
        self.assertFalse(any(call[:2] == ["script", "start"] for call in runner.calls))

    def test_existing_blocked_or_processing_state_never_replays_advancement_content(self) -> None:
        for previous_status in ("blocked", "processing"):
            with self.subTest(previous_status=previous_status), tempfile.TemporaryDirectory() as temporary:
                root = Path(temporary)
                runner = ReleaseRunner(
                    root / "bot/advancement/ack.conf",
                    handover_id="duplicate-" + previous_status,
                    session_id="d" * 32,
                )
                supervisor = self.make_supervisor(root, runner)
                try:
                    (root / "bot/config.conf").write_text("skill_template=bishop\n", encoding="utf-8")
                    self.write_handover(
                        supervisor,
                        handover_id="duplicate-" + previous_status,
                        session_id="d" * 32,
                    )
                    parsed_handover = quest_supervisor.parse_advancement_handover(supervisor.advancement_handover_path)
                    supervisor.advancement_state_path.write_text(
                        json.dumps(
                            {
                                "schema": 1,
                                "id": "duplicate-" + previous_status,
                                "session_id": "d" * 32,
                                "character_id": 7,
                                "from_job": 200,
                                "from_level": 30,
                                "mode": "hunt",
                                "target": None,
                                "map_id": 101010000,
                                "created_ms": 12345,
                                "skill_template": "bishop",
                                "handover_target_job": 230,
                                "config_fingerprint": parsed_handover.config_fingerprint,
                                "hunt_plan_fingerprint": "absent",
                                "blocked_reason": None,
                                "route_fingerprint": None,
                                "status": previous_status,
                                "step": "existing",
                            }
                        )
                        + "\n",
                        encoding="utf-8",
                    )
                    with (
                        patch.object(supervisor, "_run_mage_second_job") as content,
                        patch.object(supervisor, "_navigate") as navigate,
                        patch.object(supervisor, "_resume_advancement") as resume,
                    ):
                        self.assertEqual(1, supervisor.poll_advancement_once())
                        calls_after_first = list(runner.calls)
                        state_after_first = supervisor.advancement_state_path.read_text(encoding="utf-8")
                        self.assertEqual(1, supervisor.poll_advancement_once())
                        self.assertEqual(calls_after_first, runner.calls)
                        self.assertEqual(
                            state_after_first,
                            supervisor.advancement_state_path.read_text(encoding="utf-8"),
                        )
                    content.assert_not_called()
                    navigate.assert_not_called()
                    resume.assert_not_called()
                finally:
                    supervisor.close()

    def test_verified_job_change_returns_and_resumes_without_allocating_existing_points(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            session_id = "9" * 32
            supervisor = self.make_supervisor(root, FlowRunner(session_id, final_level=31))
            before = {
                "id": 7,
                "job": 200,
                "strength": 4,
                "dexterity": 4,
                "intelligence": 150,
                "luck": 4,
                "ability_points": 0,
                "skill_points": 3,
            }
            after = {**before, "job": 230, "ability_points": 5, "skill_points": 4}
            try:
                (root / "bot/config.conf").write_text("skill_template=bishop\n", encoding="utf-8")
                self.write_handover(supervisor, handover_id="verified", session_id=session_id)
                supervisor.advancement_resume_gate_path.write_text("schema=1\n", encoding="utf-8")
                with (
                    patch.object(
                        supervisor,
                        "_advancement_character",
                        side_effect=[(101000003, before), (101020000, after)],
                    ),
                    patch.object(supervisor, "_advancement_skills", side_effect=[{2001005: 20}, {2001005: 20}]),
                    patch.object(supervisor, "_run_mage_second_job") as content,
                    patch.object(supervisor, "_navigate") as navigate,
                    patch.object(supervisor, "_current_map", return_value=101010000),
                    patch.object(supervisor, "_resume_advancement", return_value="new-session") as resume,
                ):
                    self.assertEqual(1, supervisor.poll_advancement_once())
                state = json.loads(supervisor.advancement_state_path.read_text(encoding="utf-8"))
                gate_exists = supervisor.advancement_resume_gate_path.exists()
            finally:
                supervisor.close()
        content.assert_called_once()
        navigate.assert_called_once()
        resume.assert_called_once()
        self.assertFalse(gate_exists)
        self.assertEqual(("completed", "resume:confirmed", 230), (state["status"], state["step"], state["target_job"]))

    def test_missing_final_advancement_fact_never_resumes(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            session_id = "7" * 32
            base_runner = FlowRunner(session_id)

            def runner(arguments: list[str], timeout: float) -> dict[str, object]:
                result = base_runner(arguments, timeout)
                if arguments == ["status"] and base_runner.status_reads > 1:
                    result = json.loads(json.dumps(result))
                    self.assertIsInstance(result.get("data"), dict)
                    result["data"].pop("advancement", None)
                return result

            supervisor = self.make_supervisor(root, runner)
            before = {
                "id": 7,
                "job": 200,
                "strength": 4,
                "dexterity": 4,
                "intelligence": 150,
                "luck": 4,
                "ability_points": 0,
                "skill_points": 3,
            }
            after = {**before, "job": 230, "skill_points": 4}
            try:
                (root / "bot/config.conf").write_text("skill_template=bishop\n", encoding="utf-8")
                self.write_handover(supervisor, handover_id="missing-final-fact", session_id=session_id)
                with (
                    patch.object(
                        supervisor,
                        "_advancement_character",
                        side_effect=[(101000003, before), (101020000, after)],
                    ),
                    patch.object(supervisor, "_advancement_skills", side_effect=[{2001005: 20}, {2001005: 20}]),
                    patch.object(supervisor, "_run_mage_second_job"),
                    patch.object(supervisor, "_navigate") as navigate,
                    patch.object(supervisor, "_resume_advancement") as resume,
                ):
                    self.assertEqual(1, supervisor.poll_advancement_once())
                state = json.loads(supervisor.advancement_state_path.read_text(encoding="utf-8"))
            finally:
                supervisor.close()
        navigate.assert_not_called()
        resume.assert_not_called()
        self.assertEqual("unknown", state["status"])
        self.assertIn("里程碑", state["message"])

    def test_detected_ap_change_keeps_workflow_stopped_without_resume(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            session_id = "8" * 32
            supervisor = self.make_supervisor(root, FlowRunner(session_id))
            before = {
                "id": 7,
                "job": 200,
                "strength": 4,
                "dexterity": 4,
                "intelligence": 150,
                "luck": 4,
                "ability_points": 1,
                "skill_points": 3,
            }
            after = {**before, "job": 230, "ability_points": 0, "skill_points": 4}
            try:
                (root / "bot/config.conf").write_text("skill_template=bishop\n", encoding="utf-8")
                self.write_handover(supervisor, handover_id="ap-change", session_id=session_id)
                with (
                    patch.object(
                        supervisor,
                        "_advancement_character",
                        side_effect=[(101000003, before), (101020000, after)],
                    ),
                    patch.object(supervisor, "_advancement_skills", side_effect=[{2001005: 20}, {2001005: 20}]),
                    patch.object(supervisor, "_run_mage_second_job"),
                    patch.object(supervisor, "_navigate") as navigate,
                    patch.object(supervisor, "_resume_advancement") as resume,
                ):
                    self.assertEqual(1, supervisor.poll_advancement_once())
                state = json.loads(supervisor.advancement_state_path.read_text(encoding="utf-8"))
            finally:
                supervisor.close()
        navigate.assert_not_called()
        resume.assert_not_called()
        self.assertEqual("unknown", state["status"])
        self.assertIn("AP", state["message"])

    def test_new_skill_allocation_is_detected_even_when_reward_sp_hides_the_sp_drop(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            session_id = "a" * 32
            supervisor = self.make_supervisor(root, FlowRunner(session_id))
            before = {
                "id": 7,
                "job": 200,
                "strength": 4,
                "dexterity": 4,
                "intelligence": 150,
                "luck": 4,
                "ability_points": 0,
                "skill_points": 3,
            }
            after = {**before, "job": 230, "skill_points": 3}
            try:
                (root / "bot/config.conf").write_text("skill_template=bishop\n", encoding="utf-8")
                self.write_handover(supervisor, handover_id="sp-change", session_id=session_id)
                with (
                    patch.object(
                        supervisor,
                        "_advancement_character",
                        side_effect=[(101000003, before), (101020000, after)],
                    ),
                    patch.object(
                        supervisor,
                        "_advancement_skills",
                        side_effect=[{2001005: 20}, {2001005: 20, 2301000: 1}],
                    ),
                    patch.object(supervisor, "_run_mage_second_job"),
                    patch.object(supervisor, "_navigate") as navigate,
                    patch.object(supervisor, "_resume_advancement") as resume,
                ):
                    self.assertEqual(1, supervisor.poll_advancement_once())
                state = json.loads(supervisor.advancement_state_path.read_text(encoding="utf-8"))
            finally:
                supervisor.close()
        navigate.assert_not_called()
        resume.assert_not_called()
        self.assertEqual("unknown", state["status"])
        self.assertIn("技能点", state["message"])

    def test_resume_timeout_publishes_one_persistent_command_id_without_retry(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            script_id = "e" * 32
            runner = ResumeRunner(script_id, root / "bot/advancement")
            supervisor = self.make_supervisor(root, runner)
            try:
                supervisor.advancement_handover_path.write_text(handover_text(), encoding="utf-8")
                supervisor.advancement_ack_path.write_text("id=stale\nsession_id=stale\n", encoding="utf-8")
                (root / "bot/state.json").write_text(
                    json.dumps({"session_id": script_id, "mode": "idle"}) + "\n",
                    encoding="utf-8",
                )
                request = quest_supervisor.QuestRequest("resume-timeout", "advancement", "bishop", 12345, "test-run")
                handover = quest_supervisor.AdvancementHandover(
                    handover_id="resume-timeout",
                    session_id="f" * 32,
                    character_id=7,
                    from_job=200,
                    from_level=30,
                    mode="hunt",
                    target=None,
                    map_id=101010000,
                    created_ms=12345,
                    hunt_plan_fingerprint="absent",
                )
                clock = 0

                def monotonic() -> float:
                    nonlocal clock
                    clock += 1
                    return float(clock)

                with (
                    patch.object(quest_supervisor.time, "monotonic", side_effect=monotonic),
                    patch.object(quest_supervisor.uuid, "uuid4", return_value=SimpleNamespace(hex="1" * 32)),
                    self.assertRaises(quest_supervisor.SupervisorError) as raised,
                ):
                    supervisor._resume_advancement(
                        request,
                        handover,
                        230,
                        {
                            "id": 7,
                            "job": 230,
                            "strength": 4,
                            "dexterity": 4,
                            "intelligence": 129,
                            "luck": 33,
                            "ability_points": 0,
                            "skill_points": 4,
                        },
                        {2001005: 20},
                    )
                commands = list((root / "bot/queue").glob("slot*.cmd"))
                state = json.loads(supervisor.advancement_state_path.read_text(encoding="utf-8"))
                command_text = commands[0].read_text(encoding="utf-8")
                gate_exists = supervisor.advancement_resume_gate_path.is_file()
            finally:
                supervisor.close()
        command_id = "adv-resume-" + "1" * 32
        self.assertIn("恢复命令未确认接受", raised.exception.message)
        self.assertEqual(1, len(commands))
        self.assertIn(f"id={command_id}\n", command_text)
        self.assertEqual(command_id, state["resume_command_id"])
        self.assertEqual(1, runner.calls.count(["script", "start", "bot", "--continuous"]))
        self.assertEqual(1, runner.calls.count(["script", "cancel", "--session", script_id]))
        self.assertTrue(gate_exists)

    def test_travel_resume_requires_unchanged_route_fingerprint(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            calls: list[list[str]] = []

            def runner(arguments: list[str], _timeout: float) -> dict[str, object]:
                calls.append(arguments)
                raise AssertionError(arguments)

            supervisor = self.make_supervisor(root, runner)
            try:
                (root / "bot/route.summon.json").write_bytes(b"changed")
                request = quest_supervisor.QuestRequest("travel", "advancement", "bishop", 12345, "test-run")
                handover = quest_supervisor.AdvancementHandover(
                    "travel",
                    "f" * 32,
                    7,
                    200,
                    30,
                    "travel",
                    "Owner",
                    101010000,
                    12345,
                    route_fingerprint="4f9f2cab",
                )
                with self.assertRaises(quest_supervisor.SupervisorError) as raised:
                    supervisor._resume_advancement(
                        request,
                        handover,
                        230,
                        {
                            "id": 7,
                            "job": 230,
                            "strength": 4,
                            "dexterity": 4,
                            "intelligence": 129,
                            "luck": 33,
                            "ability_points": 0,
                            "skill_points": 4,
                        },
                        {2001005: 20},
                    )
            finally:
                supervisor.close()
        self.assertIn("路线在转职期间发生变化", raised.exception.message)
        self.assertEqual([], calls)

    def test_existing_queue_commands_are_rejected_as_advancement_preempted(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            supervisor = self.make_supervisor(
                root, lambda arguments, timeout: (_ for _ in ()).throw(AssertionError(arguments))
            )
            try:
                queue = root / "bot/queue"
                queue.mkdir(parents=True)
                (queue / "slot1.cmd").write_text("id=queued-one\nkind=hunt\n", encoding="utf-8")
                (queue / "slot2.processing").write_text("id=queued_two\nkind=follow\n", encoding="utf-8")
                supervisor._reject_advancement_queue()
                receipts = {path.name: path.read_text(encoding="utf-8") for path in (queue / "rejected").iterdir()}
            finally:
                supervisor.close()
        self.assertFalse((queue / "slot1.cmd").exists())
        self.assertFalse((queue / "slot2.processing").exists())
        self.assertEqual(
            {
                "queued-one": "rejected=advancement_preempted\n",
                "queued_two": "rejected=advancement_preempted\n",
            },
            receipts,
        )

    def test_resume_replans_hunt_and_travel_routes_from_return_map(self) -> None:
        scenarios = (
            ("hunt", "route.json", "skill_template=bishop\n", "hunt_map=101020000\n", None),
            ("travel", "route.summon.json", "skill_template=bishop\n", "", "Owner"),
        )
        for mode, route_name, config, plan, target in scenarios:
            with self.subTest(mode=mode), tempfile.TemporaryDirectory() as temporary:
                root = Path(temporary)
                route_path = root / "bot" / route_name
                route_path.parent.mkdir(parents=True, exist_ok=True)
                if mode == "travel":
                    route_path.write_bytes(b'{"from":100,"goal":101020000,"legs":[]}\n')
                    route_hash = 2166136261
                    for byte in route_path.read_bytes():
                        route_hash = ((route_hash ^ byte) * 16777619) & 0xFFFFFFFF
                    fingerprint = f"{route_hash:08x}"
                else:
                    fingerprint = None

                def runner(arguments: list[str], _timeout: float) -> dict[str, object]:
                    self.assertEqual(["world-map", "route", "101000003", "101020000"], arguments)
                    return response(
                        "world-map",
                        {"status": "ok", "legs": [{"from": 101000003, "portal": "east00", "portal_at": [[1, 2]]}]},
                    )

                supervisor = self.make_supervisor(root, runner)
                (root / "bot/config.conf").write_text(config, encoding="utf-8")
                if plan:
                    (root / "bot/plan.conf").write_text(plan, encoding="utf-8")
                config_hash = 2166136261
                for byte in config.encode():
                    config_hash = ((config_hash ^ byte) * 16777619) & 0xFFFFFFFF
                plan_fingerprint = "absent"
                if plan:
                    plan_hash = 2166136261
                    for byte in plan.encode():
                        plan_hash = ((plan_hash ^ byte) * 16777619) & 0xFFFFFFFF
                    plan_fingerprint = f"{plan_hash:08x}"
                request = quest_supervisor.QuestRequest("replan-" + mode, "advancement", "bishop", 1, "test-run")
                handover = quest_supervisor.AdvancementHandover(
                    handover_id="replan-" + mode,
                    session_id="7" * 32,
                    character_id=7,
                    from_job=200,
                    from_level=30,
                    mode=mode,
                    target=target,
                    map_id=101000003,
                    created_ms=1,
                    skill_template="bishop",
                    target_job=230,
                    config_fingerprint=f"{config_hash:08x}",
                    hunt_plan_fingerprint=plan_fingerprint if mode == "hunt" else None,
                    route_fingerprint=fingerprint,
                )
                try:
                    with (
                        patch.object(supervisor, "_reject_advancement_queue", side_effect=RuntimeError("stop")),
                        self.assertRaisesRegex(RuntimeError, "stop"),
                    ):
                        supervisor._resume_advancement(
                            request,
                            handover,
                            230,
                            {
                                "id": 7,
                                "job": 230,
                                "strength": 4,
                                "dexterity": 4,
                                "intelligence": 129,
                                "luck": 33,
                                "ability_points": 0,
                                "skill_points": 4,
                            },
                            {2001005: 20},
                        )
                    route = json.loads(route_path.read_text(encoding="utf-8"))
                finally:
                    supervisor.close()
                self.assertEqual((101000003, 101020000), (route["from"], route["goal"]))

    def test_preterminated_stale_source_never_receives_ack_or_enters_content(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            session_id = "8" * 32

            def runner(arguments: list[str], _timeout: float) -> dict[str, object]:
                if arguments == ["status"]:
                    return response(
                        "status",
                        {
                            "run_id": "test-run",
                            "character": {"id": 7, "job": 200, "level": 30},
                            "advancement": {"due": True, "job": 200},
                        },
                    )
                if arguments == ["script", "status"]:
                    script = {"id": session_id, "status": "completed", "control_released": True}
                    return response("script", {"script": script, "scripts": [script], "held_keys": []})
                raise AssertionError(arguments)

            supervisor = self.make_supervisor(root, runner)
            try:
                self.write_handover(
                    supervisor,
                    handover_id="stale-source",
                    session_id=session_id,
                    skill_template="auto",
                    target_job=None,
                )
                with patch.object(supervisor, "_run_mage_second_job") as content:
                    self.assertEqual(1, supervisor.poll_advancement_once())
                state = json.loads(supervisor.advancement_state_path.read_text(encoding="utf-8"))
                ack_exists = supervisor.advancement_ack_path.exists()
            finally:
                supervisor.close()
        content.assert_not_called()
        self.assertFalse(ack_exists)
        self.assertEqual(("unknown", "stopped"), (state["status"], state["step"]))

    def test_level_mismatch_stops_before_acknowledging_source_session(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            runner = ReleaseRunner(
                root / "bot/advancement/ack.conf",
                handover_id="level-mismatch",
                session_id="8" * 32,
                level=31,
            )
            supervisor = self.make_supervisor(root, runner)
            try:
                self.write_handover(
                    supervisor,
                    handover_id="level-mismatch",
                    session_id="8" * 32,
                    skill_template="auto",
                    target_job=None,
                )
                self.assertEqual(1, supervisor.poll_advancement_once())
                state = json.loads(supervisor.advancement_state_path.read_text(encoding="utf-8"))
                ack_exists = supervisor.advancement_ack_path.exists()
            finally:
                supervisor.close()
        self.assertFalse(ack_exists)
        self.assertEqual(("unknown", "handover:identity-mismatch"), (state["status"], state["step"]))

    def test_uncertain_cancel_transport_retains_workflow_lease(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)

            def runner(arguments: list[str], _timeout: float) -> dict[str, object]:
                if arguments[:2] == ["script", "cancel"]:
                    raise quest_supervisor.SupervisorError("timeout", uncertain=True)
                raise AssertionError(arguments)

            supervisor = self.make_supervisor(root, runner)
            request = quest_supervisor.QuestRequest("cancel-unknown", "advancement", "auto", 1, "test-run")
            try:
                with self.assertRaises(quest_supervisor.SupervisorError) as raised:
                    with supervisor._workflow_control(request):
                        supervisor._cancel_session_and_confirm("9" * 32, "取消结果未知。")
                lease_exists = supervisor.control_lease_path.is_file()
            finally:
                supervisor.close()
        self.assertTrue(raised.exception.retain_lease)
        self.assertTrue(lease_exists)

    def test_process_interruption_preserves_workflow_lease_for_restart_cleanup(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)

            def runner(arguments: list[str], _timeout: float) -> dict[str, object]:
                raise AssertionError(arguments)

            supervisor = self.make_supervisor(root, runner)
            request = quest_supervisor.QuestRequest("shutdown", "advancement", "auto", 1, "test-run")
            try:
                with self.assertRaises(SystemExit):
                    with supervisor._workflow_control(request):
                        raise SystemExit(0)
                lease_exists = supervisor.control_lease_path.is_file()
            finally:
                supervisor.close()
        self.assertTrue(lease_exists)

    def test_uncertain_resume_start_retains_lease_and_resume_gate(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)

            def runner(arguments: list[str], _timeout: float) -> dict[str, object]:
                if arguments == ["script", "start", "bot", "--continuous"]:
                    raise quest_supervisor.SupervisorError("timeout", uncertain=True)
                raise AssertionError(arguments)

            supervisor = self.make_supervisor(root, runner)
            request = quest_supervisor.QuestRequest("resume-start", "advancement", "auto", 1, "test-run")
            handover = quest_supervisor.AdvancementHandover(
                handover_id="resume-start",
                session_id="a" * 32,
                character_id=7,
                from_job=100,
                from_level=30,
                mode="follow",
                target="Owner",
                map_id=10000,
                created_ms=1,
            )
            character = {
                "id": 7,
                "job": 110,
                "strength": 35,
                "dexterity": 4,
                "intelligence": 4,
                "luck": 4,
                "ability_points": 0,
                "skill_points": 1,
            }
            try:
                with self.assertRaises(quest_supervisor.SupervisorError) as raised:
                    with supervisor._workflow_control(request):
                        supervisor._resume_advancement(request, handover, 110, character, {})
                lease_exists = supervisor.control_lease_path.is_file()
                gate_exists = supervisor.advancement_resume_gate_path.is_file()
            finally:
                supervisor.close()
        self.assertTrue(raised.exception.retain_lease)
        self.assertTrue(lease_exists)
        self.assertTrue(gate_exists)

    def test_stale_resumed_state_does_not_accept_failed_fresh_session(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            script_id = "d" * 32
            command_id = "adv-resume-" + "2" * 32
            cancelled = False

            def runner(arguments: list[str], _timeout: float) -> dict[str, object]:
                nonlocal cancelled
                if arguments == ["script", "start", "bot", "--continuous"]:
                    return response("script", {"script_id": script_id, "status": "running"})
                script = {"id": script_id, "status": "failed", "control_released": True}
                if arguments == ["script", "status"]:
                    return response("script", {"script": script, "scripts": [script], "held_keys": []})
                if arguments == ["script", "cancel", "--session", script_id]:
                    cancelled = True
                    return response("script", {"script": script, "held_keys": []})
                raise AssertionError(arguments)

            def sleep(_seconds: float) -> None:
                slot = root / "bot/queue/slot1.cmd"
                if slot.exists():
                    (root / "bot/queue/done" / command_id).write_text("ok\n", encoding="utf-8")
                    (root / "bot/state.json").write_text(
                        json.dumps({"session_id": script_id, "mode": "follow", "target": "Owner"}) + "\n",
                        encoding="utf-8",
                    )

            supervisor = self.make_supervisor(root, runner, sleep=sleep)
            request = quest_supervisor.QuestRequest("resume-failed", "advancement", "auto", 1, "test-run")
            handover = quest_supervisor.AdvancementHandover(
                handover_id="resume-failed",
                session_id="e" * 32,
                character_id=7,
                from_job=100,
                from_level=30,
                mode="follow",
                target="Owner",
                map_id=10000,
                created_ms=1,
            )
            character = {
                "id": 7,
                "job": 110,
                "strength": 35,
                "dexterity": 4,
                "intelligence": 4,
                "luck": 4,
                "ability_points": 0,
                "skill_points": 1,
            }
            try:
                (root / "bot/state.json").write_text(
                    json.dumps({"session_id": script_id, "mode": "idle"}) + "\n",
                    encoding="utf-8",
                )
                with (
                    patch.object(quest_supervisor.uuid, "uuid4", return_value=SimpleNamespace(hex="2" * 32)),
                    self.assertRaises(quest_supervisor.SupervisorError) as raised,
                ):
                    supervisor._resume_advancement(request, handover, 110, character, {})
            finally:
                supervisor.close()
        self.assertTrue(cancelled)
        self.assertIn("未保持运行", raised.exception.message)

    def test_completed_state_retries_resume_guard_release_after_crash_or_marker_failure(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)

            def runner(arguments: list[str], _timeout: float) -> dict[str, object]:
                raise AssertionError(arguments)

            supervisor = self.make_supervisor(root, runner)
            blocked_temporary = supervisor.advancement_resume_complete_path.with_suffix(".tmp")
            try:
                supervisor.advancement_state_path.write_text(
                    json.dumps(
                        {
                            "schema": 1,
                            "id": "completed-crash",
                            "status": "completed",
                            "resume_session_id": "f" * 32,
                        }
                    )
                    + "\n",
                    encoding="utf-8",
                )
                supervisor.advancement_resume_gate_path.write_text("schema=1\nid=completed-crash\n", encoding="utf-8")
                blocked_temporary.mkdir()
                self.assertEqual(1, supervisor.poll_advancement_once())
                self.assertTrue(supervisor.advancement_resume_gate_path.is_file())
                blocked_temporary.rmdir()
                self.assertEqual(1, supervisor.poll_advancement_once())
                gate_exists = supervisor.advancement_resume_gate_path.exists()
            finally:
                supervisor.close()
        self.assertFalse(gate_exists)

    def test_state_only_resume_recovery_cancels_exact_session_and_becomes_unknown(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            script_id = "b" * 32
            calls: list[list[str]] = []

            def runner(arguments: list[str], _timeout: float) -> dict[str, object]:
                calls.append(arguments)
                script = {"id": script_id, "status": "cancelled", "control_released": True}
                if arguments == ["script", "cancel", "--session", script_id]:
                    return response("script", {"script": script, "held_keys": []})
                if arguments == ["script", "status"]:
                    return response("script", {"script": script, "scripts": [script], "held_keys": []})
                raise AssertionError(arguments)

            supervisor = self.make_supervisor(root, runner)
            handover = quest_supervisor.AdvancementHandover(
                handover_id="resume-crash",
                session_id="c" * 32,
                character_id=7,
                from_job=200,
                from_level=30,
                mode="hunt",
                target=None,
                map_id=101000003,
                created_ms=1,
                skill_template="bishop",
                target_job=230,
                hunt_plan_fingerprint="absent",
            )
            request = quest_supervisor.QuestRequest("resume-crash", "advancement", "bishop", 1, "test-run")
            try:
                supervisor._write_advancement_state(
                    handover,
                    request,
                    "processing",
                    "resume:command-dispatch",
                    target_job=230,
                    extra={"resume_session_id": script_id},
                )
                supervisor.advancement_resume_gate_path.write_text("schema=1\n", encoding="utf-8")
                self.assertEqual(1, supervisor.poll_advancement_once())
                state = json.loads(supervisor.advancement_state_path.read_text(encoding="utf-8"))
                gate_exists = supervisor.advancement_resume_gate_path.is_file()
            finally:
                supervisor.close()
        self.assertIn(["script", "cancel", "--session", script_id], calls)
        self.assertEqual(("unknown", "resume:interrupted"), (state["status"], state["step"]))
        self.assertTrue(gate_exists)

    def test_malformed_handover_is_reported_without_calling_client(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)

            def runner(arguments: list[str], _timeout: float) -> dict[str, object]:
                raise AssertionError(arguments)

            supervisor = self.make_supervisor(root, runner)
            try:
                supervisor.advancement_handover_path.write_text("schema=1\nid=broken\n", encoding="utf-8")
                self.assertEqual(1, supervisor.poll_advancement_once())
                state = json.loads(supervisor.advancement_state_path.read_text(encoding="utf-8"))
            finally:
                supervisor.close()
        self.assertEqual(("unknown", "handover:invalid"), (state["status"], state["step"]))

    def test_short_workflow_lock_contention_retries_without_terminal_fence(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            runner = ReleaseRunner(
                root / "bot/advancement/ack.conf",
                handover_id="lock-retry",
                session_id="4" * 32,
            )
            supervisor = self.make_supervisor(root, runner)
            try:
                (root / "bot/config.conf").write_text("skill_template=auto\n", encoding="utf-8")
                self.write_handover(
                    supervisor,
                    handover_id="lock-retry",
                    session_id="4" * 32,
                    skill_template="auto",
                    target_job=None,
                )
                with supervisor.input_lock_path.open("a+") as held:
                    fcntl.flock(held.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
                    self.assertEqual(0, supervisor.poll_advancement_once())
                    self.assertFalse(supervisor.advancement_state_path.exists())
                self.assertEqual(1, supervisor.poll_advancement_once())
                state = json.loads(supervisor.advancement_state_path.read_text(encoding="utf-8"))
            finally:
                supervisor.close()
        self.assertEqual(("blocked", "route:required"), (state["status"], state["step"]))

    def test_terminal_state_with_partial_same_key_identity_stops_without_replay(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            runner = ReleaseRunner(
                root / "bot/advancement/ack.conf",
                handover_id="identity-reuse",
                session_id="5" * 32,
            )
            supervisor = self.make_supervisor(root, runner)
            try:
                (root / "bot/config.conf").write_text("skill_template=auto\n", encoding="utf-8")
                self.write_handover(
                    supervisor,
                    handover_id="identity-reuse",
                    session_id="5" * 32,
                    skill_template="auto",
                    target_job=None,
                )
                supervisor.advancement_state_path.write_text(
                    json.dumps(
                        {
                            "schema": 1,
                            "id": "identity-reuse",
                            "session_id": "5" * 32,
                            "character_id": 7,
                            "from_job": 200,
                            "from_level": 30,
                            "mode": "hunt",
                            "target": None,
                            "map_id": 999,
                            "created_ms": 12345,
                            "skill_template": "auto",
                            "handover_target_job": None,
                            "hunt_plan_fingerprint": "absent",
                            "blocked_reason": None,
                            "route_fingerprint": None,
                            "status": "blocked",
                            "step": "old",
                        }
                    )
                    + "\n",
                    encoding="utf-8",
                )
                self.assertEqual(1, supervisor.poll_advancement_once())
                state = json.loads(supervisor.advancement_state_path.read_text(encoding="utf-8"))
            finally:
                supervisor.close()
        self.assertEqual(
            ("unknown", "handover:fence-identity-mismatch"),
            (state["status"], state["step"]),
        )
        self.assertEqual(0, runner.status_reads)

    def test_config_drift_blocks_after_release_before_package_content(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            runner = ReleaseRunner(
                root / "bot/advancement/ack.conf",
                handover_id="config-drift",
                session_id="5" * 32,
            )
            supervisor = self.make_supervisor(root, runner)
            try:
                (root / "bot/config.conf").write_text("skill_template=bishop\n", encoding="utf-8")
                self.write_handover(supervisor, handover_id="config-drift", session_id="5" * 32)
                (root / "bot/config.conf").write_text("skill_template=archmage_fire\n", encoding="utf-8")
                with patch.object(supervisor, "_run_mage_second_job") as content:
                    self.assertEqual(1, supervisor.poll_advancement_once())
                state = json.loads(supervisor.advancement_state_path.read_text(encoding="utf-8"))
            finally:
                supervisor.close()
        content.assert_not_called()
        self.assertEqual(("blocked", "config:changed"), (state["status"], state["step"]))

    def test_character_observation_requires_all_point_and_stat_fields(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)

            def runner(arguments: list[str], _timeout: float) -> dict[str, object]:
                self.assertEqual(["inspect", "character"], arguments)
                return response("inspect", {"map_id": 101000003, "character": {"id": 7, "job": 200}})

            supervisor = self.make_supervisor(root, runner)
            try:
                with self.assertRaises(quest_supervisor.SupervisorError) as raised:
                    supervisor._advancement_character()
            finally:
                supervisor.close()
        self.assertTrue(raised.exception.uncertain)
        self.assertIn("观察不完整", raised.exception.message)

    def test_advancement_npc_approach_uses_large_terrain_budget(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            supervisor = self.make_supervisor(root, lambda arguments, timeout: response("unused", {}))
            request = quest_supervisor.QuestRequest("approach", "advancement", "bishop", 1, "test-run")
            try:
                with (
                    patch.object(supervisor, "_navigate") as navigate,
                    patch.object(supervisor, "_run_script", return_value=({}, None)) as run_script,
                ):
                    supervisor._approach_advancement_npc(request, 101020000, "1072001", "advancement:test")
                    target_content = (root / "bot/quest_target.conf").read_text(encoding="utf-8")
            finally:
                supervisor.close()
        navigate.assert_called_once_with(request, 101020000, "advancement:test:navigate")
        run_script.assert_called_once_with(
            request,
            "bot/quest_approach.lua",
            quest_supervisor.ADVANCEMENT_APPROACH_SECONDS + 5,
            "advancement:test:approach",
            budget_ms=750,
        )
        self.assertEqual(
            "map_id=101020000\nnpc_id=1072001\ntimeout_seconds=300\n",
            target_content,
        )

    def test_hans_proxy_override_rejects_unverified_choice_page_before_click(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            calls: list[list[str]] = []

            def runner(arguments: list[str], _timeout: float) -> dict[str, object]:
                calls.append(arguments)
                if arguments == ["talk", "1032001"]:
                    return response("talk", {})
                if arguments == ["dialog", "read"]:
                    return response(
                        "dialog",
                        {
                            "dialog_open": True,
                            "focused_talk_dialog_open": True,
                            "npc_id": 9010000,
                            "dialog_type": 0,
                            "choices": [{"link_id": 9999, "text": "未知任务"}],
                            "buttons": [{"control_id": 8193}],
                        },
                    )
                raise AssertionError(arguments)

            supervisor = self.make_supervisor(root, runner)
            request = quest_supervisor.QuestRequest("proxy", "advancement", "bishop", 1, "test-run")
            try:
                with (
                    patch.object(supervisor, "_ensure_lua_released"),
                    patch.object(supervisor, "_write_fence"),
                    self.assertRaises(quest_supervisor.SupervisorError),
                ):
                    supervisor._open_advancement_dialog(request, "1032001", "advancement:test")
            finally:
                supervisor.close()
        self.assertNotIn(["dialog", "select", "1"], calls)

    def test_hans_proxy_rejects_known_unrelated_tasks_without_clicking_a_choice(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            calls: list[list[str]] = []

            def runner(arguments: list[str], _timeout: float) -> dict[str, object]:
                calls.append(arguments)
                if arguments == ["talk", "1032001"]:
                    return response("talk", {})
                if arguments == ["dialog", "read"]:
                    return response(
                        "dialog",
                        {
                            "dialog_open": True,
                            "focused_talk_dialog_open": True,
                            "npc_id": 9010000,
                            "dialog_type": 4,
                            "choices": [
                                {"link_id": 0, "text": " 一颗神秘的小蛋"},
                                {"link_id": 1, "text": " 新手法师的第一次修炼"},
                            ],
                            "buttons": [{"control_id": 2}, {"control_id": 8193}],
                        },
                    )
                raise AssertionError(arguments)

            supervisor = self.make_supervisor(root, runner)
            request = quest_supervisor.QuestRequest("proxy", "advancement", "bishop", 1, "test-run")
            try:
                with (
                    patch.object(supervisor, "_ensure_lua_released"),
                    patch.object(supervisor, "_write_fence"),
                    self.assertRaises(quest_supervisor.SupervisorError),
                ):
                    supervisor._open_advancement_dialog(request, "1032001", "advancement:test")
            finally:
                supervisor.close()
        self.assertNotIn(["dialog", "select", "0"], calls)
        self.assertNotIn(["dialog", "select", "1"], calls)

    def test_content_rechecks_exact_character_before_any_advancement_action(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)

            def runner(arguments: list[str], _timeout: float) -> dict[str, object]:
                raise AssertionError(arguments)

            supervisor = self.make_supervisor(root, runner)
            request = quest_supervisor.QuestRequest("wrong-character", "advancement", "bishop", 1, "test-run")
            handover = quest_supervisor.AdvancementHandover(
                "wrong-character", "5" * 32, 7, 200, 30, "hunt", None, 101000003, 1, "bishop", 230
            )
            wrong_character = {
                "id": 8,
                "job": 200,
                "level": 30,
                "strength": 4,
                "dexterity": 4,
                "intelligence": 129,
                "luck": 33,
                "ability_points": 0,
                "skill_points": 3,
            }
            try:
                with (
                    patch.object(supervisor, "_inventory_count", return_value=0),
                    patch.object(supervisor, "_advancement_character", return_value=(101000003, wrong_character)),
                    patch.object(supervisor, "_approach_advancement_npc") as approach,
                    self.assertRaises(quest_supervisor.SupervisorError),
                ):
                    supervisor._run_mage_second_job(request, handover, 230)
            finally:
                supervisor.close()
        approach.assert_not_called()

    def test_exam_entry_always_uses_explicit_accept_across_explanatory_pages(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            calls: list[list[str]] = []

            def runner(arguments: list[str], _timeout: float) -> dict[str, object]:
                calls.append(arguments)
                if arguments == ["dialog", "advance", "--accept", "--seconds", "12"]:
                    return response("dialog", {"status": "budget_reached"})
                raise AssertionError(arguments)

            supervisor = self.make_supervisor(root, runner)
            request = quest_supervisor.QuestRequest("entry", "advancement", "bishop", 12345, "test-run")
            handover = quest_supervisor.AdvancementHandover(
                "entry", "6" * 32, 7, 200, 30, "hunt", None, 101000003, 12345, "bishop", 230
            )
            character = {
                "id": 7,
                "job": 200,
                "level": 30,
                "strength": 4,
                "dexterity": 4,
                "intelligence": 129,
                "luck": 33,
                "ability_points": 0,
                "skill_points": 3,
            }
            try:
                with (
                    patch.object(supervisor, "_inventory_count", side_effect=lambda item: 1 if item == 4031009 else 0),
                    patch.object(supervisor, "_advancement_character", return_value=(101020000, character)),
                    patch.object(supervisor, "_approach_advancement_npc"),
                    patch.object(supervisor, "_open_advancement_dialog", return_value={"npc_id": 1072001}),
                    patch.object(supervisor, "_ensure_lua_released"),
                    patch.object(supervisor, "_write_fence"),
                    self.assertRaises(quest_supervisor.SupervisorError),
                ):
                    supervisor._run_mage_second_job(request, handover, 230)
            finally:
                supervisor.close()
        self.assertIn(["dialog", "advance", "--accept", "--seconds", "12"], calls)


if __name__ == "__main__":
    unittest.main()
